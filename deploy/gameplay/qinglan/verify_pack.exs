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

fines = [
  {"fine64_decor.vxpd", "青石拱门", Prefab.Fine.id(), 2124, 14, 1},
  {"fine64_solid.vxpd", "精雕石砌壁垛", Prefab.Fine.solid_id(), 86016, 168, 0},
  {"fine64_solid_alt.vxpd", "阶梯石墩", Prefab.Fine.solid_alt_id(), 45056, 88, 0}
]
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

  fine_rows = for {file, name, _, _, _, _} <- fines, do: %{"file" => file, "name" => name}
  File.write!(manifest, Jason.encode!(rows ++ fine_rows, pretty: true) <> "\n")
end

props = VoxelRegion.Damage.load(path)
^ore_sense = props.tools[25]
true = Jason.decode!(props.raw_bytes)["items"] == MmoContracts.Items.default_raw_items()
%{"action" => "ore.sort", "sluice_core_materials" => [49]} = props.tools[24]
{:ok, catalog, system, published} = Catalog.open_with_roots(dir, nil)
5 = map_size(catalog)
5 = length(published)
for {file, fine_name, expected_id, expected_n, expected_bricks, expected_flags} <- fines do
  %{publisher: 0, id: ^expected_id, name: ^fine_name} = Enum.find(published, &(&1.id == expected_id))
  fine = Map.fetch!(catalog, expected_id)
  true = Path.basename(fine.source) == file
  %{flags: ^expected_flags, counts: %{11 => ^expected_n}, representatives: reps} = fine.summary.fine
  ^expected_bricks = length(reps)
  {:ok, fine_bytes} = Catalog.read(fine)
  {:ok, leaf} = Prefab.decode(fine_bytes)
  ^fine_bytes = Prefab.encode(leaf)
  IO.puts("VXPD #{file} #{hex.(expected_id)} flags=#{expected_flags} n_fine=#{expected_n} q=#{div(expected_n * VoxelRegion.Damage.material_units(props), 512)}")
end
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
7 = length(files)

sums =
  for file <- Enum.sort(files), into: "" do
    "#{sha.(File.read!(file))}  #{Path.relative_to(file, __DIR__)}\n"
  end

IO.write(sums)
IO.puts("pack SHA-256 #{sha.(sums)}")
