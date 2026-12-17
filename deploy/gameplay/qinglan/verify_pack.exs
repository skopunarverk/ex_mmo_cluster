# 在 apps/voxel_region 执行 mix run --no-start ../../deploy/gameplay/qinglan/verify_pack.exs
# 仅作者重建时追加 --build，使用同级 Voxim 的冻结发布目录。
alias VoxelRegion.Prefab
alias VoxelRegion.Prefab.{Catalog, DiskCodec}
dir = Path.join(__DIR__, "prefabs")
path = Path.join(__DIR__, "properties.json")
manifest = Path.join(dir, "manifest.json")
hex = fn bytes -> Base.encode16(bytes, case: :lower) end
sha = fn bytes -> hex.(:crypto.hash(:sha256, bytes)) end

roots = [{"stone_hearth_forge.vxpd", "石砌熔炼锻炉", 24}, {"ore_wash_sluice.vxpd", "简易洗矿溜槽", 49}]

decor = %{"file" => "fine64_decor.vxpd", "name" => "青石拱门"}
ore_sense = VoxelRegion.World.Items.starter_prospect_tool()

if System.argv() == ["--build"] do
  digest = "d895178a66784aba51c15da909ad6d6c0a546d1488f5923f6fb054318ad08199"

  raw =
    File.read!(
      Path.expand(
        "../../../../Voxim/Content/Voxel/Properties/Playable/Published/#{digest}.json",
        __DIR__
      )
    )

  ^digest = sha.(raw)

  data =
    Jason.decode!(raw)
    |> Map.put("items", MmoContracts.Items.default_raw_items())
    |> Map.update!("tags", &(&1 ++ [Map.take(ore_sense, ["id", "display_name"])]))
    |> Map.update!("tools", fn tools ->
      Enum.map(tools, fn
        %{"tool_id" => 24, "action" => "ore.sort"} = tool ->
          Map.put(tool, "sluice_core_materials", [49])

        tool ->
          tool
      end) ++ [ore_sense]
    end)

  File.write!(path, Jason.encode!(data))

  # Y 向上，锻台正面留空，溜槽底板的上表面可接触水。
  forge =
    for(x <- -1..1, z <- -1..1, do: {{x, 0, z}, 11}) ++
      for(x <- -1..1, y <- 1..2, do: {{x, y, 1}, 11}) ++
      [{{-1, 1, 0}, 11}, {{1, 1, 0}, 11}, {{0, 1, 0}, 24}, {{0, 3, 1}, 11}]

  sluice =
    for(z <- -2..2, do: {{0, 0, z}, 49}) ++
      for(x <- [-1, 1], z <- -2..2, do: {{x, 1, z}, 19}) ++
      for x <- [-1, 1], z <- [-2, 2], do: {{x, 0, z}, 11}

  rows =
    for {{file, name, _}, macros} <- Enum.zip(roots, [forge, sluice]) do
      bytes = Prefab.encode(%{cells: [], macro_cells: macros, children: []})
      File.write!(Path.join(dir, file), DiskCodec.encode!(bytes))
      %{"file" => file, "name" => name}
    end

  File.write!(manifest, Jason.encode!(rows ++ [decor], pretty: true) <> "\n")
end

props = VoxelRegion.Damage.load(path)
^ore_sense = props.tools[25]
true = Jason.decode!(props.raw_bytes)["items"] == MmoContracts.Items.default_raw_items()
%{"action" => "ore.sort", "sluice_core_materials" => [49]} = props.tools[24]
{:ok, catalog, system, published} = Catalog.open_with_roots(dir, nil)
3 = map_size(catalog)
3 = length(published)
%{publisher: 0, id: fine_id, name: fine_name} = List.last(published)
true = fine_id == Prefab.Fine.id() and fine_name == decor["name"]
fine = Map.fetch!(catalog, fine_id)
true = Path.basename(fine.source) == decor["file"]
%{counts: %{11 => 2124}, representatives: reps} = fine.summary.fine
14 = length(reps)
{:ok, fine_bytes} = Catalog.read(fine)
{:ok, leaf} = Prefab.decode(fine_bytes)
^fine_bytes = Prefab.encode(leaf)
IO.puts("VXPD #{decor["file"]} #{hex.(fine_id)} n_fine=2124 q=#{div(2124*VoxelRegion.Damage.material_units(props),512)}")
true = system == MapSet.new(published, & &1.id)

for {{file, name, core}, root} <- Enum.zip(roots, published) do
  %{id: id, name: ^name, publisher: 0} = root
  descriptor = Map.fetch!(catalog, id)
  true = Path.basename(descriptor.source) == file
  {:ok, [^id]} = Catalog.closure(catalog, [id])
  {:ok, bytes} = Catalog.read(descriptor)
  {:ok, %{children: [], macro_cells: cells}} = Prefab.decode(bytes)
  true = Enum.any?(cells, fn {_, m} -> m == core end)
  IO.puts("VXPD #{file} #{hex.(id)}")
end

# 包摘要为按相对路径升序排列的 sha256sum 清单（含末尾 LF）的 SHA-256。
files = [path, manifest | Path.wildcard(Path.join(dir, "*.vxpd"))]
5 = length(files)

sums =
  for file <- Enum.sort(files), into: "" do
    "#{sha.(File.read!(file))}  #{Path.relative_to(file, __DIR__)}\n"
  end

IO.write(sums)
IO.puts("pack SHA-256 #{sha.(sums)}")
