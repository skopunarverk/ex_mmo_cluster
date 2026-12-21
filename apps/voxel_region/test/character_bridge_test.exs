defmodule VoxelRegion.CharacterBridgeTest do
  @moduledoc """
  权威层单测（水平扩展 D1 / Slice 1B）：
  1. 两片独立 `VoxelRegion.World`（模拟 Zone 1 与 Zone 2）共享 PG `character_server` 唯一真值：
     - 跨片材料余额、装备面板（含 `mining_power`）、物品堆叠与预制件商业授权即时同步；
     - 任一 `World` 的 GenServer 状态中均不保留已外迁的 7 类角色资产（零双真值、零切点膨胀）；
  2. `CharacterServer.Migration.backfill_from_voxel_tables/1` 幂等回填旧版 `voxel_world_globals` 与
     `voxel_world_state`，重复执行零重复发料且不覆写已产生的新交易状态。
  """
  use ExUnit.Case, async: false

  alias CharacterServer.{Assets, CreativeTrade, Economy, Market, Migration}
  alias DataService.Repo
  alias VoxelRegion.{OverlayLog, World}

  @micro 4_096
  @catalog Path.expand(
             "../../../../Voxim/Content/Voxel/Properties/Playable/Published/d895178a66784aba51c15da909ad6d6c0a546d1488f5923f6fb054318ad08199.json",
             __DIR__
           )

  setup_all do
    MmoTest.Database.start!()
    :ok
  end

  setup do
    Ecto.Adapters.SQL.query!(
      Repo,
      """
      TRUNCATE TABLE
        character_asset_receipts,
        character_materials,
        character_items,
        character_loadouts,
        character_caster_state,
        character_beacon_attunements,
        character_food_receipts,
        prefab_license_holders,
        prefab_licenses,
        market_deliveries,
        market_orders,
        economy_contracts,
        economy_entries,
        economy_transactions,
        economy_settlements,
        economy_accounts,
        voxel_world_globals,
        voxel_world_state
      RESTART IDENTITY CASCADE
      """,
      []
    )

    root =
      Path.join(
        System.tmp_dir!(),
        "character_bridge_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    for sub <- ["zone1/prefabs", "zone2/prefabs"] do
      File.mkdir_p!(Path.join(root, sub))
    end

    catalog = Path.join(root, "catalog.json")

    data =
      @catalog
      |> File.read!()
      |> Jason.decode!()
      |> Map.put("items", MmoContracts.Items.default_raw_items())

    File.write!(catalog, Jason.encode!(data))
    on_exit(fn -> File.rm_rf!(root) end)

    w1 =
      start_supervised!(
        Supervisor.child_spec(
          {World,
           source: VoxelRegion.TestSupport.Source,
           root: Path.join(root, "zone1"),
           observer: self(),
           name: nil,
           log: OverlayLog.File,
           world_id: "zone1",
           property_catalog_path: catalog,
           prefab_catalog_path: Path.join(root, "zone1/prefabs"),
           production_materials: [11, 16, 19, 24]},
          id: :world_zone1
        )
      )

    w2 =
      start_supervised!(
        Supervisor.child_spec(
          {World,
           source: VoxelRegion.TestSupport.Source,
           root: Path.join(root, "zone2"),
           observer: self(),
           name: nil,
           log: OverlayLog.File,
           world_id: "zone2",
           property_catalog_path: catalog,
           prefab_catalog_path: Path.join(root, "zone2/prefabs"),
           production_materials: [11, 16, 19, 24]},
          id: :world_zone2
        )
      )

    %{w1: w1, w2: w2}
  end

  defp actor(cid) do
    base = %{cid: cid, player: self(), gate: self(), eye: {2.5, 2.5, 2.5}, feet: {2.5, 1.0, 2.5}, tick_us: 16_667}
    Map.merge(base, %{identity: {cid, 1}, received_us: 100_000, clock_node: node(), refresh: fn _, _ -> {:ok, base} end})
  end

  test "双独立 WorldShard 共享 PG 角色资产真值，且 World 内部不持有外迁角色账本", %{w1: w1, w2: w2} do
    cid_a = 9001
    cid_b = 9002

    # 1. 在 Zone 1 补给材料并制作、装备石镐 → Zone 2 立即看到一致的材料余额与装备面板
    assert {:ok, _} = World.material_supply(w1, cid_a, "z1-kit", %{11 => 32 * @micro, 19 => 16 * @micro, 16 => 8 * @micro})
    assert {:ok, _} = World.craft_item(w1, actor(cid_a), %{item_id: 1, slots: [{"head", 11}]})
    assert {:ok, sheet1} = World.equip_item(w1, cid_a, :main_hand, 1, [{"head", 11}])

    assert World.equipment_state(w2, cid_a) == sheet1
    assert [%{item_id: 1, count: 1}] = World.item_balances(w2, cid_a)

    z2_mats = Map.new(World.material_balances(w2, cid_a), &{&1.material, &1.balance})
    assert z2_mats[16] == 8 * @micro

    # 2. 在市集直接卖出 Zone 1 获得的材料 → Zone 1 与 Zone 2 同步看到扣减后余额
    assert {:ok, _} = Economy.grant("bridge-9001", {:character, cid_a}, 500)

    assert {:ok, _} =
             Market.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: cid_a,
                 request_id: 1,
                 action: :place_sell,
                 asset_kind: 1,
                 asset_id: 16,
                 unit_price: 50,
                 quantity: 2
               },
               scene_id: 1,
               position: {16.0, 517.0, 32.0}
             )

    assert Map.new(World.material_balances(w1, cid_a), &{&1.material, &1.balance})[16] == 6 * @micro
    assert Map.new(World.material_balances(w2, cid_a), &{&1.material, &1.balance})[16] == 6 * @micro

    # 3. Zone 1 发布蓝图并设价 → CharacterServer.CreativeTrade 购买 → Zone 1 与 Zone 2 均认账
    bytes = VoxelRegion.Prefab.encode(%{cells: [{{0, 0, 0}, 11}], children: []})
    assert {:ok, def_id} = World.publish_prefab(w1, actor(cid_a), bytes, "跨区蓝图")
    assert {:ok, _} = World.set_prefab_license(w1, actor(cid_a), def_id, :licensed_royalty, 300)
    assert {:ok, _} = Economy.grant("bridge-9002", {:character, cid_b}, 1_000)

    assert {:ok, _} =
             CreativeTrade.buy_prefab_license(cid_b, def_id,
               scene_id: 1,
               purchase_id: "xshard-1",
               expected_price: 300
             )

    assert World.prefab_license_status(w1, def_id, cid_b).licensed
    assert World.prefab_license_status(w2, def_id, cid_b).licensed

    # 4. 验证两片 World 内存中均未滞留已外迁的角色账本字段
    for w <- [w1, w2] do
      st = :sys.get_state(w)
      assert st.material_balances == %{}
      assert st.item_balances == %{}
      assert st.equipped_loadouts == %{}
      assert st.prefab_licenses == %{}
      assert st.caster_energy == %{}
      assert st.beacon_attunements == %{}
      assert st.food_receipts == %{}
    end
  end

  test "Migration.backfill_from_voxel_tables/1 幂等回填旧版全局表与实体表，重复执行零覆盖" do
    cv = 77
    def_id = :crypto.hash(:sha256, "legacy-prefab-1")

    legacy_globals = %{
      material_balances: %{{501, 16} => 12_288},
      phase_inventory: %{{501, 16} => {42.5, 12_288}},
      caster_energy: %{501 => 950_000},
      beacon_attunements: %{501 => ["qinglan_square"]}
    }

    Ecto.Adapters.SQL.query!(
      Repo,
      "INSERT INTO voxel_world_globals (content_version, cut_seq, payload) VALUES ($1, 10, $2)",
      [cv, VoxelRegion.World.PageCodec.encode_term(legacy_globals)]
    )

    legacy_items = %{items: %{{1, [{"head", 11}]} => 2}, loadout: %{main_hand: {1, [{"head", 11}]}}}

    Ecto.Adapters.SQL.query!(
      Repo,
      "INSERT INTO voxel_world_state (content_version, domain, entity_key, cut_seq, payload) VALUES ($1, 1, $2, 10, $3)",
      [cv, <<501::unsigned-64>>, VoxelRegion.World.PageCodec.encode_term(legacy_items)]
    )

    legacy_license = %{owner: 501, mode: :licensed_royalty, price: 400, holders: MapSet.new([502])}

    Ecto.Adapters.SQL.query!(
      Repo,
      "INSERT INTO voxel_world_state (content_version, domain, entity_key, cut_seq, payload) VALUES ($1, 2, $2, 10, $3)",
      [cv, def_id, VoxelRegion.World.PageCodec.encode_term(legacy_license)]
    )

    assert {:ok, report1} = Migration.backfill_from_voxel_tables(cv)
    assert report1.materials_backfilled == 1
    assert report1.items_backfilled == 1
    assert report1.licenses_backfilled == 1
    assert Assets.material_balance(501, 16) == 12_288
    assert Assets.item_count(501, 1, [{"head", 11}]) == 2
    assert Assets.loadout(501) == %{main_hand: {1, [{"head", 11}]}}
    assert Assets.caster_state(501).energy_mj == 950_000
    assert Assets.beacon_attuned?(501, "qinglan_square")
    assert Assets.prefab_authorized?(def_id, 502)

    # 发生新交易后再次重跑回填，绝不覆写已更新余额
    assert {:ok, _} = Assets.supply_materials(501, "post-migration-add", %{16 => 1_000})
    assert {:ok, _} = Migration.backfill_from_voxel_tables(cv)
    assert Assets.material_balance(501, 16) == 13_288
  end
end
