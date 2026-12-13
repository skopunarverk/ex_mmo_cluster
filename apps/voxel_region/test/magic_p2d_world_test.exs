defmodule VoxelRegion.MagicP2DWorldTest do
  @moduledoc "只测试，真实 World 和热内核，独立日志，注入时钟与角色上下文。"
  use ExUnit.Case, async: false
  import VoxelRegion.TestSupport.MagicWorld
  alias VoxelRegion.{World, TestSupport}
  alias VoxelRegion.TestSupport.MagicWorld.Clock
  @forward {0.0, 0.0, 1.0}
  @down {0.0, -1.0, 0.0}
  @back {0.0, 0.0, -1.0}

  setup :setup_world

  defp time(c, quarter) do
    clock = MmoContracts.WorldTime.configured()
    target = clock.epoch_us - clock.offset_us + quarter * clock.day_duration_s * 250_000
    delta = target - MmoContracts.ServerTime.server_us({Clock, c.clock})
    Agent.update(c.clock, &(&1 + delta))
  end

  defp restart(c) do
    :ok = stop_supervised(:world)
    w = start_world(c)
    :ok = TestSupport.activate_simulation(w, {{-8, 0, -4}, {12, 6, 10}})
    %{c | w: w}
  end

  test "正午、遮顶、深夜与次日驱动昼夜灯，排除自身", c do
    time(c, 1)
    id = build(c, c.a, "daylight_lantern", @forward)
    assert tick(c).magic_ports[id].illuminance_bp == 10000
    assert snapshot(c).structures[id].glow_w == 0
    for _ <- 1..3, do: tick(c)
    {:ok, _} = World.apply_edit(c.w, {0, 4, 1}, 11)
    assert tick(c).magic_ports[id].illuminance_bp == 0
    assert snapshot(c).structures[id].glow_w > 0
    time(c, 3)
    {:ok, _} = World.apply_edit(c.w, {0, 4, 1}, 0)
    for _ <- 1..3, do: assert(tick(c).magic_ports[id].illuminance_bp == 0)
    time(c, 5)
    tick(c)
    assert snapshot(c).structures[id].glow_w == 0
  end

  test "夜间隔墙开门，透光关阀，下一拍断链", c do
    time(c, 3)
    id = build(c, c.a, "door_alarm", @forward)
    build(c, c.b, "sustained_lamp", @back)
    {:ok, _} = World.apply_edit(c.w, {0, 2, 2}, 11)
    l = tick(c)
    assert l.magic_ports[id].illuminance_bp == 0 and l.magic_ports[id].receive_enabled
    assert Map.has_key?(l.feed_chains, {id, 101})
    {:ok, _} = World.apply_edit(c.w, {0, 2, 2}, 0)
    l = tick(c)
    assert l.magic_ports[id].illuminance_bp > 0
    refute l.magic_ports[id].receive_enabled
    refute Map.has_key?(tick(c).feed_chains, {id, 101})
  end

  test "守门核重放、透光展开中过检查点、热交换与三秒释放", c do
    time(c, 1)
    {:ok, _} = World.apply_edit(c.w, {0, 4, 0}, 11)
    id = build(c, c.a, "folded_guardian", @down)
    assert :folded in snapshot(c).structures[id].status
    initial = tick(c).magic_ports[id]
    assert initial.folded and initial.illuminance_bp == 0
    c = restart(c)
    assert closed(c).magic_ports[id] == initial
    {:ok, _} = World.apply_edit(c.w, {0, 4, 0}, 0)
    opening = tick(c).magic_ports[id]
    assert opening.fold_state == :unfolding
    assert :ok = World.compact(c.w)
    c = restart(c)
    assert closed(c).magic_ports[id] == opening
    assert tick(c).magic_ports[id].unfold_remaining_ticks == 1
    assert tick(c).magic_ports[id].fold_state == :unfolded
    refute :folded in snapshot(c).structures[id].status
    assert tick(c).magic_ports[id].e_th_mj < initial.e_th_mj
    for _ <- 1..2, do: assert(Map.has_key?(tick(c).magic_ports, id))
    refute Map.has_key?(tick(c).magic_ports, id)
  end

  test "出生和调节共享三核配额，邻核释放引发 E2 扰乱", c do
    time(c, 3)
    ids = for _ <- 1..3, do: build(c, c.a, "folded_guardian", @down)
    assert {:error, :folded_limit} = cast(c, c.a, "folded_guardian", @down)
    raw = Enum.find(c.catalog.presets, &(&1.id == "folded_guardian")).program
    normal = :binary.replace(raw, <<1, 32::16, 1, 100::16>>, <<1, 32::16, 0, 100::16>>)
    :ok = GenServer.call(c.a.player, {:pose, {0.5, 2.5, 3.5}, {0.5, 1.0, 3.5}})
    a = %{c.a | eye: {0.5, 2.5, 3.5}, feet: {0.5, 1.0, 3.5}}
    other = build(c, a, normal, @down)
    fold = <<2, 0, 1, 1::16, 0, 11, 1::16>>
    assert {:error, :folded_limit} = cast(c, a, fold, @down)
    :ok = GenServer.call(c.a.player, {:pose, c.a.eye, c.a.feet})
    assert {:ok, _} = cast(c, c.a, <<2, 0, 1, 1::16, 1, 0, 0::16>>, @down)
    assert Enum.count(ids, &Map.has_key?(closed(c).magic_ports, &1)) == 2
    l = tick(c)
    assert Enum.all?(ids, &is_nil(l.magic_ports[&1]))
    :ok = GenServer.call(c.a.player, {:pose, a.eye, a.feet})
    assert {:ok, _} = cast(c, a, fold, @down)
    assert closed(c).magic_ports[other].folded
  end

  test "采煤点木，火源表面可见，墙挡住时无贡献", c do
    time(c, 3)
    {:ok, _} = World.apply_edits(c.w, [{{-6, 1, -4}, 15}, {{0, 2, 3}, 19}, {{0, 2, 2}, 11}])
    :ok = TestSupport.mine_authored(c.w, c.b.cid)
    id = build(c, c.a, "door_alarm", @forward)

    req = %{
      request_id: 1,
      client_intent_seq: 1,
      logical_scene_id: 1,
      action: 0,
      granularity: 0,
      direction: @back,
      micro: {0, 0, 0},
      incarnation: 0,
      owner: {0, 0},
      material: 0,
      tool_id: 9
    }

    {:ok, target} = World.tool_intent(c.w, c.b, req)

    req =
      Map.merge(req, Map.take(target, [:micro, :granularity, :incarnation, :owner, :material]))

    {:ok, _} =
      World.tool_intent(c.w, Map.merge(c.b, %{received_us: 2_000_000, clock_node: node()}), %{
        req
        | action: 1,
          request_id: 2,
          client_intent_seq: 2
      })

    l = tick(c)
    assert l.combustion_j > 0 and l.magic_ports[id].illuminance_bp == 0
    {:ok, _} = World.apply_edit(c.w, {0, 2, 2}, 0)
    l = tick(c)
    assert l.magic_ports[id].illuminance_bp > 0 and not l.magic_ports[id].receive_enabled
    refute Map.has_key?(tick(c).feed_chains, {id, 101})
  end

  test "同拍四条规则争三个核位，展开过渡仍占位，完成后可再次调节", c do
    # 读取自己的展开态，首次满足时申请折叠。不同方向让准星可分别选中。
    raw =
      <<2, 1, 1, 7::16, 0, 1, 2::16, 0, 200::16, 0::48, 0, 1, 27::16, 0x21F4::16, 1, 32::16, 0,
        100::16, 1, 0, 1, 63::16, 15, 3, 0::16, 255, 1, 64::16, 11, 1::16, 0>>

    east = {1.0, 0.0, 0.0}

    [first, _, _, last] =
      ids = for dir <- [@forward, @back, {-1.0, 0.0, 0.0}, east], do: build(c, c.a, raw, dir)

    # 同拍的前三个折叠事件必须出现在第四个拒绝之前。
    previous = Logger.level()
    Logger.configure(level: :info)

    {l, log} =
      try do
        ExUnit.CaptureLog.with_log(fn -> tick(c) end)
      after
        Logger.configure(level: previous)
      end

    assert Enum.map(ids, &l.magic_ports[&1].folded) == [true, true, true, false]

    assert Regex.scan(~r/voxel_(?:magic_ports|magic_adjust) sid=\{(\d+), 0\}/, log,
             capture: :all_but_first
           ) == Enum.map(ids, fn {seq, 0} -> [to_string(seq)] end)

    for _ <- 1..4, do: tick(c)
    assert {:ok, _} = cast(c, c.a, <<2, 0, 1, 1::16, 0, 11, 0::16>>, @forward)
    assert tick(c).magic_ports[first].fold_state == :unfolding
    fold = <<2, 0, 1, 1::16, 0, 11, 1::16>>
    assert {:error, :folded_limit} = cast(c, c.a, fold, east)
    assert tick(c).magic_ports[first].fold_state == :unfolded
    assert {:ok, _} = cast(c, c.a, fold, east)
    assert closed(c).magic_ports[last].folded
  end

  test "局部光只见八米内最近八盏，关阀及复开按真实施法冷却", c do
    time(c, 3)
    id = build(c, c.a, "door_alarm", @forward)

    lamp =
      <<2, 1, 1, 7::16, 0, 1, 2::16, 0, 200::16, 0::48, 1, 16::16, 100::16, 1, 27::16, 0x21F4::16,
        0, 0>>

    # 感光点 z=1。背向灯在 z=9，正向灯在 z=10。
    {:ok, _} = World.apply_edit(c.w, {0, 0, 9}, 11)
    far = player(c.w, 103, 9.5, 1)
    build(c, far, lamp, @forward)
    assert tick(c).magic_ports[id].illuminance_bp == 0
    build(c, far, lamp, @back)
    assert tick(c).magic_ports[id].illuminance_bp == 156
    # z=4 的六盏与 z=5 的两盏占满八条射线，z=9 的灯被排除。
    for _ <- 1..6, do: build(c, c.b, lamp, @back)
    near = player(c.w, 104, 4.5, 2)
    for _ <- 1..2, do: build(c, near, lamp, @forward)
    assert tick(c).magic_ports[id].illuminance_bp == 6 * 1111 + 2 * 625
    off = <<2, 0, 1, 1::16, 0, 10, 0::16>>
    on = <<2, 0, 1, 1::16, 0, 10, 1::16>>
    assert {:ok, _} = cast(c, c.a, off, @forward)
    assert tick(c).magic_ports[id].illuminance_bp == nil
    assert {:error, :knob_cooldown} = cast(c, c.a, on, @forward)
    for _ <- 1..3, do: tick(c)
    assert {:ok, _} = cast(c, c.a, on, @forward)
    assert tick(c).magic_ports[id].illuminance_bp > 0
  end
end
