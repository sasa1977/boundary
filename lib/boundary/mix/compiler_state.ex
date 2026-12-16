defmodule Boundary.Mix.CompilerState do
  @moduledoc false
  use GenServer

  @spec start_link(force: boolean) :: {:ok, pid}
  def start_link(opts \\ []) do
    pid =
      case GenServer.start_link(__MODULE__, opts, name: name()) do
        {:ok, pid} -> pid
        # this can happen in ElixirLS, since the process remains alive after the compilation run
        {:error, {:already_started, pid}} -> pid
      end

    :ets.delete_all_objects(seen_table())

    {:ok, pid}
  end

  defp name,
    # The GenServer name (and ets tables) must contain app name, to properly work in umbrellas.
    do: :"#{__MODULE__}.#{app_name()}"

  @type tables :: %{seen: atom, references: atom, modules: atom}

  @doc """
  Returns the names of the tables of the current app.

  Every lookup of these names calls the `Mix.ProjectStack` process, so a caller which needs them often (such as the
  compiler tracer) should fetch them once, and pass them to `record_references/3` and `initialize_module/2`.
  """
  @spec tables :: tables
  def tables, do: %{seen: seen_table(), references: references_table(), modules: modules_table()}

  @spec record_references(tables, module, map) :: :ok
  def record_references(tables, from, entry) do
    :ets.insert(tables.references, {from, entry})
    :ok
  end

  @spec initialize_module(tables, module) :: :ok
  def initialize_module(tables, module) do
    if :ets.insert_new(tables.seen, {module}) do
      :ets.delete(tables.references, module)
      :ets.delete(tables.modules, module)
    end

    :ok
  end

  @spec flush([module]) :: :ok | {:error, any}
  def flush(app_modules) do
    app_modules = MapSet.new(app_modules)

    %{seen: seen_table, references: references_table, modules: modules_table} = tables()

    # Remove entries for modules that are no longer part of the app (e.g. their source was deleted).
    deleted_any? =
      Enum.reduce(ets_keys(references_table), false, fn module, acc ->
        if MapSet.member?(app_modules, module) do
          acc
        else
          Enum.each([references_table, modules_table], &:ets.delete(&1, module))
          true
        end
      end)

    # Only modules that were (re)compiled this run hold uncompressed entries; everything else was loaded
    # from the manifest already compressed. Compressing those again would just reproduce identical data.
    recompiled_modules =
      seen_table
      |> ets_keys()
      |> Enum.filter(&MapSet.member?(app_modules, &1))

    recompiled_modules
    |> Enum.map(&Task.async(fn -> compress_entries(references_table, &1) end))
    |> Enum.each(&Task.await(&1, :infinity))

    :ets.delete_all_objects(seen_table)

    # If nothing was recompiled or removed, the in-memory tables are identical to the manifests on disk,
    # so there's no point rewriting them.
    if deleted_any? or recompiled_modules != [] do
      :ets.tab2file(references_table, to_charlist(Boundary.Mix.manifest_path("boundary_references")))
      :ets.tab2file(modules_table, to_charlist(Boundary.Mix.manifest_path("boundary_modules")))
    else
      :ok
    end
  end

  @doc "Returns a lazy stream where each element is of type `t:Boundary.ref()`"
  @spec references :: Enumerable.t()
  def references do
    for {from_module, stored} <- :ets.tab2list(references_table()),
        # A list holds all the entries of a module (see `compress_entries/2`). A map is a single entry, found in
        # manifests written by the versions which stored one row per entry.
        info <- List.wrap(stored),
        do: Map.put(info, :from, from_module)
  end

  @doc """
  Stores module meta.

  The data is stored in memory, and later flushed to the manifest file.
  """
  @spec add_module_meta(module, any, any) :: :ok
  def add_module_meta(module, key, value) do
    with pid when is_pid(pid) <- GenServer.whereis(name()),
         do: :ets.insert(modules_table(), {module, {key, value}})

    :ok
  end

  @doc """
  Returns an enumerable stream of cached raw boundary definitions

  If no cache exists, `nil` is returned.
  """
  @spec boundary_defs(Application.app()) :: Enumerable.t({module, %{atom => any}}) | nil
  def boundary_defs(app) do
    if metas = module_metas(app) do
      for {module, properties} <- metas,
          {:boundary_def, def} <- properties,
          into: %{},
          do: {module, def}
    end
  end

  @doc """
  Returns a mapset with all protocol implementation modules (define with `defimpl`) in the given app.

  If no cache exists, `nil` is returned.
  """
  @spec protocol_impls(Application.app()) :: MapSet.t(module) | nil
  def protocol_impls(app) do
    if metas = module_metas(app) do
      for {module, properties} <- metas,
          {:protocol?, true} <- properties,
          into: MapSet.new(),
          do: module
    end
  end

  @spec encountered_modules(Application.app()) :: Enumerable.t(module)
  def encountered_modules(app), do: ets_keys(modules_table(app))

  defp module_metas(app) do
    table = modules_table(app)

    if :ets.info(table) == :undefined do
      nil
    else
      table
      |> ets_keys()
      |> Stream.map(fn module -> {module, :ets.lookup_element(table, module, 2)} end)
    end
  end

  @impl GenServer
  def init(opts) do
    :ets.new(seen_table(), [:set, :public, :named_table, read_concurrency: true, write_concurrency: true])

    with false <- Keyword.get(opts, :force, false),
         {:ok, table} <- :ets.file2tab(String.to_charlist(Boundary.Mix.manifest_path("boundary_references"))),
         do: table,
         else: (_ -> :ets.new(references_table(), [:named_table, :public, :duplicate_bag, write_concurrency: true]))

    with false <- Keyword.get(opts, :force, false),
         {:ok, table} <- :ets.file2tab(String.to_charlist(Boundary.Mix.manifest_path("boundary_modules"))),
         do: table,
         else: (_ -> :ets.new(modules_table(), [:named_table, :public, :duplicate_bag, write_concurrency: true]))

    {:ok, %{}}
  end

  defp ets_keys(table) do
    Stream.unfold(
      :ets.first(table),
      fn
        :"$end_of_table" -> nil
        key -> {key, :ets.next(table, key)}
      end
    )
  end

  defp compress_entries(references_table, module) do
    entries =
      :ets.take(references_table, module)
      |> Enum.map(fn {^module, entry} -> entry end)
      |> drop_leading_aliases()
      |> dedup_entries()

    # All the entries of the module are stored in a single row, because the manifest is loaded and read on every
    # compilation, and a row per entry makes that slower, and the file larger.
    unless entries == [], do: :ets.insert(references_table, {module, entries})
  end

  defp drop_leading_aliases([entry, next_entry | rest]) do
    # For the same file/line/to combo remove leading alias reference. This is needed because `Foo.bar()` and `%Foo{}` will
    # generate two entries: alias reference to `Foo`, followed by the function call or the struct expansion. In this
    # case we want to keep only the second entry.
    if entry.type == :alias_reference and
         entry.to == next_entry.to and
         entry.file == next_entry.file and
         entry.line == next_entry.line,
       do: drop_leading_aliases([next_entry | rest]),
       else: [entry | drop_leading_aliases([next_entry | rest])]
  end

  defp drop_leading_aliases(other), do: other

  # Keep only one entry per file/line/to/mode combo
  defp dedup_entries(entries) do
    # Alias ref has lower prio because this check is optional. Therefore, if we have any call or struct expansion, we'll
    # prefer that.
    prios = %{call: 1, struct_expansion: 1, alias_reference: 2}

    entries
    |> Enum.group_by(&{&1.file, &1.line, &1.to, &1.mode})
    |> Enum.map(fn {_key, entries} -> Enum.min_by(entries, &Map.fetch!(prios, &1.type)) end)
    |> Enum.sort_by(&{&1.file, &1.line})
  end

  defp seen_table, do: :"#{__MODULE__}.#{app_name()}.Seen"
  defp references_table, do: :"#{__MODULE__}.#{app_name()}.References"
  defp modules_table(app \\ app_name()), do: :"#{__MODULE__}.#{app}.Modules"

  defp app_name, do: Keyword.fetch!(Mix.Project.config(), :app)
end
