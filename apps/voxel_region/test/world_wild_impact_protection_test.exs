defmodule VoxelRegion.WorldWildImpactProtectionTest do
  use ExUnit.Case, async: false

  alias MmoContracts.Voxel.Payload
  alias VoxelRegion.{Access, Protection, World}
  alias VoxelRegion.World.Projectiles
  alias VoxelRegion.TestSupport.{Log, Source}

  defp cell_material(w, cell) do
    VoxelRegion.TestSupport.payload(w, 0, {0, 0, 0})
    |> Payload.material(Payload.local({0, 0, 0}, cell))
  end

  setup do
    root =
      Path.join(
        System.tmp_dir!(),
        "p2_wild_impact_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(root)
    catalog = Path.join(root, "properties.json")

    materials =
      for id <- 0..23 do
        case id do
          0 ->
            %{
              material_id: 0,
              max_hp_per_macro: 0.0,
              defense: 0.0,
              tags: [],
              responses: [%{action: "damage", multiplier: 1.0}]
            }

          1 ->
            # 脆土/木类方块：defense 2.0, max_hp 100.0
            %{
              material_id: 1,
              max_hp_per_macro: 100.0,
              defense: 2.0,
              tags: [],
              responses: [%{action: "damage", multiplier: 1.0}]
            }

          2 ->
            # 硬石材：defense 80.0, max_hp 300.0
            %{
              material_id: 2,
              max_hp_per_macro: 300.0,
              defense: 80.0,
              tags: [],
              responses: [%{action: "damage", multiplier: 1.0}]
            }

          _ ->
            %{
              material_id: id,
              max_hp_per_macro: 100.0,
              defense: 2.0,
              tags: [],
              responses: [%{action: "damage", multiplier: 1.0}]
            }
        end
      end

    File.write!(
      catalog,
      Jason.encode!(%{
        schema_version: 1,
        tags: [%{id: "damage"}],
        materials: materials,
        tools: [
          %{
            tool_id: 1,
            action: "damage",
            power: 50.0,
            range_macro: 6.0,
            interval_seconds: 0.2,
            target_mode: "precise"
          }
        ]
      })
    )

    world =
      start_supervised!(
        {World,
         [
           source: Source,
           world_profile: VoxelRegion.TestSupport.isolated_profile(),
           log: Log,
           root: root,
           observer: self(),
           name: nil,
           property_catalog_path: catalog,
           production_materials: [1, 2]
         ]}
      )

    {:ok, _} = World.apply_edits(world, [{{2, 1, 2}, 1}, {{4, 1, 2}, 2}, {{6, 1, 2}, 1}])

    {:ok, _} =
      World.author_regions(world, [
        %{holder: {:character, 1001}, min: {5, 1}, max: {7, 3}}
      ])

    on_exit(fn -> File.rm_rf(root) end)
    {:ok, world: world}
  end

  test "有主权/产权保护方块对野怪重击绝对零损伤，无主野外脆块走统一 Damage 扣血破毁且零采掘掉落，硬石材抵抗", %{world: w} do
    # 1. 有产权保护的方块：显式拒绝，HP 与体素材料纹丝不动
    assert {:error, :protected_region} = World.wild_impact(w, 7, {6, 1, 2}, %{power: 62.0})
    assert cell_material(w, {6, 1, 2}) == 1

    # 2. 无主野外脆块：首次扣 60 HP（62 - 2 = 60），仍存在；二次归零破毁成空气，且不发采掘物料
    assert {:ok, %{destroyed: false, hp: 40.0}} =
             World.wild_impact(w, 7, {2, 1, 2}, %{power: 62.0})

    assert cell_material(w, {2, 1, 2}) == 1

    assert {:ok, %{destroyed: true, hp: +0.0}} =
             World.wild_impact(w, 7, {2, 1, 2}, %{power: 62.0})

    assert cell_material(w, {2, 1, 2}) == 0
    assert Enum.all?(World.material_balances(w, 1001), &(&1.balance == 0))

    # 3. 无主野外硬石材（defense 80 >= power 62）：被材料防御抵抗，无损
    assert {:ok, :resisted} = World.wild_impact(w, 7, {4, 1, 2}, %{power: 62.0})
    assert cell_material(w, {4, 1, 2}) == 2
  end

  test "Access 主体 {:mob, id} 只允许写无主野外格，拒绝任何个人/公会/中立行会/冻结保护区" do
    p =
      Protection.new()
      |> Protection.apply(%{
        {1, 0} => %{holder: {:character, 1}, min: {0, 0}, max: {2, 2}},
        {2, 0} => %{holder: {:guild, 9}, min: {10, 10}, max: {12, 12}},
        {3, 0} => %{holder: {:order, 3}, min: {20, 20}, max: {22, 22}},
        {4, 0} => %{holder: {:character, 2}, min: {30, 30}, max: {32, 32}, lifecycle: :frozen_grace}
      })

    assert Access.writable?({:mob, 99}, p, [{5, 1, 5}])
    refute Access.writable?({:mob, 99}, p, [{1, 1, 1}])
    refute Access.writable?({:mob, 99}, p, [{11, 1, 11}])
    refute Access.writable?({:mob, 99}, p, [{21, 1, 21}])
    refute Access.writable?({:mob, 99}, p, [{31, 1, 31}])
  end

  test "投射物同拍接触裁决严格遵守 盾 > 地形 > 胶囊" do
    shield = {:structure, 0.5, {1, 0}}
    terrain = {:terrain, 0.5, {1, 1, 1}}
    person = {0.5, %{id: 1001}}

    # 三者等时：盾胜出
    assert Projectiles.select_earliest_contact(shield, terrain, person) == shield
    # 无盾、地形与胶囊等时：地形胜出（命中前一拍立墙可挡下）
    assert Projectiles.select_earliest_contact(nil, terrain, person) == terrain
    # 胶囊严格早于地形与盾（命中后一拍才立墙）：胶囊胜出
    assert Projectiles.select_earliest_contact(
             {:structure, 0.6, {1, 0}},
             {:terrain, 0.6, {1, 1, 1}},
             {0.4, %{id: 1001}}
           ) == {:person, {0.4, %{id: 1001}}}
  end
end
