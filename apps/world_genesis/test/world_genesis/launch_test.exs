Code.require_file("../../../voxel_region/test/support/world_fixtures.exs", __DIR__)

defmodule WorldGenesis.LaunchTest do
  @moduledoc """
  只测试（Layer 2.2 真实模块集成，全新空库公测冷启动全链路）：
  真实 PostgreSQL + 真实 `VoxelRegion.World` + 真实 `WorldServer.Sovereignty` +
  真实 `WorldServer.Party` + `WorldGenesis` + `WorldGenesis.Release` + `WorldServer.Market` + `WorldServer.Contracts`：
  1. 空库先于 `world_server` 启动顺序执行 `WorldGenesis.Release.apply!/2`（不启动 `Sovereignty`/`Party` 进程），
     验证直写 PG 后再拉起 `WorldServer.Sovereignty` 与 `WorldServer.Party` 能无损加载全部主权分区与创世队伍；
  2. 全量验证国家/公会/公共行会(`order`)、常驻居民(`npc_specs` + 创世物资/资金 + `parties` + 服务绑定)、
     双枢纽分级做市盘口、官方公开委托合约、安全区/行会飞地保护区、准入策略与零和审计一次性就绪；
  3. 新玩家（0 维尔起步）实操 Day-0 完整闭环（卖矿→买玻璃→领交付箱→接官方执事合约→涨声望→自动补挂）；
  4. 模拟服务器重启再次执行 `WorldGenesis.Release.apply!/2`，验证严格幂等与玩家历史零覆写；
  5. 专项验证真实 `.vxparcel` 地块导出→创世安装与传送信标安装及重跑幂等。
  """
  use ExUnit.Case, async: false

  alias DataService.{
    AccountStore,
    Contracts,
    Economy,
    NpcSpecs,
    Orders,
    Orgs,
    Repo,
    Reputation
  }

  alias CharacterServer.Assets
  alias CharacterServer.Contracts, as: HubContracts
  alias CharacterServer.Market, as: HubMarket
  alias DataService.Schema.Character
  alias VoxelRegion.{OverlayLog, ParcelCodec, World}
  alias WorldGenesis.Release
  alias WorldServer.{Party, ServiceDirectory, Sovereignty}

  @qinglan_genesis_path Path.expand("../../../../deploy/genesis/qinglan/genesis.json", __DIR__)
  @launch_production_materials [
    5,
    6,
    7,
    8,
    9,
    10,
    11,
    12,
    15,
    16,
    17,
    18,
    19,
    23,
    24,
    25,
    40,
    41,
    44,
    46,
    47,
    48,
    49,
    55,
    59,
    61,
    78,
    89,
    90,
    91
  ]

  setup_all do
    MmoTest.Database.start!()
    :ok
  end

  setup do
    previous = WorldServer.ServiceDirectory.npc_bindings()
    on_exit(fn -> WorldServer.ServiceDirectory.put_npc_bindings(previous) end)
    prev_hubs = Application.get_env(:character_server, :market_hubs)
    prev_contracts = Application.get_env(:character_server, :market_seed_contracts)

    on_exit(fn ->
      if prev_hubs == nil,
        do: Application.delete_env(:character_server, :market_hubs),
        else: Application.put_env(:character_server, :market_hubs, prev_hubs)

      if prev_contracts == nil,
        do: Application.delete_env(:character_server, :market_seed_contracts),
        else: Application.put_env(:character_server, :market_seed_contracts, prev_contracts)
    end)

    Ecto.Adapters.SQL.query!(
      Repo,
      """
      TRUNCATE TABLE character_asset_receipts, character_materials,
                     party_members, parties, npc_specs,
                     sovereignty_zone_cells, sovereignty_zones,
                     order_memberships,
                     auth_invite_uses, auth_invites, auth_audit,
                     reputation_entries, character_reputations, economy_contracts,
                     market_deliveries, market_orders, economy_entries,
                     economy_transactions, economy_settlements, economy_accounts,
                     org_standings, orgs, characters
      RESTART IDENTITY CASCADE
      """,
      []
    )

    # 恢复迁移初始策略（默认 invite_required = true），真实模拟全新空库刚跑完 migrate() 的状态。
    Ecto.Adapters.SQL.query!(
      Repo,
      "UPDATE auth_registration_policy SET invite_required = true WHERE id = 1",
      []
    )

    Ecto.Adapters.SQL.query!(
      Repo,
      """
      INSERT INTO economy_accounts (kind, owner_id, balance, revision, inserted_at, updated_at)
      VALUES ('system', 'faucet', 0, 0, NOW(), NOW()),
             ('system', 'sink', 0, 0, NOW(), NOW())
      ON CONFLICT (kind, owner_id) DO NOTHING
      """,
      []
    )

    root =
      Path.join(
        System.tmp_dir!(),
        "world_genesis_launch_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(Path.join(root, "prefabs"))
    on_exit(fn -> File.rm_rf!(root) end)

    published_catalog =
      Path.expand(
        "../Playable/Published/7175e287796154282593c925ee8b787c5d0ddce50ceba41925973d3612543d20.json",
        Path.dirname(VoxelRegion.TestSupport.catalog())
      )

    # 补充锚心石(88)属性行，供地块+传送信标端到端验证使用
    catalog_data = Jason.decode!(File.read!(published_catalog))

    anchor_entry = %{
      "material_id" => 88,
      "display_name" => "Anchor",
      "tags" => ["material.rock"],
      "max_hp_per_macro" => 100,
      "defense" => 8,
      "density_kg_m3" => 2700,
      "beacon_anchor" => true,
      "responses" =>
        for(
          a <- ~w(damage damage.impact damage.impact.pick),
          do: %{"action" => a, "multiplier" => 0}
        )
    }

    enriched_materials =
      if Enum.any?(catalog_data["materials"], &(&1["material_id"] == 88)),
        do: catalog_data["materials"],
        else: catalog_data["materials"] ++ [anchor_entry]

    catalog_path = Path.join(root, "properties.json")
    File.write!(catalog_path, Jason.encode!(%{catalog_data | "materials" => enriched_materials}))

    {:ok, world} =
      World.start_link(
        source: VoxelRegion.TestSupport.Source,
        root: root,
        observer: self(),
        name: nil,
        log: OverlayLog.File,
        property_catalog_path: catalog_path,
        production_materials: @launch_production_materials
      )

    on_exit(fn ->
      if Process.alive?(world), do: GenServer.stop(world)
    end)

    %{world: world, root: root, catalog: catalog_path}
  end

  defp insert_player!(id, name) do
    %Character{}
    |> Character.changeset(%{
      id: id,
      account: id,
      kind: "player",
      name: name,
      base_attrs: %{},
      battle_attrs: %{}
    })
    |> Repo.insert!()
  end

  test "全新空库先创世后拉起 WorldServer 服务 → 闭环交易/合约/声望 → 模拟重启热补跑严格幂等", %{
    world: world
  } do
    # 1. 模拟真实 Release 启动序：`world_genesis` 先于 `world_server` 执行（此时 Sovereignty / Party 尚未启动）
    report =
      Release.apply!(@qinglan_genesis_path,
        production_materials: @launch_production_materials,
        world: world,
        sovereignty_server: :unstarted_sov,
        party_server: :unstarted_party
      )

    assert report.world_pack == "qinglan_launch_v1"
    assert report.auth.invite_required == false
    assert AccountStore.policy() == false
    assert report.auth.invites_created == 20
    assert report.orgs.total == 5
    assert report.orgs.orders == 1
    assert report.orgs.standings == 3
    assert report.sovereignty.zones == 4
    assert report.sovereignty.cells == 448
    assert report.stewards.total == 3
    assert report.residents.total == 5
    assert report.residents.funded == 2
    assert report.residents.supplied == 2
    assert report.parties.ensured == 1
    assert report.parties.persisted_direct == true
    assert report.hubs_configured == 2
    assert report.market_seed.orders == 76
    assert report.market_seed.contracts.created == 5
    assert report.world_features.applied == true
    assert report.world_features.parcels == 1
    assert report.world_features.protection_regions == 2
    assert report.world_features.service_anchors == 2

    assert %{ok: true, total_balance: 0, tx_imbalanced_count: 0, orphan_escrows: 0} =
             report.economy_audit

    # 1b. 随后拉起 WorldServer.Sovereignty 与 WorldServer.Party，验证它们启动即见完备世界
    {:ok, sov} = Sovereignty.start_link(name: nil)
    {:ok, party} = Party.start_link(name: nil, persist: true)

    on_exit(fn ->
      for pid <- [party, sov], Process.alive?(pid), do: GenServer.stop(pid)
    end)

    # 验证公共行会（order）与执事/居民注册正交
    adv_org = Orgs.get_by_name("冒险者公会")
    assert adv_org.kind == "order"
    assert Economy.balance({:org, adv_org.id}) == 30_000
    clerk_cid = report.stewards.cids["adventurer_clerk"]
    assert %{status: "active", rank: 1} = Orders.membership(clerk_cid, adv_org.id)

    # 验证常驻居民（npc_specs + 钱包 + 创世物资 + 创世队伍 + 服务绑定）
    specs = NpcSpecs.list()
    assert length(specs) == 5
    bindings = WorldServer.ServiceDirectory.npc_bindings()

    assert Enum.map(bindings, &{&1.scene_id, &1.service_kind, &1.target_id, &1.npc_cid}) == [
             {1, :market, "qinglan_market", report.stewards.cids["qinglan_quartermaster"]},
             {1, :adventurer_guild, "冒险者公会", clerk_cid},
             {2, :market, "galaxia_exchange", report.stewards.cids["galaxia_steward"]}
           ]

    clerk_position = {-16.0, 518.0, 24.0}

    assert {:ok, %{in_enclave: true}} =
             WorldServer.Orders.query_board(clerk_cid, adv_org.name,
               scene_id: 1,
               world_ref: world,
               position: clerk_position,
               npc_positions: [%{entity_id: clerk_cid, position: clerk_position}]
             )

    # 创世包已在青岚广场安装物理委托公告亭（20.5, 514.5, 36.0）：执事离线时远端位置返回超距，广场物理板前直接放行
    assert {:error, :service_out_of_range} =
             WorldServer.Orders.query_board(clerk_cid, adv_org.name,
               scene_id: 1,
               world_ref: world,
               position: clerk_position,
               npc_positions: []
             )

    assert {:ok, %{order_name: "冒险者公会"}} =
             WorldServer.Orders.query_board(clerk_cid, adv_org.name,
               scene_id: 1,
               world_ref: world,
               position: {20.5, 513.0, 32.0},
               npc_positions: []
             )

    artisan_cid = report.residents.cids["青岚锻冶匠·陈石"]
    assert Economy.balance({:character, artisan_cid}) == 1500

    assert Assets.material_balance(artisan_cid, 24) == 65_536

    assert {:ok, team} = Party.party_by_slug(party, "qinglan_market_artisans")
    assert team.leader_cid == artisan_cid
    assert length(team.members) == 2

    # 验证 32m 国家主权分区已从 PG 完整加载进 ETS
    assert %{zone_id: 1, security_tier: :city, name: "青岚主城区"} =
             Sovereignty.inspect_zone(sov, "qinglan", {16, 32})

    assert %{zone_id: 2, security_tier: :high_sec, name: "青岚近郊高安区"} =
             Sovereignty.inspect_zone(sov, "qinglan", {160, 0})

    assert %{zone_id: 3, security_tier: :warzone, name: "北原边境战区"} =
             Sovereignty.inspect_zone(sov, "qinglan", {400, 0})

    assert %{zone_id: 1, security_tier: :city, name: "云海浮空主城"} =
             Sovereignty.inspect_zone(sov, "galaxia", {0, 0})

    # 验证枢纽 org_id 已按自然名绑定真实组织（不再悬空）
    {:ok, qinglan_hub} = HubMarket.fetch_hub("qinglan_market")
    {:ok, chamber_id} = Orgs.find_id_by_name("青岚商会")
    assert qinglan_hub.org_id == chamber_id
    assert Economy.balance({:org, chamber_id}) == 20_000

    # Release CLI 只读诊断面全面就绪
    audit = Release.audit(production_materials: @launch_production_materials)
    assert audit.ok == true
    assert audit.orgs_count == 5
    assert audit.orders_count == 1
    assert audit.sovereignty_zones_count == 4
    assert audit.npc_specs_count == 5
    assert audit.auth_invite_required == false
    assert Enum.all?(audit.hubs, &(&1.org_exists and &1.open_seed_orders > 0))

    # 2. 新玩家（0 维尔起步）实操 Day-0 完整闭环
    player_cid = 700_001
    insert_player!(player_cid, "首日冒险者")
    assert Economy.balance({:character, player_cid}) == 0

    {:ok, _} =
      Assets.supply_materials(player_cid, "day0_mining_harvest", %{
        15 => 40_960,
        16 => 40_960
      })

    near_qinglan =
      ServiceDirectory.proximity_opts(
        world_ref: world,
        scene_id: 1,
        # 本测试不启动 Scene，位置替身只提供已登记的执事身份与出生点。
        npc_positions: [
          %{entity_id: report.stewards.cids["qinglan_quartermaster"], position: {16.0, 518.0, 32.0}}
        ],
        position: {16.0, 517.0, 32.0}
      )

    # 2a. 在青岚市集即时卖出 5 组铜矿（25 维尔/组 = 125 维尔毛额）
    assert {:ok, sell_res} =
             HubMarket.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: player_cid,
                 action: :instant_sell,
                 asset_kind: 1,
                 asset_id: 16,
                 quantity: 5,
                 request_id: 1
               },
               near_qinglan
             )

    assert sell_res.balance > 0
    assert Reputation.score(player_cid, chamber_id) > 0
    assert Economy.balance({:org, chamber_id}) >= 20_000

    # 2b. 用赚到的维尔从青岚市集购买 2 组玻璃(44)，并领取交付箱入世界库存
    assert {:ok, _buy_res} =
             HubMarket.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: player_cid,
                 action: :instant_buy,
                 asset_kind: 1,
                 asset_id: 44,
                 quantity: 2,
                 request_id: 2
               },
               near_qinglan
             )

    assert {:ok, view} = HubMarket.query("qinglan_market", player_cid, near_qinglan)
    assert [%{delivery_id: delivery_id, asset_id: 44, amount: 8192}] = view.deliveries

    assert {:ok, _claim_res} =
             HubMarket.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: player_cid,
                 action: :claim_delivery,
                 order_id: delivery_id,
                 request_id: 3
               },
               near_qinglan
             )

    assert Assets.material_balance(player_cid, 44) == 8192

    # 2c. 承接青岚执事发布的「青岚开荒采矿补给包」公开合约（交 5 组煤 + 5 组铜矿换 380 维尔）
    assert {:ok, contract_view} = HubContracts.query("qinglan_market", player_cid, near_qinglan)
    assert length(contract_view.contracts) == 4

    starter_contract =
      Enum.find(contract_view.contracts, fn c -> c.offer_currency == 380 end)

    assert starter_contract != nil
    bal_before_contract = Economy.balance({:character, player_cid})
    rep_before_contract = Reputation.score(player_cid, chamber_id)

    assert {:ok, accept_res} =
             HubContracts.execute(
               %{
                 hub_id: "qinglan_market",
                 cid: player_cid,
                 action: :accept,
                 contract_id: starter_contract.contract_id,
                 request_id: 4
               },
               near_qinglan
             )

    assert accept_res.balance > bal_before_contract
    assert Reputation.score(player_cid, chamber_id) > rep_before_contract
    assert Contracts.get_contract(starter_contract.contract_id).status == "completed"

    # 2d. Maintainer 自动补挂已完成的官方委托合约
    replenish = HubMarket.seed_all_hubs_with_report()
    assert replenish.contracts.created == 1
    assert replenish.contracts.refreshed == 4

    assert %{ok: true, total_balance: 0, tx_imbalanced_count: 0, orphan_escrows: 0} =
             Economy.audit_zero_sum()

    # 3. 模拟线上热补跑（此时 Sovereignty / Party 均在运行）：再次执行 Release.apply!，验证严格幂等与零覆写
    player_bal_before_restart = Economy.balance({:character, player_cid})
    player_rep_before_restart = Reputation.score(player_cid, chamber_id)
    chamber_bal_before_restart = Economy.balance({:org, chamber_id})
    artisan_bal_before_restart = Economy.balance({:character, artisan_cid})

    report2 =
      Release.apply!(@qinglan_genesis_path,
        production_materials: @launch_production_materials,
        world: world,
        sovereignty_server: sov,
        party_server: party
      )

    assert report2.auth.invites_created == 0
    assert report2.orgs.total == 5
    assert report2.market_seed.contracts.created == 0
    assert report2.market_seed.contracts.refreshed == 5
    # 保护区已存在时幂等跳过，不报错也不覆盖
    assert report2.world_features.protection_regions == 0

    assert Economy.balance({:character, player_cid}) == player_bal_before_restart
    assert Reputation.score(player_cid, chamber_id) == player_rep_before_restart
    assert Economy.balance({:org, chamber_id}) == chamber_bal_before_restart
    assert Economy.balance({:character, artisan_cid}) == artisan_bal_before_restart

    assert %{ok: true, total_balance: 0, tx_imbalanced_count: 0, orphan_escrows: 0} =
             Economy.audit_zero_sum()
  end

  test "物理世界地标创世：真实 .vxparcel 地块导出→创世安装 + 传送信标 + 重跑幂等", %{
    world: target_world,
    root: root,
    catalog: published_catalog
  } do
    # 在临时源世界放置一块锚心石(88)作为信标核心并导出真实 .vxparcel 文件
    src_root = Path.join(root, "parcel_src")
    File.mkdir_p!(Path.join(src_root, "prefabs"))

    {:ok, src_world} =
      World.start_link(
        source: VoxelRegion.TestSupport.Source,
        root: src_root,
        observer: self(),
        name: nil,
        log: OverlayLog.File,
        property_catalog_path: published_catalog,
        production_materials: [11, 88]
      )

    on_exit(fn -> if Process.alive?(src_world), do: GenServer.stop(src_world) end)

    {:ok, _} = World.apply_edits(src_world, [{{2, 1, 2}, 88}, {{2, 0, 2}, 11}])
    {:ok, parcel} = World.parcel_export(src_world, {{0, 0, 0}, {4, 4, 4}})
    parcel_path = Path.join(root, "qinglan_square.vxparcel")
    {:ok, _bytes} = ParcelCodec.write_file(parcel_path, parcel)

    manifest_map = %{
      "schema_version" => 1,
      "world_pack" => "parcel_beacon_pack_v1",
      "orgs" => [%{"kind" => "nation", "name" => "青岚国"}],
      "hubs" => [],
      "world_features" => %{
        "parcels" => [
          %{
            "key" => "qinglan_square_v1",
            "path" => "qinglan_square.vxparcel",
            "delta_m" => [0, 0, 0]
          }
        ],
        "beacons" => [
          %{
            "key" => "qinglan_square_beacon_v1",
            "id" => "qinglan_square",
            "name" => "青岚广场信标",
            "core" => [16, 8, 16],
            "landing" => [2.5, 2.0, 2.5]
          }
        ]
      }
    }

    WorldServer.ServiceDirectory.put_npc_bindings([%{scene_id: 1, npc_cid: 99}])
    report1 = WorldGenesis.apply!(manifest_map, base_dir: root, world: target_world)

    assert WorldServer.ServiceDirectory.npc_bindings() == []

    assert report1.world_features == %{
             applied: true,
             parcels: 1,
             protection_regions: 0,
             beacons: 1,
             service_anchors: 0
           }

    # 验证目标世界已真实落成信标（核心锚心石来自创世地块安装）
    player_cid = 700_002
    insert_player!(player_cid, "信标旅人")
    dir = World.beacon_directory(target_world, player_cid)
    assert Enum.any?(dir, &(&1.id == "qinglan_square" and &1.name == "青岚广场信标"))

    # 重跑创世：地块与信标按 key 幂等返回原回执，零重复写入
    report2 = WorldGenesis.apply!(manifest_map, base_dir: root, world: target_world)

    assert report2.world_features == %{
             applied: true,
             parcels: 1,
             protection_regions: 0,
             beacons: 1,
             service_anchors: 0
           }

    dir2 = World.beacon_directory(target_world, player_cid)
    assert Enum.count(dir2, &(&1.id == "qinglan_square")) == 1
  end
end
