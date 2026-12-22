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

  alias VoxelRegion.TestSupport.{MagicWorld, WorldClock}
  @micro 4_096
  @catalog Path.expand(
             "../../../../Voxim/Content/Voxel/Properties/Playable/Published/d895178a66784aba51c15da909ad6d6c0a546d1488f5923f6fb054318ad08199.json",
             __DIR__
           )

  setup_all do
    MmoTest.Database.start!()
    :ok
  end

  setup context do
    # 同时重置空间日志、页与前缀，避免只清 globals 留下不可恢复的旧切点。
    :ok =
      DataService.Voxel.OverlayLogStore.reset_world(
        VoxelRegion.TestSupport.Source.content_version(nil)
      )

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

    VoxelRegion.CharacterBridge.ensure_table()
    clock = start_supervised!({WorldClock, 0})
    server_clock = start_supervised!({Agent, fn -> 1_000_000_000 end})
    log = if context[:magic] && context[:magic] != :file, do: OverlayLog.Db, else: OverlayLog.File

    [{w1, opts}, {w2, _}] =
      for zone <- ["zone1", "zone2"] do
        opts = [
          source: VoxelRegion.TestSupport.Source,
          root: Path.join(root, zone),
          observer: self(),
          name: nil,
          log: log,
          world_id: zone,
          shard_id: "caster_#{context[:magic]}_#{zone}",
          clock: {WorldClock, clock},
          server_clock: {MagicWorld.Clock, server_clock},
          property_catalog_path: catalog,
          prefab_catalog_path: Path.join(root, "#{zone}/prefabs"),
          production_materials: [11, 16, 19, 24, 36]
        ]

        opts =
          if context[:magic] do
            Keyword.merge(opts,
              magic_catalog_path: VoxelRegion.Magic.Catalog.published_path(),
              thermal_environment_path: "test/fixtures/combustion/environment-radiation.json"
            )
          else
            opts
          end

        opts =
          if context[:water] do
            Keyword.merge(opts,
              log: VoxelRegion.TestSupport.HeldPageLog,
              production_materials: [19, 21],
              thermal_environment_path: "test/fixtures/combustion/environment-radiation.json",
              liquid_bounds: {{0, 0, 0}, {192, 1, 1}}
            )
          else
            opts
          end

        {start_supervised!({World, opts}, id: zone), opts}
      end

    %{w1: w1, w2: w2, clock: clock, server_clock: server_clock, west_opts: opts}
  end

  defp actor(cid) do
    base = %{
      cid: cid,
      player: self(),
      gate: self(),
      eye: {2.5, 2.5, 2.5},
      feet: {2.5, 1.0, 2.5},
      tick_us: 16_667
    }

    Map.merge(base, %{
      identity: {cid, 1},
      received_us: 100_000,
      clock_node: node(),
      refresh: fn _, _ -> {:ok, base} end
    })
  end

  test "双独立 WorldShard 共享 PG 角色资产真值，且 World 内部不持有外迁角色账本", %{w1: w1, w2: w2} do
    cid_a = 9001
    cid_b = 9002

    # 1. 在 Zone 1 补给材料并制作、装备石镐 → Zone 2 立即看到一致的材料余额与装备面板
    assert {:ok, _} =
             World.material_supply(w1, cid_a, "z1-kit", %{
               11 => 32 * @micro,
               19 => 16 * @micro,
               16 => 8 * @micro
             })

    assert {:ok, _} = World.craft_item(w1, actor(cid_a), %{item_id: 1, slots: [{"head", 11}]})
    assert {:ok, sheet1} = World.equip_item(w1, cid_a, :main_hand, 1, [{"head", 11}])

    assert World.equipment_state(w2, cid_a) == sheet1
    assert [%{item_id: 1, count: 1}] = World.item_balances(w2, cid_a)

    z2_mats = Map.new(World.material_balances(w2, cid_a), &{&1.material, &1.balance})
    assert z2_mats[16] == 8 * @micro
    seq = World.seq(w2)
    assert {:ok, grant} = World.material_supply(w1, cid_b, "other", %{16 => 5})
    assert {:ok, ^grant} = World.material_supply(w2, cid_b, "other", %{16 => 5})

    assert {:error, :material_supply_conflict} =
             World.material_supply(w2, cid_b, "other", %{16 => 6})

    expected = [%{character: cid_b, material: 16, units: 5}]
    assert World.material_snapshot(w2, [cid_b], []).material_balances == expected

    assert World.simulation_snapshot(w2, [cid_b], {{0, 0, 0}, {1, 1, 1}}).material_balances ==
             expected

    assert World.seq(w2) == seq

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

    assert Map.new(World.material_balances(w1, cid_a), &{&1.material, &1.balance})[16] ==
             6 * @micro

    assert Map.new(World.material_balances(w2, cid_a), &{&1.material, &1.balance})[16] ==
             6 * @micro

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

  test "隔离服与共享服同角色同来源互不串账", %{w1: west, west_opts: opts} do
    profile = VoxelRegion.TestSupport.isolated_profile()
    root = Path.join(opts[:root], "isolated")
    File.mkdir_p!(root)

    isolated =
      start_supervised!(
        {World,
         Keyword.merge(opts, root: root, world_profile: profile, world_id: profile.world_id)},
        id: :isolated
      )

    assert {:ok, _} = World.material_supply(west, 9090, "kit", %{16 => 5})
    assert {:ok, _} = World.material_supply(isolated, 9090, "kit", %{16 => 2})
    assert [%{units: 2}] = World.material_snapshot(isolated, [9090], []).material_balances
    assert [%{units: 5}] = World.material_snapshot(west, [9090], []).material_balances
  end

  test "共享进食实时投递与冷重登使用同一 PG 游标，确认不波及他人", %{w1: w, west_opts: opts} do
    cid = 9003

    assert {:ok, other} =
             Assets.record_food_receipt(9004, "other-food", %{protein_g: 1, energy_j: 1})

    assert {:ok, _} = World.material_supply(w, cid, "food", %{36 => 262_144})
    assert {:ok, _} = World.apply_edit(w, {1, 1, 1}, 11)

    snapshot = fn world ->
      ref = make_ref()

      :ok =
        World.canonical_snapshot_and_subscribe(world, {{0, 0, 0}, {1, 1, 1}}, self(), ref, false)

      assert_receive {:canonical_snapshot, ^ref, view}, 5_000
      view.food_receipts
    end

    refute snapshot.(w)[cid]
    before = World.seq(w)

    eat = %{
      request_id: 1,
      client_intent_seq: 1,
      logical_scene_id: 1,
      action: 5,
      coord: {0, 0, 0},
      tool_id: 1,
      material: 36
    }

    assert {:ok, id} = World.production_intent(w, actor(cid), eat)
    refute id == World.seq(w)
    assert_receive {:canonical_delta, %{transaction: %{food_receipts: receipts}}}, 5_000
    assert [%{transaction: %{food_receipts: ^receipts}}] = World.canonical_deltas_after(w, before)
    assert receipts == %{cid => %{id => %{protein_g: 1.08, energy_j: 75_362.4}}}
    assert {:ok, ^id} = World.production_intent(w, actor(cid), eat)
    assert Assets.material_balance(cid, 36) == 0
    stop_supervised!("zone1")
    restarted = start_supervised!({World, opts}, id: "zone1")
    assert snapshot.(restarted)[cid] == receipts[cid]
    assert :ok = World.ack_food_receipts(restarted, cid, id)
    assert :ok = World.ack_food_receipts(restarted, cid, id)
    refute snapshot.(restarted)[cid]
    assert [%{seq: ^other}] = Assets.food_receipts(9004)
  end

  @tag :water
  test "跨冷页延期释放视图，重入读取另一片新增的水且仅扣一次", %{west_opts: opts, w2: east, w1: w} do
    alias VoxelRegion.TestSupport.HeldPageLog

    cid = 9005
    capacity = 2_097_152
    assert {:ok, _} = World.apply_edit(w, {128, 0, 0}, 19)
    assert {:ok, _} = World.material_supply(w, cid, "water", %{21 => 127 * capacity})
    assert {266_338_304, energy, 266_338_304.0} = Assets.material_phase(cid, 21)
    assert_in_delta energy, 127 * (334_000_000 + 4_180_000 * 20), 0.0001

    assert World.simulation_snapshot(east, [cid], {{0, 0, 0}, {1, 1, 1}}).phase_inventory == %{
             {cid, 21} => {energy, 266_338_304.0}
           }

    send(w, :liquid_commit)
    assert :ok = World.compact(w)
    stop_supervised!("zone1")
    w = start_supervised!({World, opts}, id: "zone1")
    path = HeldPageLog.open(opts[:root], World.content_version(w))
    :persistent_term.put({HeldPageLog, path}, self())
    on_exit(fn -> :persistent_term.erase({HeldPageLog, path}) end)
    fill = fn -> World.liquid_fill(w, cid, "fill", 21, {0, 0, 0}, 0) end
    task = Task.async(fill)
    assert_receive {:holding_read, reader}, 5_000
    assert :sys.get_state(w).character_ctx == nil
    assert {:ok, _} = World.material_supply(east, cid, "extra", %{21 => capacity})
    send(reader, :continue_read)
    assert {:ok, %{cells: 128} = receipt} = Task.await(task, 15_000)
    assert {:ok, ^receipt} = fill.()
    assert Assets.material_phase(cid, 21) === {0, 0.0, 0.0}
    emptied = World.material_snapshot(east, [cid], [])
    assert emptied.material_balances == [%{character: cid, material: 21, units: 0}]
    assert emptied.phase_inventory == %{{cid, 21} => {0.0, 0.0}}
  end

  test "Migration.backfill_from_voxel_tables/1 幂等回填旧版全局表与实体表，重复执行零覆盖" do
    cv = 77
    def_id = :crypto.hash(:sha256, "legacy-prefab-1")

    legacy_globals = %{
      material_balances: %{{501, 16} => 12_288},
      phase_inventory: %{{501, 16} => {42.5, 12_287.625}},
      caster_energy: %{501 => 950_000},
      beacon_attunements: %{501 => ["qinglan_square"]}
    }

    Ecto.Adapters.SQL.query!(
      Repo,
      "INSERT INTO voxel_world_globals (content_version, cut_seq, payload) VALUES ($1, 10, $2)",
      [cv, VoxelRegion.World.PageCodec.encode_term(legacy_globals)]
    )

    legacy_items = %{
      items: %{{1, [{"head", 11}]} => 2},
      loadout: %{main_hand: {1, [{"head", 11}]}}
    }

    Ecto.Adapters.SQL.query!(
      Repo,
      "INSERT INTO voxel_world_state (content_version, domain, entity_key, cut_seq, payload) VALUES ($1, 1, $2, 10, $3)",
      [cv, <<501::unsigned-64>>, VoxelRegion.World.PageCodec.encode_term(legacy_items)]
    )

    legacy_license = %{
      owner: 501,
      mode: :licensed_royalty,
      price: 400,
      holders: MapSet.new([502])
    }

    Ecto.Adapters.SQL.query!(
      Repo,
      "INSERT INTO voxel_world_state (content_version, domain, entity_key, cut_seq, payload) VALUES ($1, 2, $2, 10, $3)",
      [cv, def_id, VoxelRegion.World.PageCodec.encode_term(legacy_license)]
    )

    assert {:ok, report1} = Migration.backfill_from_voxel_tables(cv)
    assert report1.materials_backfilled == 1
    assert report1.items_backfilled == 1
    assert report1.licenses_backfilled == 1
    assert {12_288, 42.5, 12_287.625} = Assets.material_phase(501, 16)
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
    assert {13_288, 42.5, 12_287.625} = Assets.material_phase(501, 16)
  end

  @tag :magic
  test "西片施法后东片立即按扣后余额报价，两片均不驻留角色账", %{w1: west, w2: east} do
    alias VoxelRegion.TestSupport
    World.caster_map_entry(west, 101, "map_entry:join:101:1", self(), make_ref())
    a = MagicWorld.player(west, 101, 0.5, 1)
    a = Map.merge(a, %{received_us: 1_000_000, clock_node: node()})
    catalog = VoxelRegion.Magic.Catalog.load(VoxelRegion.Magic.Catalog.published_path())
    {:ok, _} = World.apply_edits(west, [{{0, 0, 0}, 11}])
    {:ok, _} = World.apply_edits(east, [{{0, 0, 0}, 11}])

    request = %{
      request_id: 1,
      client_intent_seq: 1,
      logical_scene_id: 1,
      action: 1,
      catalog_digest: catalog.digest,
      direction: {0.0, -1.0, 0.0},
      micro: {0, 0, 0},
      granularity: 0,
      incarnation: 0,
      owner: {0, 0},
      material: 0,
      program:
        Base.decode16!(
          "020101000700010002000032000000000000010010006401001b06ce01001e7530010001002201002c00",
          case: :lower
        )
    }

    assert {:ok, %{outcome: nil, caster: %{energy_j: left}}} = TestSupport.spell(west, a, request)
    assert left < 5_000_000.0

    assert {:ok, %{caster: %{energy_j: ^left}}} =
             World.spell_intent(east, a, %{request | action: 0})

    assert {:ok, %{energy_j: ^left}} = World.caster_state(east, a.cid)
    assert Assets.caster_state(a.cid).energy_mj == round(left * 1000)
    World.caster_map_entry(east, a.cid, "map_entry:beacon:2:101:1", self(), a.identity)
    assert {:ok, %{energy_j: 5.0e6}} = World.caster_state(east, a.cid)

    for w <- [west, east] do
      st = :sys.get_state(w)
      assert st.caster_energy == %{}
      refute Enum.any?(OverlayLog.Db.replay(elem(st.log, 1)), &Map.has_key?(&1, :caster_energy))
    end
  end

  @tag magic: :file
  test "文件日志配共享角色时，PG 拒绝开户不能追加文件", %{w1: west} do
    st = :sys.get_state(west)
    {OverlayLog.File, handle} = st.log
    assert {:ok, _} = Assets.ensure_caster_state(101, 123)
    # 故障注入只在日志边界模拟读后被另一片抢先开户。
    stale = %{st | caster_snapshot: %{101 => :unopened}}
    txn = %{seq: st.seq + 1, entries: [], coarse: [], caster_energy: %{101 => 9000}}

    assert {:error, :caster_revision_conflict} =
             World.Log.append_log(st, stale, txn, {:character, 101})

    assert OverlayLog.File.replay(handle) == []
    assert {:ok, %{energy_j: 0.123}} = World.send_caster_state(west, 101, 0, {self(), make_ref()})
    assert {:ok, %{energy_j: 5.0e6}} = World.send_caster_state(west, 102, 0, {self(), make_ref()})
    assert Assets.caster_state(102).granted_j == 5.0e6
    assert [record] = OverlayLog.File.replay(handle)
    refute Map.has_key?(record, :caster_energy)
  end

  @tag magic: :legacy
  test "共享服冷恢复丢弃旧切点和日志尾的施法账及材料副本", %{w1: west, west_opts: opts} do
    {:ok, _} = Assets.ensure_caster_state(101, 7000)
    assert :ok = World.compact(west)
    {OverlayLog.Db, handle} = :sys.get_state(west).log
    stop_supervised!("zone1")
    %{prefix: seq, globals: bytes} = OverlayLog.Db.load(handle)
    globals = World.Pages.decode(bytes)
    refute Map.has_key?(globals, :caster_energy)
    # 注入旧版持久化格式，分别让切点和尾日志污染不同角色。
    old =
      Map.merge(globals, %{
        seq: seq + 1,
        caster_energy: %{101 => 1},
        material_balances: %{{101, 16} => 10},
        phase_inventory: %{{101, 16} => {42.0, 0.5}}
      })

    :ok = OverlayLog.Db.publish(handle, seq + 1, [], World.PageCodec.encode_term(old))

    :ok =
      OverlayLog.Db.append(handle, %{
        seq: seq + 2,
        entries: [],
        coarse: [],
        caster_energy: %{102 => 2},
        material_balances: %{{102, 16} => 9}
      })

    restarted = start_supervised!({World, opts}, id: "zone1")
    assert :sys.get_state(restarted).caster_energy == %{}
    assert :sys.get_state(restarted).material_balances == %{}
    assert :sys.get_state(restarted).phase_inventory == %{}
    assert {:ok, %{energy_j: 7.0}} = World.caster_state(restarted, 101)
  end

  @tag magic: :supply
  test "热拍持续供能与自然吐纳按付款人结算，东片立即可见", %{w1: west, w2: east, server_clock: clock} do
    {:ok, _} = World.apply_edits(west, for(x <- -1..2, z <- -2..6, do: {{x, 0, z}, 11}))
    :ok = VoxelRegion.TestSupport.activate_simulation(west, {{-8, 0, -4}, {12, 6, 10}})
    a = MagicWorld.player(west, 101, 0.5, 1)

    c = %{
      w: west,
      clock: clock,
      catalog: VoxelRegion.Magic.Catalog.load(VoxelRegion.Magic.Catalog.published_path())
    }

    MagicWorld.build(c, a, "sustained_lamp", {0.0, 0.0, 1.0})
    before = Assets.caster_state(a.cid).energy_mj
    assert MagicWorld.tick(c).structure_feed_mj == 500_000
    assert Assets.caster_state(a.cid).energy_mj == before - 500_000

    contact =
      {:body_contact, a.cid, a.player,
       %{
         feet: a.feet,
         height: 1.8,
         radius: 0.35,
         skin_k: 306.15,
         capacity: 15_000.0,
         area: 1.8,
         tissue_k: 306.15,
         tissue_capacity: 20_000.0,
         tissue_g: 15.0
       }}

    send(west, contact)
    World.seq(west)
    Agent.update(clock, &(&1 + 5_000_000))
    send(west, contact)
    World.seq(west)
    after_mj = Assets.caster_state(a.cid).energy_mj
    assert after_mj > before - 500_000
    assert MagicWorld.balance(%{w: east}, a) == after_mj
    for w <- [west, east], do: assert(:sys.get_state(w).caster_energy == %{})
  end

  @tag magic: :mechanism
  test "安装吊灯及机构持续供能均从共享余额扣除", %{w1: west, w2: east, clock: clock} do
    a = MagicWorld.player(west, 101, 0.5, 1)
    :ok = GenServer.call(a.player, {:eye, {1.0, 2.25, 2.0}})
    {:ok, _} = World.apply_edit(west, :operator, {1, 0, 2}, 11)
    {:ok, id} = World.publish_prefab(west, a, VoxelRegion.PrefabFixture.bytes("chandelier"))
    ref = make_ref()
    :ok = World.canonical_snapshot_and_subscribe(west, {{0, 0, 0}, {1, 1, 1}}, self(), ref, false)
    assert_receive {:canonical_snapshot, ^ref, view}, 5_000
    {:ok, supply} = World.material_supply(west, a.cid, "mech", %{11 => 4096, 19 => 4096 * 6})
    r = %{definition_id: id, anchor: {8, 8, 16}, orientation: 0, client_intent_seq: 1}
    assert {:ok, birth} = World.prefab_intent(west, a, :voxel_prefab_place_v1, r)

    assert_receive {:canonical_delta,
                    %{
                      transaction_seq: ^birth,
                      transaction: %{operation: %{character: 101, kind: 2}}
                    }},
                   5_000

    assert [%{transaction_seq: ^supply}, %{transaction_seq: ^birth} = retained] =
             World.canonical_deltas_after(west, view.transaction_seq)

    refute Map.has_key?(retained.transaction, :operation)
    initial = Assets.caster_state(a.cid).energy_mj
    assert initial < 5_000_000_000
    assert :ok = World.mechanism_supply_link(west, a.cid, {birth, 0}, 100_000)

    for _ <- 1..20 do
      WorldClock.advance(clock, 50)
      World.mechanism_snapshot(west)
    end

    assert %{sources: %{caster_supplied_mj: paid}} = World.mechanism_accounting(west)
    assert paid > 0
    assert MagicWorld.balance(%{w: east}, a) == initial - paid
    for w <- [west, east], do: assert(:sys.get_state(w).caster_energy == %{})
  end
end
