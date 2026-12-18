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

ore_sense = VoxelRegion.World.Items.starter_prospect_tool()

# 清岚五档采掘硬度与血量表（严格复用既有 max(0, power - defense) * multiplier 权威公式，不改冻结基础目录与线协议）。
mining_tiers = %{
  # 软土/表层覆盖（徒手 2 击 / 1.0 s，铜镐 1 击）
  1 => {50, 2}, 2 => {50, 2}, 3 => {50, 2}, 4 => {50, 2}, 5 => {50, 2}, 6 => {50, 2}, 7 => {50, 2}, 8 => {50, 2},
  # 木质（徒手 2 击）
  19 => {70, 2}, 49 => {70, 2},
  # 常见岩层与煤矿（徒手 5 击，石镐 4 击，铜镐 2 击）
  9 => {100, 10}, 10 => {100, 10}, 11 => {100, 10}, 12 => {100, 10}, 14 => {100, 10}, 15 => {100, 10},
  # 坚岩与初阶铜矿（徒手 9 击，石镐 6 击，铜镐 2 击）
  13 => {120, 16}, 16 => {120, 16}, 89 => {120, 16},
  # 深层铁矿与富铜（徒手 27 击，石镐 14 击，铜镐 3 击）
  17 => {160, 24}, 90 => {160, 24},
  # 深层珍稀与锻造金属（徒手 0 伤 :ineffective_tool，石镐可慢凿，铜镐 5 击）
  18 => {200, 32}, 23 => {200, 32}, 24 => {200, 32}, 40 => {200, 32}
}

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
    |> Map.update!("materials", fn mats ->
      Enum.map(mats, fn mat ->
        case Map.get(mining_tiers, mat["material_id"]) do
          {hp, defn} -> Map.merge(mat, %{"max_hp_per_macro" => hp, "defense" => defn})
          nil -> mat
        end
      end)
    end)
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

  File.write!(manifest, Jason.encode!(rows, pretty: true) <> "\n")
end

props = VoxelRegion.Damage.load(path)
^ore_sense = props.tools[25]
true = Jason.decode!(props.raw_bytes)["items"] == MmoContracts.Items.default_raw_items()
%{"action" => "ore.sort", "sluice_core_materials" => [49]} = props.tools[24]
# 校验五档硬度与徒手→石镐→铜镐阶梯单调生效（金矿徒手 0 伤、石镐可敲、铜镐 5 击破）
for {mid, {hp, defn}} <- mining_tiers do
  %{"max_hp_per_macro" => ^hp, "defense" => ^defn} = props.materials[mid]
end

bare_pick = props.tools[1]
{:ok, stone_design} = MmoContracts.Items.design(props.items, 1)
{:ok, copper_design} = MmoContracts.Items.design(props.items, 2)
stone_pick = Map.put(bare_pick, "power", MmoContracts.Items.derive_stats(props.items, stone_design, [{"head", 11}]).power)
copper_pick = Map.put(bare_pick, "power", MmoContracts.Items.derive_stats(props.items, copper_design, [{"head", 24}]).power)
true = VoxelRegion.Damage.amount(props.materials[18], bare_pick, 0) == 0.0
true = VoxelRegion.Damage.amount(props.materials[18], stone_pick, 0) > 0.0
true = ceil(props.materials[18]["max_hp_per_macro"] / VoxelRegion.Damage.amount(props.materials[18], copper_pick, 0)) == 5
true = ceil(props.materials[17]["max_hp_per_macro"] / VoxelRegion.Damage.amount(props.materials[17], copper_pick, 0)) == 3
true = VoxelRegion.Damage.amount(props.materials[88], copper_pick, 0) == 0.0
{:ok, catalog, system, published} = Catalog.open_with_roots(dir, nil)
2 = map_size(catalog)
2 = length(published)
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
4 = length(files)

sums =
  for file <- Enum.sort(files), into: "" do
    "#{sha.(File.read!(file))}  #{Path.relative_to(file, __DIR__)}\n"
  end

IO.write(sums)
IO.puts("pack SHA-256 #{sha.(sums)}")
