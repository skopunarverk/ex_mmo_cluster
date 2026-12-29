defmodule VoxelRegion.Prefab.Catalog do
  @moduledoc "Prefab唯一内容目录：常驻轻描述与原始字节位置，完整定义仅属于按id准备请求。"
  alias VoxelRegion.Prefab
  alias VoxelRegion.Prefab.DiskCodec

  defmodule Descriptor do
    @moduledoc "已验证定义的轻描述；不含原字节、nodes或坐标列表。source只供服务端按id读取。"
    @enforce_keys [
      :id,
      :source,
      :source_bytes,
      :summary,
      :has_macro_cells,
      :presentation_bindings,
      :action_bindings,
      :child_ids,
      :material_counts
    ]
    defstruct @enforce_keys ++ [movable_joints: []]
  end

  @doc "沿原解析与发布算法建立轻目录；应在World启动调用方或准备进程执行。"
  def open(author_path, runtime_path) do
    with {:ok, catalog, _, _} <- open_with_roots(author_path, runtime_path), do: {:ok, catalog}
  end

  @doc "一次解析系统与玩家定义，返回完整目录、系统身份集合和有序系统根。"
  def open_with_roots(author_path, runtime_path) do
    authors = read_directory(author_path)

    runtime =
      if runtime_path && File.exists?(runtime_path), do: read_directory(runtime_path), else: []

    inputs = Map.new(runtime ++ authors, fn {_, id, row} -> {id, row} end)
    files = Map.new(authors, fn {file, id, _} -> {file, id} end)
    definitions = Map.new(inputs, fn {id, row} -> {id, row.definition} end)

    with {:ok, roots} <- roots(author_path, files),
         :ok <- Prefab.Fine.allow_roots(definitions, roots),
         {:ok, compiled} <- Prefab.publish(definitions) do
      catalog =
        Map.new(compiled, fn {id, geometry} ->
          row = Map.fetch!(inputs, id)
          {id, descriptor(id, row.source, row.bytes, geometry)}
        end)

      {:ok, catalog, MapSet.new(Map.values(files)), roots}
    end
  end

  defp roots(nil, _), do: {:ok, []}

  defp roots(path, files) do
    case File.read(Path.join(path, "manifest.json")) do
      {:error, :enoent} ->
        {:ok, []}

      {:error, reason} ->
        {:error, {:prefab_manifest, reason}}

      {:ok, bytes} ->
        with {:ok, rows} when is_list(rows) <- Jason.decode(bytes) do
          project(rows, files, MapSet.new(), [])
        else
          _ -> {:error, :invalid_prefab_manifest}
        end
    end
  end

  defp project([], _, _, acc), do: {:ok, Enum.reverse(acc)}

  defp project([%{"file" => file, "name" => name} | rest], files, seen, acc)
       when is_binary(file) and is_binary(name) and name != "" do
    with false <- String.contains?(file, ["/", "\\", ".."]),
         {:ok, id} <- Map.fetch(files, file),
         :ok <- Prefab.check_name(name),
         false <- MapSet.member?(seen, id) do
      project(rest, files, MapSet.put(seen, id), [%{id: id, publisher: 0, name: name} | acc])
    else
      _ -> {:error, {:invalid_prefab_root, file}}
    end
  end

  defp project(_, _, _, _), do: {:error, :invalid_prefab_manifest}

  @doc "构造单条已验证描述；固定身份切片复制为独立小binary，不捕获原VXPD父对象。"
  def descriptor(id, source, bytes, geometry) do
    %Descriptor{
      id: :binary.copy(id),
      source: source,
      source_bytes: bytes,
      summary: geometry.summary,
      has_macro_cells: geometry.has_macro_cells,
      presentation_bindings: geometry.presentation_bindings,
      action_bindings:
        geometry
        |> Map.get(:action_bindings, [])
        |> Enum.map(fn b -> %{b | label: :binary.copy(b.label)} end),
      movable_joints:
        for j <- Map.get(geometry.definition, :movable_joints, []) do
          ref = Enum.find(geometry.definition.children, &(&1.slot == j.child_slot))

          Map.put(%{j | label: :binary.copy(j.label)}, :ref, %{
            anchor: ref.anchor,
            orientation: ref.orientation,
            definition_id: :binary.copy(ref.definition_id)
          })
        end,
      child_ids: geometry.child_ids,
      material_counts: geometry.material_counts
    }
  end

  @doc "对外目录不暴露文件位置或完整几何。"
  def public(catalog),
    do:
      Map.new(catalog, fn {id, entry} ->
        {id,
         Map.take(entry, [:summary, :has_macro_cells, :presentation_bindings, :material_counts])}
      end)

  @doc "发布顺序只保留id/cid/name；原字节通过按id请求取得，不常驻第二份目录。"
  def publications(path, catalog, system_ids \\ MapSet.new()) do
    Path.wildcard(Path.expand("*.pub", path))
    |> Enum.map(fn file ->
      <<ordinal::32, publisher::64, name::binary>> = File.read!(file)
      {:ok, id} = file |> Path.basename(".pub") |> Base.decode16(case: :mixed)

      if publisher == 0 or MapSet.member?(system_ids, id),
        do: raise(ArgumentError, "玩家发布与系统蓝图身份冲突 #{file}")

      _ = Map.fetch!(catalog, id)
      {ordinal, %{id: :binary.copy(id), publisher: publisher, name: :binary.copy(name)}}
    end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end

  @doc "只读取指定已接纳id的原始字节；支持旧未压缩 VXPD 与紧凑 VXPZ，不通过重编码猜测身份。"
  def read(%Descriptor{id: id, source: path}) do
    with {:ok, bytes} <- DiskCodec.read_file(path),
         true <- :crypto.hash(:sha256, bytes) == id do
      {:ok, bytes}
    else
      false -> {:error, :definition_content_mismatch}
      {:error, reason} -> {:error, {:definition_read, reason}}
    end
  end

  @doc "按目录已验证的子链接取得本请求闭包；不存在的id显式失败。"
  def closure(catalog, ids), do: visit(catalog, ids, MapSet.new())

  defp visit(_catalog, [], seen), do: {:ok, Enum.sort(seen)}

  defp visit(catalog, [id | rest], seen) do
    if MapSet.member?(seen, id) do
      visit(catalog, rest, seen)
    else
      case Map.fetch(catalog, id) do
        {:ok, entry} -> visit(catalog, entry.child_ids ++ rest, MapSet.put(seen, id))
        :error -> {:error, :definition_not_found}
      end
    end
  end

  defp read_directory(nil), do: []

  defp read_directory(path) do
    for name <- File.ls!(path), Path.extname(name) == ".vxpd" do
      source = Path.expand(name, path)
      bytes = DiskCodec.read_file!(source)
      {:ok, definition} = Prefab.decode(bytes)

      {name, :crypto.hash(:sha256, bytes),
       %{source: source, bytes: byte_size(bytes), definition: definition}}
    end
  end
end
