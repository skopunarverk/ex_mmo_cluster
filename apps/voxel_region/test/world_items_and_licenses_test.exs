defmodule VoxelRegion.WorldItemsAndLicensesTest do
  @moduledoc """
  装备只引用已制作的堆叠，转空即失效。按既有 Items/Log 单事务与 Pages.globals
  约定复用文件与 PG 日志，验证切页后恢复及卸下增量重放。按 Testing.md 每次创建独立目录，
  在 WSL 的 voxel_region 执行 mix test --no-start test/world_items_and_licenses_test.exs。

  只测试（真实模块集成，真实 `VoxelRegion.World` + 文件日志 + 冷重启）：
  验证玩法闭环 P2 / P3 / P4 服务端核心契约：
  - 无站台物品制作（石镐）与材料守恒；
  - 锻台核心格冷态拒绝 `{:station_too_cold, _, _}`，真实加热达温后成功锻造铜镐/探矿锤/铜刃长剑；
  - 持探矿锤 `World.prospect/3` 扫描周边矿脉（无锤显式拒 `:prospecting_tool_required`）；
  - `World.settle_trade/4` 原子划转已制作物品 `{:item, ...}` 及幂等重放；
  - 蓝图商业授权策略（作者设价、未授权拒用、授权后放行）与冷重启完整恢复。
  """
  use ExUnit.Case, async: false

  alias VoxelRegion.{OverlayLog, TestSupport, World}

  @micro 4_096
  @capacity 512 * 4_096

  @playable_catalog Path.expand(
                      "../../../../Voxim/Content/Voxel/Properties/Playable/Published/d895178a66784aba51c15da909ad6d6c0a546d1488f5923f6fb054318ad08199.json",
                      __DIR__
                    )
  @thermal_env Path.expand("fixtures/combustion/environment-radiation.json", __DIR__)

  defmodule Source do
    @moduledoc "只测试：指定远端基底读失败，其余区域使用共用的空世界。"
    defdelegate open(opts), to: TestSupport.Source
    defdelegate content_version(state), to: TestSupport.Source
    defdelegate world_dir(state), to: TestSupport.Source
    defdelegate generated(state), to: TestSupport.Source
    defdelegate ensure(state, level, region), to: TestSupport.Source
    def read(_, 0, {4, 4, 4}), do: {:error, :source_unavailable}
    def read(state, level, region), do: TestSupport.Source.read(state, level, region)
  end

  setup do
    root =
      Path.join(
        System.tmp_dir!(),
        "world_items_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(Path.join(root, "author"))
    catalog = Path.join(root, "catalog.json")

    data =
      @playable_catalog
      |> File.read!()
      |> Jason.decode!()
      |> Map.update!("tools", fn rows ->
        Enum.map(rows, fn
          %{"action" => "ore.sort"} = row -> Map.put(row, "sluice_core_materials", [49])
          row -> row
        end)
      end)
      |> Map.put("items", MmoContracts.Items.default_raw_items())
      |> Map.put_new("liquid", %{
        "step_seconds" => 0.5,
        "gravity_units_per_step" => @capacity,
        "side_units_per_step" => div(@capacity, 16),
        "side_threshold_units" => 0
      })

    File.write!(catalog, Jason.encode!(data))
    env = Path.join(root, "environment.json")
    File.cp!(@thermal_env, env)
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root, catalog: catalog, env: env}
  end

  defp world_opts(root, catalog, env) do
    [
      source: Source,
      root: root,
      observer: self(),
      name: nil,
      log: OverlayLog.File,
      property_catalog_path: catalog,
      thermal_environment_path: env,
      prefab_catalog_path: Path.join(root, "author"),
      production_materials: [11, 12, 15, 16, 19, 21, 24, 40, 41, 49, 89],
      liquid_bounds: {{0, 0, 0}, {16, 16, 16}}
    ]
  end

  defp heat_fixture(root, cell, power_w, energy_j) do
    path = Path.join(root, "heat_#{System.unique_integer([:positive])}.json")

    File.write!(
      path,
      Jason.encode!(%{
        classification: "Test-only",
        source_macro: Tuple.to_list(cell),
        ambient_kelvin: 293.15,
        environment_w_per_m2_k: 0.01,
        tolerance_kelvin: 0.001,
        emissivity: 0.0,
        view_range_cells: 8,
        power_w: power_w,
        energy_j: energy_j
      })
    )

    path
  end

  defp actor(cid, eye \\ {2.5, 2.5, 2.5}) do
    base = %{
      cid: cid,
      player: self(),
      gate: self(),
      eye: eye,
      feet: {2.5, 1.0, 2.5},
      tick_us: 16_667
    }

    Map.merge(base, %{
      identity: {cid, 1},
      received_us: 100_000,
      clock_node: node(),
      refresh: fn _player, _id -> {:ok, base} end
    })
  end

  test "制作预检无扣料，提交重新检查库存", %{root: root, catalog: path, env: env} do
    w = start_supervised!({World, world_opts(root, path, env)})
    a = actor(1001)
    r = %{item_id: 1, slots: [{"head", 11}]}

    {:ok, %{inputs: inputs}} =
      MmoContracts.Items.craft_requirements(VoxelRegion.Damage.load(path).items, 1, r.slots)

    {:ok, _} = World.material_supply(w, 1001, "one", inputs)
    send(w, {:prepare_craft, 1, a, r})
    assert_receive {:craft_prepared, 1, {:ok, 2.0}}, 1500
    assert World.item_balances(w, 1001) == []
    send(w, {:commit_craft, 1, a, r})
    assert_receive {:craft_committed, 1, {:ok, %{count: 1}}}, 1500
    send(w, {:commit_craft, 2, a, r})
    assert_receive {:craft_committed, 2, {:error, :insufficient_material}}, 1500
  end

  test "溜槽要求近距离有效核心，邻水加速，拆除后拒绝提交", %{root: root, catalog: path, env: env} do
    w = start_supervised!({World, world_opts(root, path, env)})
    :ok = TestSupport.activate_simulation(w, {{-2, -2, -2}, {12, 12, 12}})
    a = actor(1001)
    r = %{sluice_coord: {2, 2, 2}, tool_id: 24, material: 89}
    {:ok, _} = World.material_supply(w, 1001, "ore", %{89 => @micro})
    {:ok, _} = World.apply_edit(w, :operator, r.sluice_coord, 49)
    send(w, {:prepare_sort, 1, a, r})
    assert_receive {:sort_prepared, 1, {:ok, base}}, 1500
    assert base == 3.0
    {:ok, _} = World.apply_liquid_cells(w, [{{3, 2, 2}, :fill}], 21)
    send(w, {:prepare_sort, 2, a, r})
    assert_receive {:sort_prepared, 2, {:ok, 1.5}}, 1500
    send(w, {:prepare_sort, 3, actor(1001, {10.0, 2.5, 2.5}), r})
    assert_receive {:sort_prepared, 3, {:error, :invalid_station}}, 1500
    {:ok, _} = World.apply_edit(w, :operator, r.sluice_coord, 11)
    send(w, {:commit_sort, 2, a, r})
    assert_receive {:sort_committed, 2, {:error, :invalid_station}}, 1500
  end

  test "恢复时剔除旧存档中缺库存、缺设计或不可装备的引用", %{catalog: path} do
    # 只测试旧持久化输入的纯迁移，不写入运行中的世界。
    pick = {1, [{"head", 11}]}
    hammer = {3, [{"head", 24}]}
    removed = {65535, []}

    state = %{
      properties: VoxelRegion.Damage.load(path),
      equipped_items: %{1 => pick, 2 => pick, 3 => hammer, 4 => removed},
      item_balances: %{{1, pick} => 1, {3, hammer} => 1, {4, removed} => 1}
    }

    assert World.Items.restore_equipment(state).equipped_items == %{1 => pick}
  end

  # 正式 PG 的持久化投影与文件后端不同，固定同一页切点，分别从追加日志恢复装备和卸下。
  test "PG 切点后的装备与卸下经两次冷启动恢复", %{root: root, catalog: catalog} do
    MmoTest.Database.start!()
    opts = Keyword.put(world_opts(root, catalog, nil), :log, OverlayLog.Db)
    w = start_supervised!({World, opts})
    cid = 71003
    slots = [{"head", 11}]
    assert {:ok, _} = World.material_supply(w, cid, "pg-pick", %{11 => 16 * @micro, 19 => 8 * @micro})
    assert {:ok, _} = World.craft_item(w, actor(cid), %{item_id: 1, slots: slots})
    assert :ok = World.compact(w)
    cut = World.seq(w)
    assert {:ok, pick} = World.equip_item(w, cid, 1, slots)
    assert World.stats(w).published_seq == cut
    :ok = stop_supervised!(World)

    w = start_supervised!({World, opts})
    assert World.equipped_item(w, cid) == pick
    assert {:ok, nil} = World.unequip_item(w, cid)
    assert World.stats(w).published_seq == cut
    :ok = stop_supervised!(World)

    w = start_supervised!({World, opts})
    assert World.seq(w) == cut + 2
    assert World.equipped_item(w, cid) == nil
  end

  test "同笔双向交换同堆叠按最终库存保留装备，转空后再入库不自动装备", %{root: root, catalog: catalog} do
    w = start_supervised!({World, world_opts(root, catalog, nil)})
    slots = [{"head", 11}]
    for cid <- [10, 20] do
      assert {:ok, _} = World.material_supply(w, cid, "pick-#{cid}", %{11 => 16 * @micro, 19 => 8 * @micro})
      assert {:ok, _} = World.craft_item(w, actor(cid), %{item_id: 1, slots: slots})
    end
    assert {:ok, pick} = World.equip_item(w, 10, 1, slots)
    seq = World.seq(w)
    assert {:ok, ^pick} = World.equip_item(w, 10, 1, slots)
    assert World.seq(w) == seq
    give = %{from: 10, to: 20, asset: {:item, 1, slots, 1}}
    back = %{give | from: 20, to: 10}
    assert {:ok, _} = World.settle_trade(w, "swap", [give, back], %{})
    assert World.equipped_item(w, 10) == pick
    assert {:ok, _} = World.settle_trade(w, "give", [give], %{})
    assert {:ok, _} = World.settle_trade(w, "back", [back], %{})
    assert World.equipped_item(w, 10) == nil
    :ok = stop_supervised!(World)
    w = start_supervised!({World, world_opts(root, catalog, nil)})
    assert World.equipped_item(w, 10) == nil
  end

  test "持物目录拒绝重复、空标识与字节超限", %{catalog: path} do
    data = path |> File.read!() |> Jason.decode!()
    for id <- ["sword", "", String.duplicate("铜", 22)] do
      File.write!(path, Jason.encode!(Map.update!(data, "holdables", &[%{"id" => id} | &1])))
      assert_raise ArgumentError, fn -> VoxelRegion.Damage.load(path) end
    end
  end

  test "石镐制作、冷热锻台锻造、探矿、物品原子交易与冷重启恢复", %{root: root, catalog: catalog, env: env} do
    w = start_supervised!({World, world_opts(root, catalog, env)})
    :ok = TestSupport.activate_simulation(w, {{-2, -2, -2}, {12, 12, 12}})
    a1 = actor(1001, {3.5, 2.5, 2.5})
    a2 = actor(1002, {3.5, 2.5, 2.5})

    # 供给初始原料（石头 11、原木 19、铜 24）
    assert {:ok, _} =
             World.material_supply(w, 1001, "seed-items", %{
               11 => 100 * @micro,
               19 => 100 * @micro,
               24 => 100 * @micro
             })

    # 1. 无站台随地制作石镐（item_id 1）
    assert {:ok, res} = World.craft_item(w, a1, %{item_id: 1, slots: [{"head", 11}]})
    assert res.name == "Stone镐"
    assert res.count == 1
    assert [%{item_id: 1, count: 1, name: "Stone镐"}] = World.item_balances(w, 1001)

    # 2. 在 (4, 2, 2) 放置铜块 24 作为锻台核心，冷态锻造铜刃长剑被拒
    assert {:ok, _} = World.apply_edit(w, :operator, {4, 2, 2}, 24)

    assert {:error, {:station_too_cold, temp_k, 1_000.0}} =
             World.craft_item(w, a1, %{
               item_id: 4,
               slots: [{"blade", 24}],
               station_coord: {4, 2, 2}
             })

    assert temp_k < 1_000.0

    # 3. 通过正式热实验作者入口加热铜锻台核心，推进热拍达温（> 1000 K）后成功锻造铜刃长剑与铜探矿锤
    assert :ok =
             World.thermal_experiment(
               w,
               heat_fixture(root, {4, 2, 2}, 200_000_000.0, 400_000_000.0)
             )

    send(w, :thermal_commit)
    # 等待热拍异步完成提交
    Enum.reduce_while(1..40, :wait, fn _, _ ->
      case World.craft_item(w, a1, %{
             item_id: 4,
             slots: [{"blade", 24}],
             station_coord: {4, 2, 2}
           }) do
        {:ok, sword} ->
          {:halt, {:ok, sword}}

        {:error, {:station_too_cold, _, _}} ->
          Process.sleep(50)
          send(w, :thermal_commit)
          {:cont, :wait}

        other ->
          {:halt, other}
      end
    end)
    |> then(fn res ->
      assert {:ok, sword} = res
      assert sword.name == "Copper刃长剑"
    end)

    assert {:ok, hammer} =
             World.craft_item(w, a1, %{
               item_id: 3,
               slots: [{"head", 24}],
               station_coord: {4, 2, 2}
             })

    assert hammer.name == "Copper探矿锤"

    assert {:ok, _} =
             World.craft_item(w, a1, %{
               item_id: 2,
               slots: [{"head", 24}],
               station_coord: {4, 2, 2}
             })

    # 锻台在制作期间拆除，提交必须重新裁决且不扣料。
    forge = %{item_id: 4, slots: [{"blade", 24}], station_coord: {4, 2, 2}}
    send(w, {:prepare_craft, :forge, a1, forge})
    assert_receive {:craft_prepared, :forge, {:ok, 4.5}}, 1500
    assert {:ok, _} = World.apply_edit(w, :operator, forge.station_coord, 11)
    before = World.material_balances(w, 1001)
    send(w, {:commit_craft, :forge, a1, forge})
    assert_receive {:craft_committed, :forge, {:error, :invalid_station}}, 1500
    assert World.material_balances(w, 1001) == before

    assert {:ok, _} = World.apply_edit(w, :operator, {3, 2, 4}, 11)
    assert {:ok, _} = World.equip_item(w, 1001, 1, [{"head", 11}])
    stone = pick_damage(w, a1, 1)
    assert {:ok, _} = World.equip_item(w, 1001, 2, [{"head", 24}])
    copper = pick_damage(w, a1, 2)
    # 石镐 36，铜镐 55 × (8960/2650)^0.25 × √(1800/1600) ≈ 79.11，防御均为 8。
    assert_in_delta stone, 28.0, 1.0e-6
    assert_in_delta copper, 71.11, 1.0e-6
    ice = Path.join(root, "ice.json")
    File.write!(ice, Jason.encode!(%{classification: "Test-only", deposits: [%{macro: [3, 2, 3], material: 20}]}))
    assert {:ok, _} = World.liquid_experiment(w, ice)
    assert {:ok, _} = World.equip_item(w, 1001, 1, [{"head", 11}])
    assert_in_delta pick_damage(w, a1, 3), 28.0, 0.001
    assert {:error, :item_not_equippable} = World.equip_item(w, 1001, 3, [{"head", 24}])

    # 4. 跨页放置两个矿格，验证负坐标、奇数距离和伪造远端中心。
    assert {:ok, _} = World.apply_edit(w, :operator, {8, 2, 2}, 16)
    assert {:ok, _} = World.apply_edit(w, :operator, {-1, 1, 2}, 16)
    assert {:error, :prospecting_tool_required} = World.prospect(w, a2, {2, 2, 2})

    assert {:ok, %{found: true, material: 16, coord: {-1, 1, 2}, distance_m: 3.0}} =
             World.prospect(w, %{a1 | feet: {300.0, 300.0, 300.0}}, {300, 300, 300})

    assert {[], keys, []} = World.Closure.needs(:sys.get_state(w), {:prospect, 1001, a1.feet})
    assert Enum.sort(keys) == for(x <- -1..0, y <- -1..0, z <- -1..0, do: {0, {x, y, z}})

    # 5. 物品原子划转：1001 将铜刃长剑交易给 1002，验证守恒、幂等与超卖拒绝
    assert {:ok, _} = World.craft_item(w, a1, %{item_id: 5, slots: []})
    assert {:error, :item_not_equippable} = World.equip_item(w, 1001, 5, [])
    assert {:error, :insufficient_item} = World.equip_item(w, 1002, 4, [{"blade", 24}])
    assert {:ok, %{item_id: 4}} = World.equip_item(w, 1001, 4, [{"blade", 24}])
    transfers = [%{from: 1001, to: 1002, asset: {:item, 4, [{"blade", 24}], 1}}]
    assert {:ok, seq} = World.settle_trade(w, "item-trade-1", transfers, %{kind: "p2p_item"})
    assert {:ok, ^seq} = World.settle_trade(w, "item-trade-1", transfers, %{kind: "p2p_item"})
    assert [%{item_id: 4, count: 1, name: "Copper刃长剑"}] = World.item_balances(w, 1002)
    refute Enum.any?(World.item_balances(w, 1001), &(&1.item_id == 4))
    assert World.equipped_item(w, 1001) == nil
    assert {:ok, equipped} = World.equip_item(w, 1002, 4, [{"blade", 24}])


    assert {:error, :insufficient_item} =
             World.settle_trade(w, "item-trade-over", transfers, %{kind: "p2p_item"})

    remote = %{a1 | refresh: fn _, _ -> {:ok, %{cid: 1001, feet: {280.0, 280.0, 280.0}}} end}
    assert {:error, :source_unavailable} = World.prospect(w, remote)
    # 6. 发布页切点后重启，初始冷页必须由探矿主动装入。
    assert {:ok, _} = World.apply_edit(w, :operator, {-130, 130, 130}, 16)
    assert :ok = World.compact(w)
    :ok = stop_supervised!(World)
    w2 = start_supervised!({World, world_opts(root, catalog, env)})
    assert World.equipped_item(w2, 1002) == equipped

    assert [%{item_id: 4, count: 1, name: "Copper刃长剑"}] = World.item_balances(w2, 1002)
    assert Enum.any?(World.item_balances(w2, 1001), &(&1.item_id == 3 and &1.count == 1))
    cold = %{a1 | refresh: fn _, _ -> {:ok, %{cid: 1001, feet: {-125.5, 130.5, 130.5}}} end}
    loaded = World.Pages.resident?(:sys.get_state(w2), {0, {-3, 2, 2}})
    refute loaded

    assert {:ok, %{coord: {-130, 130, 130}, distance_m: 4.0}} =
             World.prospect(w2, cold, {500, 500, 500})
    assert {:ok, nil} = World.unequip_item(w2, 1002)
    assert {:ok, nil} = World.unequip_item(w2, 1002)
    :ok = stop_supervised!(World)
    w3 = start_supervised!({World, world_opts(root, catalog, env)})
    assert World.equipped_item(w3, 1002) == nil

  end

  defp pick_damage(w, actor, seq) do
    actor = %{actor | received_us: seq * 1_000_000}

    query = %{
      request_id: seq,
      client_intent_seq: seq,
      logical_scene_id: 1,
      action: 0,
      direction: {0.0, 0.0, 1.0},
      micro: {0, 0, 0},
      incarnation: 0,
      owner: {0, 0},
      material: 0,
      tool_id: 1
    }

    assert {:ok, target} = World.tool_intent(w, actor, query)

    attack =
      Map.merge(
        %{query | action: 1},
        Map.take(target, [:micro, :incarnation, :owner, :material])
      )

    assert {:ok, _} = World.tool_intent(w, actor, attack)
    assert {:ok, remaining} = World.tool_intent(w, actor, query)
    target.hp - remaining.hp
  end

  test "未启用热域时锻台没有可用温度", %{root: root, catalog: catalog} do
    w = start_supervised!({World, world_opts(root, catalog, nil)})
    assert {:ok, _} = World.apply_edit(w, :operator, {4, 2, 2}, 24)

    assert {:error, :thermal_unavailable} =
             World.craft_item(w, actor(1001), %{
               item_id: 3,
               slots: [{"head", 24}],
               station_coord: {4, 2, 2}
             })
  end

  test "溜槽邻水判定与蓝图商业授权状态持久化", %{root: root, catalog: catalog, env: env} do
    w = start_supervised!({World, world_opts(root, catalog, env)})

    # 溜槽 (6, 2, 2) 初始无水，经权威液体入口放水 (7, 2, 2) 后识别为有水加速
    state0 = :sys.get_state(w)
    refute VoxelRegion.World.Items.sluice_has_adjacent_water?(state0, {6, 2, 2})
    assert {:ok, _} = World.apply_liquid_cells(w, [{{7, 2, 2}, :fill}], 21)
    state1 = :sys.get_state(w)
    assert VoxelRegion.World.Items.sluice_has_adjacent_water?(state1, {6, 2, 2})

    # 蓝图授权：发布一份最小合法 VXPD v1，设为收费授权，未授权拒绝、授权后通过且冷重启保留
    bytes =
      VoxelRegion.Prefab.encode(%{
        cells: [{{0, 0, 0}, 11}],
        children: []
      })

    a1 = actor(1001)
    assert {:ok, prefab_id} = World.publish_prefab(w, a1, bytes, "教学石炉")
    assert {:ok, _} = World.set_prefab_license(w, a1, prefab_id, :licensed_royalty, 500)

    # 非作者无权改价
    assert {:error, :not_prefab_owner} =
             World.set_prefab_license(w, actor(1002), prefab_id, :public_free, 0)

    status_before = World.prefab_license_status(w, prefab_id, 1002)
    assert status_before.mode == :licensed_royalty
    assert status_before.price == 500
    refute status_before.licensed

    buyer = actor(1002)

    place = %{
      definition_id: prefab_id,
      anchor: {16, 16, 16},
      orientation: 0,
      client_intent_seq: 1
    }

    replace = %{definition_id: prefab_id, instance_id: {1, 1}, client_intent_seq: 2}

    assert {:error, :prefab_license_required} =
             World.prefab_intent(w, buyer, :voxel_prefab_place_v1, place)

    assert {:error, :prefab_license_required} =
             World.prefab_intent(w, buyer, :voxel_prefab_replace_v1, replace)

    parent =
      VoxelRegion.Prefab.encode(%{
        cells: [{{0, 0, 0}, 11}],
        children: [%{slot: 1, definition_id: prefab_id, anchor: {8, 0, 0}, orientation: 0}]
      })

    assert {:ok, parent_id} = World.publish_prefab(w, a1, parent, "组合石炉")

    assert {:error, :prefab_license_required} =
             World.prefab_intent(w, buyer, :voxel_prefab_place_v1, %{
               place
               | definition_id: parent_id,
                 client_intent_seq: 3
             })

    assert {:error, :unknown_prefab} = World.prefab_license_status(w, <<0::256>>, 1002)

    assert {:error, :unknown_prefab} =
             World.prefab_intent(w, buyer, :voxel_prefab_place_v1, %{
               place
               | definition_id: <<0::256>>
             })

    purchase = %{purchase_id: "paid-1", buyer_cid: 1002, owner_cid: 1001, expected_price: 500}

    assert {:error, :price_changed} =
             World.grant_prefab_license(w, prefab_id, %{purchase | expected_price: 499})

    assert {:ok, seq} = World.grant_prefab_license(w, prefab_id, purchase)
    assert {:already_committed, ^seq} = World.cancel_trade_receipt(w, purchase.purchase_id)
    assert World.prefab_license_status(w, prefab_id, 1002).licensed

    assert {:ok, _} = World.material_supply(w, 1002, "license-material", %{11 => @micro})

    assert {:ok, _} =
             World.prefab_intent(w, buyer, :voxel_prefab_place_v1, %{place | client_intent_seq: 4})

    # 冷重启保留授权
    :ok = stop_supervised!(World)
    w2 = start_supervised!({World, world_opts(root, catalog, env)})
    assert World.prefab_license_status(w2, prefab_id, 1002).licensed
    assert {:ok, ^seq} = World.grant_prefab_license(w2, prefab_id, purchase)
  end

  test "动态设计决定已持有工具中的最大探矿半径", %{root: root, catalog: catalog} do
    data = Jason.decode!(File.read!(catalog))

    extra =
      for {id, r} <- [{101, 5}, {102, 2}],
          do: %{
            hd(data["items"])
            | "item_id" => id,
              "code" => "probe#{id}",
              "prospect_radius_m" => r
          }

    File.write!(catalog, Jason.encode!(%{data | "items" => data["items"] ++ extra}))
    w = start_supervised!({World, world_opts(root, catalog, nil)})

    assert {:ok, _} =
             World.material_supply(w, 1001, "probe", %{11 => 32 * @micro, 19 => 16 * @micro})

    for id <- [102, 101],
        do:
          assert(
            {:ok, _} = World.craft_item(w, actor(1001), %{item_id: id, slots: [{"head", 11}]})
          )

    assert [%{item_id: 101}, %{item_id: 102}] = World.item_balances(w, 1001)
    assert {:ok, %{found: false, radius_m: 5}} = World.prospect(w, actor(1001))

    File.write!(catalog, Jason.encode!(data))
    assert {:error, :property_version_in_use} = World.publish_properties(w, catalog)
    assert {:ok, %{radius_m: 5}} = World.prospect(w, actor(1001))

    assert {:error, :invalid_asset} =
             World.settle_trade(
               w,
               "unknown",
               [%{from: :system, to: 1001, asset: {:item, 999, [], 1}}],
               %{}
             )
  end

  test "无属性目录时不提供默认设计", %{root: root} do
    w = start_supervised!({World, world_opts(root, nil, nil)})
    assert {:error, :property_catalog_unavailable} = World.property_catalog_bytes(w)
    assert {:error, :property_catalog_unavailable} = World.item_balances(w, 1001)
    assert {:error, :property_catalog_unavailable} = World.craft_item(w, actor(1001), %{})
    assert {:error, :property_catalog_unavailable} = World.prospect(w, actor(1001))
  end

  test "系统根按清单公开，依赖可放置但不可认领", %{root: root, catalog: catalog} do
    dir = Path.join(root, "author")
    child = VoxelRegion.Prefab.encode(%{cells: [{{0, 0, 0}, 11}], children: []})
    cid = :crypto.hash(:sha256, child)

    parent =
      VoxelRegion.Prefab.encode(%{
        cells: [{{0, 0, 0}, 11}],
        children: [%{slot: 1, definition_id: cid, anchor: {8, 0, 0}, orientation: 0}]
      })

    id = :crypto.hash(:sha256, parent)
    File.write!(Path.join(dir, "child.vxpd"), child)
    File.write!(Path.join(dir, "parent.vxpd"), parent)

    File.write!(
      Path.join(dir, "manifest.json"),
      Jason.encode!([%{file: "parent.vxpd", name: "组合"}])
    )

    w = start_supervised!({World, world_opts(root, catalog, nil)})
    assert [{0, "组合", ^parent}] = World.published_prefabs(w)
    assert {:ok, ^child} = World.prefab_definition(w, cid)
    assert {:error, :system_prefab_immutable} = World.publish_prefab(w, actor(1001), child, "认领")

    assert {:error, :system_prefab_immutable} =
             World.set_prefab_license(w, actor(1001), id, :licensed_royalty, 10)

    assert {:ok, _} = World.material_supply(w, 1001, "system", %{11 => 2 * @micro})

    assert {:ok, _} =
             World.prefab_intent(w, actor(1001), :voxel_prefab_place_v1, %{
               definition_id: id,
               anchor: {16, 16, 16},
               orientation: 0,
               client_intent_seq: 1
             })
  end

  test "系统根在玩家发布之前，不能绕过收费玩家子件", %{root: root, catalog: catalog} do
    opts = world_opts(root, catalog, nil)
    w = start_supervised!({World, opts})
    child = VoxelRegion.Prefab.encode(%{cells: [{{0, 0, 0}, 11}], children: []})
    assert {:ok, cid} = World.publish_prefab(w, actor(1001), child, "收费件")
    assert {:ok, _} = World.set_prefab_license(w, actor(1001), cid, :licensed_royalty, 10)
    :ok = stop_supervised!(World)

    parent =
      VoxelRegion.Prefab.encode(%{
        cells: [{{0, 0, 0}, 11}],
        children: [%{slot: 1, definition_id: cid, anchor: {8, 0, 0}, orientation: 0}]
      })

    dir = opts[:prefab_catalog_path]
    File.write!(Path.join(dir, "set.vxpd"), parent)
    File.write!(Path.join(dir, "manifest.json"), Jason.encode!([%{file: "set.vxpd", name: "组合"}]))
    w = start_supervised!({World, opts})
    assert [{0, "组合", ^parent}, {1001, "收费件", ^child}] = World.published_prefabs(w)
    assert {:error, :prefab_license_required} =
             World.prefab_intent(w, actor(1002), :voxel_prefab_place_v1, %{
               definition_id: :crypto.hash(:sha256, parent),
               anchor: {16, 16, 16},
               orientation: 0,
               client_intent_seq: 1
             })
  end

  test "清单拒绝非法文件、名称、重复内容，历史玩家记录不得认领系统身份", %{root: root} do
    dir = Path.join(root, "author")
    bytes = VoxelRegion.Prefab.encode(%{cells: [{{0, 0, 0}, 11}], children: []})
    for file <- ["one.vxpd", "two.vxpd"], do: File.write!(Path.join(dir, file), bytes)
    manifest = Path.join(dir, "manifest.json")
    row = %{file: "one.vxpd", name: "甲"}

    for rows <- [
          [%{row | file: "../one.vxpd"}],
          [%{row | file: "missing.vxpd"}],
          [%{row | name: ""}],
          [row, %{row | file: "two.vxpd"}]
        ] do
      File.write!(manifest, Jason.encode!(rows))
      assert {:error, _} = VoxelRegion.Prefab.Catalog.open(dir, nil)
    end

    File.write!(manifest, Jason.encode!([row]))
    id = :crypto.hash(:sha256, bytes)
    runtime = Path.join(root, "prefabs")
    File.mkdir_p!(runtime)
    File.write!(Path.join(runtime, Base.encode16(id) <> ".pub"), <<1::32, 1001::64>>)
    assert {:ok, catalog, ids, _} = VoxelRegion.Prefab.Catalog.open_with_roots(dir, runtime)

    assert_raise ArgumentError, ~r/身份冲突/, fn ->
      VoxelRegion.Prefab.Catalog.publications(runtime, catalog, ids)
    end
  end
end
