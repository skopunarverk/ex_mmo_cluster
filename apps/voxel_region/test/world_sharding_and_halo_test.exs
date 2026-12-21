defmodule VoxelRegion.WorldShardingAndHaloTest do
  @moduledoc """
  权威层单测（水平扩展 D3 / Slice 3）：
  1. 数据库 `shard_id` 分区：两片 `512 m`（`L3 = 8×8 L0`）对齐 `WorldShard` 共享同一 `content_version`
     与同一 PG 库，各自独立 `shard_seq` 写入、切点 `compact` 与冷重启恢复零冲突、零串脏；
     未按 8 对齐的分片边界显式拒绝 `:unaligned_shard_bounds`；
  2. 1-region（64 m）Halo 与跨缝物理边界裁决：
     - 邻片边界格变化异步推送至本片 Halo，本片边界 `66³` VXR4 载荷邻环精确反映邻片新材质；
     - 跨缝热通量幂等注入（重复 `flux_id` 零双算）；
     - 跨缝液体质量与相态焓守恒转移（空目标成功转移、实心堵死目标显式拒收并全额退回）；
     - 跨缝投射物移交（源片摘除、邻片幂等接管）；
     - 跨分片接缝预制件放置显式返回 `{:error, :cross_shard_placement_unsupported}`；
  3. 异步 `VoxelRegion.CoarseAggregator`（`L4–L5`）规约收敛 + `VoxelRegion.ShardRouter`
     单次混批二进制 `VXRQ` 并发跨片路由与原序拼接。
  """
  use ExUnit.Case, async: false

  alias DataService.Voxel.OverlayLogStore
  alias MmoContracts.Voxel.{Codec, Payload}
  alias VoxelRegion.{CoarseAggregator, OverlayLog, ShardBounds, ShardRouter, TestSupport, World}

  @cv 123

  setup_all do
    MmoTest.Database.start!()
    :ok
  end

  setup do
    :ok = OverlayLogStore.reset_world(@cv)

    root =
      Path.join(
        System.tmp_dir!(),
        "world_sharding_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(Path.join(root, "shard1"))
    File.mkdir_p!(Path.join(root, "shard2"))
    File.mkdir_p!(Path.join(root, "agg"))

    on_exit(fn ->
      OverlayLogStore.reset_world(@cv)
      File.rm_rf!(root)
    end)

    b1 = ShardBounds.new!(shard_id: "shard_west", shard_code: 1, rx_max: 8)
    b2 = ShardBounds.new!(shard_id: "shard_east", shard_code: 2, rx_min: 8)
    %{root: root, b1: b1, b2: b2}
  end

  test "L3 未对齐分片拒绝启动；双 WorldShard 同 content_version 独立 shard_seq 写库与冷恢复无冲突", %{
    root: root,
    b1: b1,
    b2: b2
  } do
    # 1. 未按 L3（8 L0 = 512 m）对齐的边界必须在构造/启动边界显式拒绝。
    assert {:error, :unaligned_shard_bounds} = ShardBounds.new(shard_id: "bad", rx_max: 7)
    assert {:error, :unaligned_shard_bounds} = ShardBounds.new(shard_id: "bad", rx_min: 3, rx_max: 8)

    opts1 = [
      source: TestSupport.Source,
      root: Path.join(root, "shard1"),
      observer: self(),
      name: nil,
      log: OverlayLog.Db,
      shard_id: "shard_west",
      shard_bounds: b1
    ]

    opts2 = [
      source: TestSupport.Source,
      root: Path.join(root, "shard2"),
      observer: self(),
      name: nil,
      log: OverlayLog.Db,
      shard_id: "shard_east",
      shard_bounds: b2
    ]

    w1 = start_supervised!(Supervisor.child_spec({World, opts1}, id: :shard_west_1))
    w2 = start_supervised!(Supervisor.child_spec({World, opts2}, id: :shard_east_1))

    assert World.shard_info(w1).max_sync_level == 3
    assert World.shard_info(w2).max_sync_level == 3

    # 两片各自推进不同的独立 shard_seq（西片 2 笔、东片 1 笔），共用同一 content_version = 123。
    assert {:ok, 1} = World.apply_edit(w1, :operator, {511, 2, 2}, 11)
    assert {:ok, 2} = World.apply_edit(w1, :operator, {510, 2, 2}, 19)
    assert {:ok, 1} = World.apply_edit(w2, :operator, {512, 2, 2}, 24)

    assert :ok = World.compact(w1)
    assert :ok = World.compact(w2)

    # 切点后再各写一笔日志后缀，验证前缀 + 后缀双片冷重启完全隔离恢复。
    assert {:ok, 3} = World.apply_edit(w1, :operator, {509, 2, 2}, 16)
    assert {:ok, 2} = World.apply_edit(w2, :operator, {513, 2, 2}, 11)

    :ok = stop_supervised!(:shard_west_1)
    :ok = stop_supervised!(:shard_east_1)

    w1_re = start_supervised!(Supervisor.child_spec({World, opts1}, id: :shard_west_2))
    w2_re = start_supervised!(Supervisor.child_spec({World, opts2}, id: :shard_east_2))

    assert World.seq(w1_re) == 3
    assert World.seq(w2_re) == 2

    # 校验西片与东片恢复后各自精确持有自己的体素，且不越界污染。
    assert decode_region_cell(w1_re, 0, {7, 0, 0}, {511, 2, 2}) == 11
    assert decode_region_cell(w1_re, 0, {7, 0, 0}, {510, 2, 2}) == 19
    assert decode_region_cell(w1_re, 0, {7, 0, 0}, {509, 2, 2}) == 16
    assert decode_region_cell(w2_re, 0, {8, 0, 0}, {512, 2, 2}) == 24
    assert decode_region_cell(w2_re, 0, {8, 0, 0}, {513, 2, 2}) == 11
  end

  test "1-region Halo 66³ 邻环、跨缝热通量幂等、液体质量/焓守恒与拒收退回、投射物移交与跨缝预制件拒单", %{
    root: root,
    b1: b1,
    b2: b2
  } do
    w1 =
      start_supervised!(
        Supervisor.child_spec(
          {World,
           source: TestSupport.Source,
           root: Path.join(root, "shard1"),
           observer: self(),
           name: nil,
           log: OverlayLog.File,
           shard_id: "shard_west",
           shard_bounds: b1},
          id: :halo_w1
        )
      )

    w2 =
      start_supervised!(
        Supervisor.child_spec(
          {World,
           source: TestSupport.Source,
           root: Path.join(root, "shard2"),
           observer: self(),
           name: nil,
           log: OverlayLog.File,
           shard_id: "shard_east",
           shard_bounds: b2},
          id: :halo_w2
        )
      )

    assert :ok = World.register_halo_peer(w1, "shard_east", %{pid: w2, bounds: b2})
    assert :ok = World.register_halo_peer(w2, "shard_west", %{pid: w1, bounds: b1})

    # 1. Halo 66³ 邻环：东片改接缝处 {512, 2, 2} = 24 → 西片边界区 {0, {7, 0, 0}} 的右邻环 (65, 3, 3) 即刻反映 24！
    assert {:ok, _} = World.apply_edit(w2, :operator, {512, 2, 2}, 24)
    # 通过一次同步查询作消息屏障，确保异步 :halo_region_update 已被 w1 处理完毕。
    _ = World.shard_info(w1)
    assert decode_region_local(w1, 0, {7, 0, 0}, {65, 3, 3}) == 24

    # 2. 跨缝热通量幂等：重复投递同一 flux_id 只计一次能量，越界目标格显式拒绝。
    assert {:ok, :applied} = World.deliver_halo_heat_flux(w2, "hf-1", {512, 2, 2}, 15_000.0, 900.0)
    assert {:ok, :replayed} = World.deliver_halo_heat_flux(w2, "hf-1", {512, 2, 2}, 15_000.0, 900.0)
    assert {:error, :outside_shard} = World.deliver_halo_heat_flux(w2, "hf-bad", {511, 2, 2}, 5_000.0, 900.0)
    assert_in_delta World.shard_info(w2).halo_heat_ledger[{512, 2, 2}], 15_000.0, 1.0e-6

    # 3. 跨缝液体质量与相态焓守恒：先在西片边界格 {511, 4, 4} 注入有限水量与相态焓。
    :sys.replace_state(w1, fn st ->
      st
      |> Map.put(:liquid_units, Map.put(st.liquid_units, {511, 4, 4}, 2_000))
      |> Map.put(
        :damage,
        Map.put(st.damage, {0, {511, 4, 4}}, %{
          granularity: 0,
          cell: {511, 4, 4},
          material: 21,
          hp: 100.0,
          max_hp: 100.0,
          phase_energy_j: 40_000.0,
          digest: <<0::256>>,
          seq: st.seq,
          request_id: 0
        })
      )
    end)

    # 3a. 空目标格 {512, 4, 4}：转移 500 单位与 1/4 相态焓（10,000 J），严格质量与焓守恒。
    assert {:ok, %{units: 500, enthalpy_j: moved_e}} =
             World.transfer_halo_liquid(w1, w2, "liq-1", {511, 4, 4}, {512, 4, 4}, 21, 500)

    assert_in_delta moved_e, 10_000.0, 1.0e-6
    _ = World.shard_info(w2)
    _ = World.shard_info(w1)

    {u1, e1} = World.halo_liquid_state(w1, {511, 4, 4})
    {u2, e2} = World.halo_liquid_state(w2, {512, 4, 4})
    assert u1 == 1_500 and u2 == 500 and u1 + u2 == 2_000
    assert_in_delta e1, 30_000.0, 1.0e-6
    assert_in_delta e2, 10_000.0, 1.0e-6
    assert_in_delta e1 + e2, 40_000.0, 1.0e-6
    assert World.shard_info(w1).halo_pending_liquid == %{}

    # 3b. 实心堵死目标格 {512, 2, 2}（材料 24）：东片显式拒收，西片自动全额退回，零质量/能量损耗。
    assert {:ok, _} =
             World.transfer_halo_liquid(w1, w2, "liq-blocked", {511, 4, 4}, {512, 2, 2}, 21, 600)

    _ = World.shard_info(w2)
    _ = World.shard_info(w1)
    {u1_after, e1_after} = World.halo_liquid_state(w1, {511, 4, 4})
    assert u1_after == 1_500
    assert_in_delta e1_after, 30_000.0, 1.0e-6
    assert World.shard_info(w1).halo_pending_liquid == %{}

    # 4. 跨缝投射物移交：源片摘除飞行结构，邻片按 handoff_id 幂等接管。
    proj_id = {99, 1}
    fake_proj = %{
      id: proj_id,
      kind: :flight,
      body: %{
        flight: %{source: nil, age_s: 0.1},
        origin: {511.5, 5.0, 5.0},
        velocity: {20.0, 0.0, 0.0},
        t0_us: 1000,
        massless: true,
        half: {0.2, 0.2, 0.2}
      }
    }

    :sys.replace_state(w1, &Map.put(&1, :thermal, %{structures: %{proj_id => fake_proj}}))
    :sys.replace_state(w2, &Map.put(&1, :thermal, %{structures: %{}}))
    assert World.shard_info(w1).structures_count == 1
    assert World.shard_info(w2).structures_count == 0

    assert {:ok, :handed_off} = World.handoff_halo_projectile(w1, "proj-1", proj_id, w2)
    _ = World.shard_info(w2)
    assert World.shard_info(w1).structures_count == 0
    assert World.shard_info(w2).structures_count == 1

    # 5. 跨分片接缝放置预制件（跨越 x=511 与 x=512）必须显式拒绝 :cross_shard_placement_unsupported。
    prefab_dir = Path.join(root, "prefabs")
    File.mkdir_p!(prefab_dir)

    bytes =
      <<"VXPD", 1::32-little, 2::32-little, 0::signed-little-32, 0::signed-little-32,
        0::signed-little-32, 11::16-little, 8::signed-little-32, 0::signed-little-32,
        0::signed-little-32, 11::16-little, 0::32-little>>

    File.write!(Path.join(prefab_dir, "cross_seam.vxpd"), bytes)
    def_id = :crypto.hash(:sha256, bytes)
    assert :ok = World.publish_prefabs(w1, prefab_dir)

    assert {:error, :cross_shard_placement_unsupported} =
             World.place_prefab(w1, def_id, {511 * 8, 2 * 8, 2 * 8}, 0)
  end

  test "异步 CoarseAggregator（L4–L5）收敛 + ShardRouter 单次混批二进制跨片路由", %{
    root: root,
    b1: b1,
    b2: b2
  } do
    agg =
      start_supervised!(
        {CoarseAggregator,
         source: TestSupport.Source, root: Path.join(root, "agg"), observer: self()}
      )

    w1 =
      start_supervised!(
        Supervisor.child_spec(
          {World,
           source: TestSupport.Source,
           root: Path.join(root, "shard1"),
           observer: self(),
           name: nil,
           log: OverlayLog.File,
           shard_id: "shard_west",
           shard_bounds: b1,
           coarse_aggregator: agg},
          id: :agg_w1
        )
      )

    w2 =
      start_supervised!(
        Supervisor.child_spec(
          {World,
           source: TestSupport.Source,
           root: Path.join(root, "shard2"),
           observer: self(),
           name: nil,
           log: OverlayLog.File,
           shard_id: "shard_east",
           shard_bounds: b2,
           coarse_aggregator: agg},
          id: :agg_w2
        )
      )

    # 在西片填满一个完整 L3 格对应的底层（x=0..7, y=0..7, z=0..7）促使 L3 变动并异步上报 L4/L5；
    # 同时在东片写入一格验证混批跨片路由。
    edits_w1 = for x <- 0..7, y <- 0..7, z <- 0..7, do: {{x, y, z}, 11}
    assert {:ok, _} = World.apply_edits(w1, :operator, edits_w1)
    assert {:ok, _} = World.apply_edit(w2, :operator, {512, 3, 3}, 24)

    # 等待异步 L4–L5 聚合器处理完毕并验证 L4(0,0,0) 与 L5(0,0,0) 已收敛（1/8 占空按 Reducer 规则呈表皮 11）。
    assert {:ok, agg_seq} = CoarseAggregator.flush(agg)
    assert agg_seq >= 1
    assert {:ok, {11, _}} = CoarseAggregator.cell(agg, 3, {0, 0, 0})
    assert {:ok, {0, {1, {{11, nil}, {11, nil}, {11, nil}, {11, nil}, {11, nil}, {11, nil}}}} = l4_val} =
             CoarseAggregator.cell(agg, 4, {0, 0, 0})
    assert {:ok, {0, {1, {{11, nil}, {11, nil}, {11, nil}, {11, nil}, {11, nil}, {11, nil}}}}} =
             CoarseAggregator.cell(agg, 5, {0, 0, 0})

    # 单次混批二进制 VXRQ 同时请求：西片 L0 {0,0,0}、东片 L0 {8,0,0}、聚合器 L4 {0,0,0}、西片 L3 {0,0,0}。
    items = [
      %{level: 0, region: {0, 0, 0}, have_seq: 0, have_hash: 0},
      %{level: 0, region: {8, 0, 0}, have_seq: 0, have_hash: 0},
      %{level: 4, region: {0, 0, 0}, have_seq: 0, have_hash: 0},
      %{level: 3, region: {0, 0, 0}, have_seq: 0, have_hash: 0}
    ]

    req = IO.iodata_to_binary(Codec.encode_request(0, items))
    routes = %{shards: [%{bounds: b1, server: w1}, %{bounds: b2, server: w2}], coarse: agg}

    assert {:ok, reply_iodata} = ShardRouter.serve(routes, req)
    assert {:ok, @cv, replies} = Codec.decode_reply(IO.iodata_to_binary(reply_iodata))
    assert length(replies) == 4

    [
      {:payload, 0, {0, 0, 0}, p_west_l0},
      {:payload, 0, {8, 0, 0}, p_east_l0},
      {:payload, 4, {0, 0, 0}, p_l4},
      {:payload, 3, {0, 0, 0}, p_west_l3}
    ] = replies

    {:ok, dec_w0} = Payload.decode(p_west_l0)
    {:ok, dec_e0} = Payload.decode(p_east_l0)
    {:ok, dec_l4} = Payload.decode(p_l4)
    {:ok, dec_w3} = Payload.decode(p_west_l3)

    assert Payload.material(dec_w0, {1, 1, 1}) == 11
    assert Payload.material(dec_e0, {1, 4, 4}) == 24
    assert Payload.value(dec_l4, {1, 1, 1}) == l4_val
    assert Payload.material(dec_w3, {1, 1, 1}) == 11
  end

  test "SSOT 分片写边界守门：越界单格/批量/玩家落体统一在提交入口拒单且不递增 seq，热域不越缝扩张", %{
    root: root,
    b2: b2
  } do
    # 东片边界为 rx_min = 8（即 x >= 512）；x = 511 属于西片。
    w2 =
      start_supervised!(
        Supervisor.child_spec(
          {World,
           source: TestSupport.Source,
           root: Path.join(root, "shard2"),
           observer: self(),
           name: nil,
           log: OverlayLog.File,
           shard_id: "shard_east",
           shard_bounds: b2},
          id: :ssot_guard_w2
        )
      )

    assert World.seq(w2) == 0

    # 1. 越界单格写显式拒绝 :outside_shard，seq 不变。
    assert {:error, :outside_shard} = World.apply_edit(w2, :operator, {511, 2, 2}, 11)
    assert World.seq(w2) == 0

    # 2. 跨缝批量写（含片内格 + 片外格）原子拒单，片内格 {512, 3, 3} 也不得部分提交。
    assert {:error, :outside_shard} =
             World.apply_edits(w2, :operator, [{{512, 3, 3}, 11}, {{511, 3, 3}, 11}])

    assert World.seq(w2) == 0
    assert decode_region_cell(w2, 0, {8, 0, 0}, {512, 3, 3}) == 0

    # 3. 玩家站在东片边界伸手往西片放块（place_core）同样被同一提交入口拒绝，绝不双写脑裂。
    assert {:error, :outside_shard} = World.place_core(w2, %{cid: 77}, {511, 4, 4}, 11)
    assert World.seq(w2) == 0

    # 4. 片内合法写照常提交。
    assert {:ok, 1} = World.apply_edit(w2, :operator, {512, 2, 2}, 19)
    assert decode_region_cell(w2, 0, {8, 0, 0}, {512, 2, 2}) == 19

    # 5. 热域邻域扩张不跨越分片边界（避免贴缝燃烧向对片写 damage 行触发提交失败）。
    plan =
      VoxelRegion.ThermalWork.plan(
        VoxelRegion.ThermalWork.new(),
        %{{512, 2, 2} => %{power_w: 100.0, remaining_j: 1000.0}},
        %{},
        %{},
        b2
      )

    assert MapSet.member?(plan.cells, {512, 2, 2})
    refute MapSet.member?(plan.cells, {511, 2, 2})
  end

  test "ShardMigration 幂等拆分存量 default 单世界为双分片并完整保留两侧页段、信标路由与浮空岛分片清障", %{
    root: root,
    b1: b1,
    b2: b2
  } do
    # 1. 启动旧式单分片（shard_id="default"）世界，分别在西侧（x=20）与东侧（x=520）写入建筑体素并做一次 compact + 后缀日志。
    w_single =
      start_supervised!(
        Supervisor.child_spec(
          {World,
           source: TestSupport.Source,
           root: Path.join(root, "shard1"),
           observer: self(),
           name: nil,
           log: OverlayLog.Db},
          id: :legacy_default_world
        )
      )

    assert {:ok, 1} = World.apply_edit(w_single, :operator, {20, 2, 2}, 11)
    assert {:ok, 2} = World.apply_edit(w_single, :operator, {520, 2, 2}, 24)
    assert :ok = World.compact(w_single)
    # compact 后再写一笔西侧日志后缀（模拟现网青岚 4,766 行 overlay_log）。
    assert {:ok, 3} = World.apply_edit(w_single, :operator, {21, 2, 2}, 19)
    :ok = stop_supervised!(:legacy_default_world)

    # 2. 执行幂等单事务拆分：'default' -> shard_west (rx < 8) + shard_east (rx >= 8)。
    assert {:ok, %{status: :split, prefix: 2, overlay_rows_moved: moved}} =
             VoxelRegion.ShardMigration.split_default_shard!(@cv, [b1, b2])

    assert moved >= 1

    # 二次重复执行完全幂等，不报错不破坏数据。
    assert {:ok, %{status: :already_split}} =
             VoxelRegion.ShardMigration.split_default_shard!(@cv, [b1, b2])

    # 3. 冷启双分片，验证两侧均继承 prefix=2（绝不触发 clear_unpublished 清空建筑段！）并各自完整恢复。
    w1 =
      start_supervised!(
        Supervisor.child_spec(
          {World,
           source: TestSupport.Source,
           root: Path.join(root, "shard1"),
           observer: self(),
           name: nil,
           log: OverlayLog.Db,
           shard_id: "shard_west",
           shard_bounds: b1},
          id: :split_west
        )
      )

    w2 =
      start_supervised!(
        Supervisor.child_spec(
          {World,
           source: TestSupport.Source,
           root: Path.join(root, "shard2"),
           observer: self(),
           name: nil,
           log: OverlayLog.Db,
           shard_id: "shard_east",
           shard_bounds: b2},
          id: :split_east
        )
      )

    assert World.seq(w1) == 3
    assert World.seq(w2) == 2
    assert decode_region_cell(w1, 0, {0, 0, 0}, {20, 2, 2}) == 11
    assert decode_region_cell(w1, 0, {0, 0, 0}, {21, 2, 2}) == 19
    assert decode_region_cell(w2, 0, {8, 0, 0}, {520, 2, 2}) == 24

    # 4. 挂载 ShardRouter 后验证跨分片范围检索（用于 Galaxia 换泊 clear_airway 与 CollisionStream 跨片拉窗）。
    prev_router = Application.get_env(:voxel_region, :shard_router)

    on_exit(fn ->
      if prev_router == nil,
        do: Application.delete_env(:voxel_region, :shard_router),
        else: Application.put_env(:voxel_region, :shard_router, prev_router)
    end)

    Application.put_env(:voxel_region, :shard_router, %{
      shards: [%{bounds: b1, server: w1}, %{bounds: b2, server: w2}],
      coarse: nil
    })

    assert ShardRouter.server_for_l0_region({0, 8, 0}, w1) == w1
    assert ShardRouter.server_for_l0_region({21, 8, -20}, w1) == w2
    assert ShardRouter.servers_overlapping_box({{0, 2900, 0}, {200, 3100, 200}}, w1) == [w1]
    assert ShardRouter.servers_overlapping_box({{1400, 2900, 1400}, {1800, 3100, 1800}}, w1) == [w2]
    assert ShardRouter.servers_overlapping_box({{450, 2900, 0}, {580, 3100, 200}}, w1) == [w1, w2]

    # 5. CollisionStream 跨分片切窗（西片 -> 东片）后，旧分片写入不得再投递旧 seq delta，新分片写入正常投递。
    west_box = {{0, 0, 0}, {1, 1, 1}}
    east_box = {{8, 0, 0}, {9, 1, 1}}
    {:ok, stream} = VoxelRegion.CollisionStream.start(w1, self(), self(), west_box)
    assert_receive {:collision_stream, ^stream, c1, {:window, snap1}}, 5_000
    assert snap1.shard_id == b1.shard_code
    VoxelRegion.CollisionStream.acknowledge(stream, c1)

    VoxelRegion.CollisionStream.window(stream, east_box, [east_box])
    assert_receive {:collision_stream, ^stream, c2, {:window, snap2}}, 5_000
    assert snap2.shard_id == b2.shard_code
    VoxelRegion.CollisionStream.acknowledge(stream, c2)

    assert {:ok, 4} = World.apply_edit(w1, :operator, {22, 2, 2}, 11)
    assert {:ok, 3} = World.apply_edit(w2, :operator, {521, 2, 2}, 24)
    assert_receive {:collision_stream, ^stream, _c3, %MmoContracts.Voxel.CanonicalDelta{transaction_seq: 3}}, 5_000
    refute_receive {:collision_stream, ^stream, _, %MmoContracts.Voxel.CanonicalDelta{transaction_seq: 4}}, 150
  end

  defp decode_region_cell(world, level, region, cell) do
    local = Payload.local(region, cell)
    decode_region_local(world, level, region, local)
  end

  defp decode_region_local(world, level, region, local) do
    req =
      IO.iodata_to_binary(
        Codec.encode_request(0, [%{level: level, region: region, have_seq: 0, have_hash: 0}])
      )

    assert {:ok, iodata} = World.serve(world, req)

    assert {:ok, _cv, [{:payload, ^level, ^region, bytes}]} =
             Codec.decode_reply(IO.iodata_to_binary(iodata))

    assert {:ok, payload} = Payload.decode(bytes)
    Payload.material(payload, local)
  end
end
