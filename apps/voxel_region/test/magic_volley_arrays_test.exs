defmodule VoxelRegion.MagicVolleyArraysTest do
  @moduledoc """
  只测试：发射阵列三元正交（`anchor.volley` 天顶面 / `anchor.halo` 背后竖直束 / `anchor.sphere` 目标球壳点）。
  复用 `VoxelRegion.TestSupport.MagicWorld` 与真实 World 公共施法入口。
  """
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias VoxelRegion.{TestSupport, World}
  alias VoxelRegion.Magic.{Catalog, Program, Signature}
  alias VoxelRegion.World.Volley
  alias VoxelRegion.TestSupport.MagicWorld

  defmodule CaptureClock do
    @moduledoc "只测试：转发 `send_after` 消息给测试进程以便确定性步进连施。"
    @behaviour VoxelRegion.World.Clock
    @impl true
    def now(_), do: 0

    @impl true
    def schedule(test_pid, _dest, msg, delay_ms) do
      send(test_pid, {:scheduled, msg, delay_ms})
      make_ref()
    end

    @impl true
    def cancel(_, _), do: false
  end

  defp setup_world_with_capture(context) do
    c = MagicWorld.setup_world(%{})
    # 用带 CaptureClock 的独立 World 替换以便捕获连施定时消息
    if context[:freeze] do
      {:ok, _} = World.apply_edit(c.w, context[:page] || {670, 0, 1}, 11)
      :ok = World.compact(c.w)
    end

    stop_supervised!(:world)
    stop_supervised!(101)
    stop_supervised!(102)
    fixtures = Path.expand("fixtures/combustion", __DIR__)

    w =
      start_supervised!(
        {World,
         world_profile: TestSupport.isolated_profile(),
         source: VoxelRegion.TestSupport.Source,
         production_materials: [15],
         log: TestSupport.HeldPageLog,
         root: c.root,
         observer: self(),
         name: nil,
         clock: {CaptureClock, self()},
         server_clock: {MagicWorld.Clock, c.clock},
         property_catalog_path:
           Path.join(
             fixtures,
             "b1aca50376c972b4d40b75f19bc6fb36a535e897e0ae73223e8b0e52235aa3ec.json"
           ),
         thermal_environment_path: Path.join(fixtures, "environment-radiation.json"),
         magic_catalog_path: Catalog.published_path()},
        id: :world
      )

    {:ok, _} = World.apply_edits(w, for(x <- -4..6, z <- -4..6, do: {{x, 0, z}, 11}))
    :ok = TestSupport.activate_simulation(w, {{-8, 0, -4}, {12, 6, 10}})
    a = MagicWorld.player(w, 101, 0.5, 1)
    %{c | w: w, a: a}
  end

  setup :setup_world_with_capture

  defp unit({dx, dy, dz}) do
    l = :math.sqrt(dx * dx + dy * dy + dz * dz)
    {dx / l, dy / l, dz / l}
  end

  defp spell_request(c, a, program, dir, opts) do
    seq = System.unique_integer([:positive, :monotonic])

    base = %{
      request_id: seq,
      client_intent_seq: seq,
      logical_scene_id: 1,
      action: Keyword.get(opts, :action, 1),
      catalog_digest: c.catalog.digest,
      direction: dir,
      micro: {0, 0, 0},
      granularity: 0,
      incarnation: 0,
      owner: {0, 0},
      material: 0,
      program: program
    }

    request =
      if Keyword.get(opts, :resolve_voxel, false) do
        {:ok, target} = World.tool_intent(c.w, a, Map.merge(base, %{action: 0, tool_id: 1}))

        Map.merge(
          base,
          Map.take(target, [:micro, :granularity, :incarnation, :owner, :material])
        )
      else
        base
      end

    {Map.merge(a, %{received_us: seq * 1_000_000, clock_node: node()}), request}
  end

  defp do_spell(c, a, program, dir, opts \\ []) do
    {actor, request} = spell_request(c, a, program, dir, opts)
    # 常规授权助手观察周边 27 页，会提前加载下一发才需要的页。
    if opts[:cold] do
      :ok = GenServer.call(a.player, :watch_cast)
      task = Task.async(fn -> World.spell_intent(c.w, actor, request) end)
      assert_receive {:cast_ready, key}, 3000
      {:ok, current} = actor.refresh.(actor.player, actor.identity)
      send(c.w, {:authorize_cast, key, current, request})
      Task.await(task)
    else
      TestSupport.spell(c.w, actor, request)
    end
  end

  defp volleys(c), do: World.simulation_snapshot(c.w, [101], {{-2, -2, -2}, {2, 2, 2}}).volleys

  defp halo(c) do
    assert {:ok, _} = MagicWorld.cast(c, c.a, "halo_barrage", {1.0, 0.0, 0.0})
    assert_receive {:scheduled, {:volley_step, 101, _} = msg, 350}, 2000
    msg
  end

  defp stop_log(c, msg) do
    capture_log(fn ->
      send(c.w, msg)
      MagicWorld.await(fn -> volleys(c) == %{} end)
    end)
  end

  test "4 m 供能链球壳边界续发，超出 1 mm 撤阵，折返重放不扣款", c do
    # 在正式球壳的品质与能量段追加一档接收及 1000 W、4 m 链。
    <<head::binary-size(25), 1, heat::binary-size(5), 1, energy::binary-size(4), rest::binary>> =
      Enum.find(c.catalog.presets, &(&1.id == "sphere_convergence")).program

    bytes =
      <<head::binary, 2, heat::binary, 21::16, 1, 2, energy::binary, 28::16, 1000::16, 4,
        rest::binary>>

    ref = make_ref()
    :ok = World.canonical_snapshot_and_subscribe(c.w, {{-2, -2, -2}, {2, 2, 2}}, self(), ref)
    assert_receive {:canonical_snapshot, ^ref, _}, 5000

    assert {:ok, %{caster: far}} =
             do_spell(c, c.a, bytes, unit({2.0, -1.5, 0.0}), action: 0, resolve_voxel: true)

    assert :domain in far.rejects
    assert {:ok, _} = do_spell(c, c.a, bytes, unit({1.0, -1.5, 0.0}), resolve_voxel: true)
    assert_receive {:scheduled, {:volley_step, 101, _} = msg, 220}
    move = fn x -> GenServer.call(c.a.player, {:pose, {x, 2.2, 0.5}, {x, 0.7, 0.5}}) end
    :ok = move.(-0.5)
    send(c.w, msg)
    assert_receive {:scheduled, {:volley_step, 101, _} = third, 220}, 2000
    assert volleys(c)[101].emitted == 2
    before = MagicWorld.balance(c, c.a)
    :ok = move.(-0.501)

    log =
      capture_log(fn ->
        send(c.w, third)
        assert_receive {:canonical_delta, %{transaction: %{volleys: %{101 => %{live: 0}}}}}, 2000
      end)

    assert log =~ "reason=:moved"
    :ok = move.(-0.5)
    send(c.w, third)
    assert volleys(c) == %{}
    assert MagicWorld.balance(c, c.a) == before
  end

  test "球壳余发闭包仅按当前眼点和本发向心弹道读取，沿用冻结速度和寿命", c do
    bytes = Enum.find(c.catalog.presets, &(&1.id == "sphere_convergence")).program
    {:ok, program} = Program.decode_ir(bytes, c.catalog)
    token = make_ref()

    # 起手在另一页，旧射线指向 +X。当前眼点附近跨越 Y 页界，本发朝 -X 飞 100 m。
    pending = %{
      program: program,
      actor: %{eye: {65.0, 55.0, 32.0}, cast_path: %{keys: [{0, {3, 0, 0}}]}},
      request: %{direction: {1.0, 0.0, 0.0}}
    }

    step = %{
      token: token,
      phase: :ready,
      pending: pending,
      domain_m: 6,
      quote: %{life_s: 0.4, launch_speed_mps: 200.0},
      effect: %{index: 1, target: {60.0, 60.0, 32.0}, direction: {-1.0, 0.0, 0.0}}
    }

    pose = %{eye: {59.0, 60.0, 32.0}, feet: {59.0, 58.5, 32.0}}
    state = %{magic: c.catalog, volleys: %{101 => step}}

    assert {[], keys, []} =
             VoxelRegion.World.Closure.needs(state, {:volley_step_ready, 101, token, pose})

    assert {0, {-1, 0, 0}} in keys
    assert {0, {0, 1, 0}} in keys
    refute {0, {3, 0, 0}} in keys
    refute {0, {2, 0, 0}} in keys
  end

  @bolt Base.decode16!(
          "020101000700010002000032000000000000010010006401001b0fa001001e7530010001002201002c00",
          case: :mixed
        )
  @tag :boundary
  test "手点片外无论有墙与否都拒绝，片内允许发射", c do
    {:ok, %{groups: [group]}} = Program.decode_ir(@bolt, c.catalog)

    for wall <- [false, true] do
      if wall, do: assert({:ok, _} = World.apply_edit(c.w, {-1, 10, 8}, 11))
      local = %{:sys.get_state(c.w) | shard_bounds: VoxelRegion.ShardBounds.new!(rx_min: 0)}

      fire = fn x ->
        actor = %{c.a | eye: {x, 10.5, 8.5}, feet: {x, 9.0, 8.5}}

        World.Structures.launch(
          local,
          actor,
          %{direction: {-1.0, 0.0, 0.0}},
          group,
          %{},
          %{life_s: 2.0},
          c.catalog
        )
      end

      assert {:ok, %{contact: nil, flight_s: duration}, _} = fire.(0.6)
      assert_in_delta duration, 0.1 / 30, 1.0e-9
      assert {:error, :cast_obstructed, ^local} = fire.(0.4)
    end
  end

  @tag :boundary
  test "首孔恰在半开片界下界仍能向外飞行，片外拒绝", c do
    bytes = Enum.find(c.catalog.presets, &(&1.id == "halo_barrage")).program
    {:ok, %{groups: [group]}} = Program.decode_ir(bytes, c.catalog)
    state = %{:sys.get_state(c.w) | shard_bounds: VoxelRegion.ShardBounds.new!(rx_min: 0)}
    dir = {-0.6, 0.0, 0.8}

    for dx <- [-1.0e-6, 1.0e-6, 0.0] do
      x = 0.2734479478898776 + dx
      actor = %{c.a | eye: {x, 10.5, 8.5}, feet: {x, 9.0, 8.5}}
      effect = Volley.lock_halo(actor.eye, dir, group.form_anchor.params) |> Volley.at(0)
      if dx == 0, do: assert(elem(effect.target, 0) == 0)

      result =
        World.Structures.launch(
          state,
          actor,
          %{direction: dir},
          group,
          effect,
          %{life_s: 2.0},
          c.catalog
        )

      if dx < 0 do
        assert {:error, :cast_obstructed, ^state} = result
      else
        assert {:ok, %{contact: nil} = launch, _} = result
        assert launch.flight_s == 0 == (dx == 0)
        assert World.Structures.body(group, c.catalog, actor, launch, 0, nil).flight
      end
    end
  end

  for cold <- [true, false] do
    @tag :boundary
    test "附面掠射按实际球心装入墙页 cold=#{cold}", c do
      {:ok, _} = World.apply_edit(c.w, {64, 10, 63}, 11)
      {:ok, _} = World.apply_edit(c.w, {32, 10, 64}, 11)
      a = %{c.a | eye: {28.5, 10.5, 63.996}, feet: {28.5, 9.0, 63.996}}
      :ok = GenServer.call(a.player, {:pose, a.eye, a.feet})
      <<2, 1, 1, 7::16, rest::binary>> = @bolt
      bytes = <<2, 1, 1, 8::16, 255, rest::binary>>
      dir = {:math.sqrt(1 - 0.001 * 0.001), 0.0, 0.001}
      :ok = GenServer.call(a.player, :watch_cast)

      {actor, request} = spell_request(c, a, bytes, dir, resolve_voxel: true)

      # 用同一墙和锁面样本，冷页组在取准星后重启，避免工具预读影响断言。
      c =
        if unquote(cold) do
          :ok = World.compact(c.w)
          stop_supervised!(:world)
          %{c | w: MagicWorld.start_world(c)}
        else
          c
        end

      task = Task.async(fn -> World.spell_intent(c.w, actor, request) end)
      assert_receive {:cast_ready, key}, 3000
      state = :sys.get_state(c.w)
      page = {0, {1, 0, 0}}
      assert World.Pages.resident?(state, page) == not unquote(cold)
      assert {:ok, {[], resident, []}} = World.Casting.residency_dependencies(state)
      assert page in resident

      for tag <- [:check_cast, :authorize_cast] do
        assert {[], keys, []} = World.Closure.needs(state, {tag, key, a, request})
        assert page in keys
      end

      {:ok, current} = a.refresh.(a.player, a.identity)
      send(c.w, {:authorize_cast, key, current, request})
      assert {:ok, %{outcome: nil, seq: seq}} = Task.await(task)
      body = :sys.get_state(c.w).thermal.structures[{seq, 0}].body
      assert_in_delta elem(body.origin, 2), 63.95, 1.0e-9
      assert_in_delta elem(body.rest, 0), 63.95, 1.0e-9
      assert elem(body.rest, 2) < 64
    end
  end

  test "旧键的结束通知不能清空新阵", c do
    msg = halo(c)
    assert {_, _} = key = GenServer.call(c.a.player, :volley_key)
    send(c.a.player, {:volley_origin, {c.a.identity, -1}, nil})
    assert GenServer.call(c.a.player, :volley_key) == key
    send(c.w, msg)
    MagicWorld.await(fn -> volleys(c)[101][:emitted] == 2 end)
  end

  test "光轮八孔与 T6 域随眼点平移到负 Y" do
    lock = fn y ->
      Volley.lock_halo({0.5, y, 63.3}, {1.0, 0.0, 0.0}, %{
        "count" => 8,
        "interval_cs" => 35,
        "radius_mm" => 2100
      })
    end

    high = lock.(2.5)
    low = lock.(-20.0)
    assert Volley.in_domain?(low, {0.5, -20.0, 63.3}, 3.16)
    refute Volley.in_domain?(low, {0.5, -20.0, 63.3}, 3.15)

    for i <- 0..7 do
      {x, y, z} = Volley.at(high, i).target
      {^x, ly, ^z} = Volley.at(low, i).target
      assert_in_delta ly, y - 22.5, 1.0e-9
    end
  end

  test "双轴越页的光轮第二孔不读取片外墙，片内同一路径可发射", c do
    alias VoxelRegion.World.{Casting, Structures}
    eye = {0.5, 2.5, 63.3}
    dir = {1.0, 0.0, 0.0}
    bytes = Enum.find(c.catalog.presets, &(&1.id == "halo_barrage")).program
    {:ok, program} = Program.decode_ir(bytes, c.catalog)
    [group] = program.groups
    effect = Volley.lock_halo(eye, dir, group.form_anchor.params) |> Volley.at(1)
    assert {-1, 0, 0} in VoxelRegion.Damage.segment_regions(eye, effect.target)
    assert effect.formation == {-1, 2, 64}
    actor = %{c.a | eye: eye, feet: {0.5, 1.0, 63.3}}
    request = %{direction: dir}
    pending = %{program: program, actor: actor, request: request, checked: %{effect: effect}}
    quote = %{life_s: 0.4, launch_speed_mps: 200.0}
    bounds = VoxelRegion.ShardBounds.new!(rx_min: 0)
    # 只在回调副本设置边界，未向运行中的 World 写入状态。
    state = :sys.get_state(c.w)
    launch = fn s -> Structures.launch(s, actor, request, group, effect, quote, c.catalog) end
    assert {:ok, _, _} = launch.(state)
    {:ok, _} = World.apply_edit(c.w, {-1, 2, 63}, 11)
    wall = :sys.get_state(c.w)
    assert {:error, :cast_obstructed, _} = launch.(wall)

    for s <- [state, wall] do
      local = %{s | shard_bounds: bounds}
      assert Casting.volley_flight_keys(local, pending, effect, quote) == []
      token = make_ref()

      step = %{
        phase: :ready,
        token: token,
        pending: pending,
        effect: effect,
        quote: quote,
        domain_m: 6
      }

      assert {[], keys, []} =
               VoxelRegion.World.Closure.needs(
                 %{local | volleys: %{101 => step}},
                 {:volley_step_ready, 101, token, actor}
               )

      assert Enum.sort(keys) == for(y <- -1..0, z <- 0..1, do: {0, {0, y, z}})

      assert {:error, :cast_obstructed, ^local} =
               Structures.volley_path(local, eye, effect.target)

      assert {:error, :cast_obstructed, ^local} = launch.(local)
    end
  end

  test "球壳首发闭包跟随锁定向心方向，预测走廊止于片界", c do
    alias VoxelRegion.World.Casting
    bytes = Enum.find(c.catalog.presets, &(&1.id == "sphere_convergence")).program
    {:ok, program} = Program.decode_ir(bytes, c.catalog)
    actor = %{c.a | eye: {1.0, 2.5, 32.0}, feet: {1.0, 1.0, 32.0}}
    request = %{direction: {1.0, 0.0, 0.0}}
    effect = %{index: 0, target: {1.5, 2.5, 32.0}, direction: {-1.0, 0.0, 0.0}}
    pending = %{program: program, actor: actor, request: request, checked: %{effect: effect}}
    state = :sys.get_state(c.w)

    assert Enum.sort(Casting.flight_keys(state, pending, actor, request)) == [
             {0, {-1, 0, 0}},
             {0, {0, 0, 0}}
           ]

    local = %{state | shard_bounds: VoxelRegion.ShardBounds.new!(rx_min: 0)}
    assert Casting.flight_keys(local, pending, actor, request) == [{0, {0, 0, 0}}]

    assert {:ok, %{rest: {x, _, _}, flight_s: t}, _} =
             VoxelRegion.World.Structures.launch(
               local,
               actor,
               request,
               hd(program.groups),
               effect,
               %{life_s: 1.0, launch_speed_mps: 30.0},
               c.catalog
             )

    assert_in_delta x, 0.0, 1.0e-9
    assert_in_delta t, 0.05, 1.0e-9
  end

  @tag freeze: true, page: {0, 0, 192}
  test "余发已就绪时断线撤阵，放行页后不出生不扣款，同进程可重新起阵", c do
    a = %{c.a | eye: {0.5, 2.5, 185.5}, feet: {0.5, 1.0, 185.5}}
    :ok = GenServer.call(a.player, {:pose, a.eye, a.feet})
    c = %{c | a: a}
    bytes = Enum.find(c.catalog.presets, &(&1.id == "halo_barrage")).program
    assert {:ok, _} = do_spell(c, a, bytes, {1.0, 0.0, 0.0}, cold: true)
    assert_receive {:scheduled, {:volley_step, 101, token} = msg, 350}

    key = GenServer.call(a.player, :volley_key)
    before = MagicWorld.balance(c, a)
    snapshot = fn -> World.simulation_snapshot(c.w, [101], {{-2, -2, 2}, {2, 2, 3}}) end
    first = snapshot.().structures
    assert map_size(first) == 1
    ref = make_ref()
    # 只订阅远离冷页的窗口，避免初始快照扩邻域提前解冻。
    :ok = World.canonical_snapshot_and_subscribe(c.w, {{0, 0, 0}, {1, 1, 1}}, self(), ref)
    assert_receive {:canonical_snapshot, ^ref, _}, 5000
    :ok = GenServer.call(a.player, {:pose, {0.5, 2.5, 187.5}, {0.5, 1.0, 187.5}})
    path = TestSupport.HeldPageLog.open(c.root, World.content_version(c.w))
    gate = {TestSupport.HeldPageLog, path}
    :persistent_term.put(gate, self())
    on_exit(fn -> :persistent_term.erase(gate) end)
    send(c.w, msg)
    assert_receive {:holding_read, reader}, 5000

    try do
      assert %{phase: :ready, token: ^token} = :sys.get_state(c.w).volleys[101]
      send(c.w, {:volley_disconnected, 101, a.player, key, 1})
      send(c.w, {:body_coherence, 101, a.player, 1.0, nil, a.identity})
      assert_receive {:canonical_delta, %{transaction: %{volleys: %{101 => %{live: 0}}}}}, 2000
      assert snapshot.().volleys == %{}
    after
      send(reader, :continue_read)
    end

    MagicWorld.await(fn ->
      World.stats(c.w).page_loads == 0 and World.admission_status(c.w).ready_count == 0
    end)

    send(c.w, msg)
    assert snapshot.().volleys == %{}
    assert snapshot.().structures == first
    assert MagicWorld.balance(c, a) == before
    fresh = %{session_epoch: 2}
    :ok = GenServer.call(a.player, {:reconnect, fresh})
    send(c.w, {:body_coherence, 101, a.player, 1.0, self(), fresh})
    halo(%{c | a: %{a | identity: fresh}})
    send(c.w, {:volley_disconnected, 101, a.player, key, 1})
    assert snapshot.().volleys[101].emitted == 1
    assert {^fresh, _} = GenServer.call(a.player, :volley_key)
  end

  test "角色回包挂起时另一角色查询不等待，重复定时消息只采样一次", c do
    {:volley_step, 101, token} = msg = halo(c)
    :ok = GenServer.call(c.a.player, :hold_pose)
    assert {:ok, _} = World.caster_state(c.w, 102)
    send(c.w, msg)
    assert_receive {:pose_started, ^token}, 1000

    try do
      send(c.w, msg)
      {us, {:ok, _}} = :timer.tc(fn -> World.caster_state(c.w, 102) end)
      assert us < 50_000
    after
      send(c.a.player, {:release_pose, token})
    end

    MagicWorld.await(fn -> volleys(c)[101][:emitted] == 2 end)
    assert GenServer.call(c.a.player, :volley_key) != nil
    refute_received {:pose_started, _}
  end

  test "姿态截止先到，迟到成功回包不扣款", c do
    {:volley_step, 101, token} = msg = halo(c)
    before = MagicWorld.balance(c, c.a)
    :ok = GenServer.call(c.a.player, :hold_pose)
    key = GenServer.call(c.a.player, :volley_key)
    send(c.w, msg)
    assert_receive {:scheduled, {:volley_pose_timeout, 101, ^token} = timeout, 500}, 1000
    assert_receive {:pose_started, ^token}, 1000

    try do
      assert stop_log(c, timeout) =~ "reason=:context_timeout"
    after
      send(c.a.player, {:release_pose, token})
    end

    assert_receive {:volley_cleared, ^key}, 1000
    assert GenServer.call(c.a.player, :volley_key) == nil
    assert MagicWorld.balance(c, c.a) == before
    assert volleys(c) == %{}
  end

  @tag :freeze
  test "死亡掉落冷页挂起期间撤阵，复活后旧消息不得误杀新阵", c do
    msg = halo(c)
    before = MagicWorld.balance(c, c.a)
    key = GenServer.call(c.a.player, :volley_key)
    death = {:volley_dead, 101, c.a.player, key, 1}
    path = TestSupport.HeldPageLog.open(c.root, World.content_version(c.w))
    gate = {TestSupport.HeldPageLog, path}
    :persistent_term.put(gate, self())
    on_exit(fn -> :persistent_term.erase(gate) end)
    send(c.w, death)
    send(c.w, {:body_death, 101, {670.5, 1.0, 1.5}})
    assert_receive {:holding_read, reader}, 5000

    try do
      :ok = GenServer.call(c.a.player, :next_life)
      send(c.w, msg)
      assert volleys(c) == %{}
      assert MagicWorld.balance(c, c.a) == before
      halo(c)
      send(c.w, death)
      assert volleys(c)[101].emitted == 1
    after
      send(reader, :continue_read)
    end

    MagicWorld.await(fn ->
      World.stats(c.w).page_loads == 0 and World.admission_status(c.w).ready_count == 0
    end)

    assert volleys(c)[101].emitted == 1
  end

  test "旧阵不能接纳复活后的姿态", c do
    msg = halo(c)
    before = MagicWorld.balance(c, c.a)
    :ok = GenServer.call(c.a.player, :next_life)
    assert stop_log(c, msg) =~ "reason=:invalid_session"
    assert MagicWorld.balance(c, c.a) == before
  end

  for {foot, reason} <- [
        {%{writable: false}, :protected_region},
        {{:error, :island_unavailable}, :island_unavailable},
        {{:error, :page_failed}, :page_failed}
      ] do
    test "浮岛脚点 #{inspect(reason)} 时停止且不扣款", c do
      msg = halo(c)
      before = MagicWorld.balance(c, c.a)
      :ok = GenServer.call(c.a.player, {:island, unquote(Macro.escape(foot))})
      first = MagicWorld.snapshot(c).structures
      assert stop_log(c, msg) =~ "reason=" <> inspect(unquote(reason))
      assert MagicWorld.snapshot(c).structures == first
      assert MagicWorld.balance(c, c.a) == before
    end
  end

  test "目录包含 anchor.halo(69) 与 anchor.sphere(70) 及精选预设，且签名约束正交", c do
    catalog = c.catalog
    assert %{id: "anchor.halo", section: :form_anchor} = catalog.symbols[69]
    assert %{id: "anchor.sphere", section: :form_anchor} = catalog.symbols[70]

    halo = Enum.find(catalog.presets, &(&1.id == "halo_barrage"))
    sphere = Enum.find(catalog.presets, &(&1.id == "sphere_convergence"))
    assert halo != nil, "缺少预设 halo_barrage"
    assert sphere != nil, "缺少预设 sphere_convergence"

    assert {:ok, halo_prog} = Program.decode_ir(halo.program, catalog)
    assert :ok = Signature.check(halo_prog.groups, catalog)
    assert {:ok, sphere_prog} = Program.decode_ir(sphere.program, catalog)
    assert :ok = Signature.check(sphere_prog.groups, catalog)

    # anchor.sphere 显式排斥 move.track（33），而 anchor.halo 兼容 move.track
    track_glyph = %Program.Glyph{id: "move.track", index: 33, params: %{"turn_deg_per_s" => 90}}

    halo_with_track =
      Enum.map(halo_prog.groups, fn g -> %{g | motion: g.motion ++ [track_glyph]} end)

    assert :ok = Signature.check(halo_with_track, catalog)

    sphere_with_track =
      Enum.map(sphere_prog.groups, fn g -> %{g | motion: g.motion ++ [track_glyph]} end)

    assert {:error, _} = Signature.check(sphere_with_track, catalog)
  end

  test "Volley 几何分布纯值不变量：BackHalo 背后竖直共面；TargetSphere 上半球仰角 ≥ 18° 且初速直指球心" do
    eye = {0.5, 2.5, 0.5}

    # 从圆盘上方看，先越界的是 y=0.5 的目标格中心。顶面中心和整个圆盘仍在域内。
    disc =
      Volley.lock(%{micro: {16, 7, 16}}, 0.0, eye, %{
        "count" => 16,
        "interval_cs" => 50,
        "height_mm" => 4500,
        "radius_mm" => 1400
      })

    assert Volley.in_domain?(disc, {2.5, 6.5, 2.5}, 6.0)
    refute Volley.in_domain?(disc, {2.5, 6.51, 2.5}, 6.0)

    aim = {1.0, 0.0, 0.0}
    halo = Volley.lock_halo(eye, aim, %{"count" => 12, "interval_cs" => 35, "radius_mm" => 2100})
    assert halo.pattern == :halo
    assert halo.formation_distance_m <= 6.0

    {cx, cy, cz} = halo.center
    assert cx < elem(eye, 0) - 0.8

    for i <- 0..11 do
      p = Volley.at(halo, i)
      {px, py, pz} = p.target
      assert_in_delta px, cx, 1.0e-6
      dist_in_plane = :math.sqrt((py - cy) ** 2 + (pz - cz) ** 2)
      assert dist_in_plane >= 0.9
      assert py >= 0.35
    end

    sphere =
      Volley.lock_sphere(%{micro: {16, 7, 16}}, 3.0, eye, %{
        "count" => 10,
        "interval_cs" => 20,
        "height_mm" => 1200,
        "radius_mm" => 2000
      })

    assert sphere.pattern == :sphere
    {scx, scy, _scz} = sphere.center
    assert_in_delta scy, 2.2, 1.0e-6

    for i <- 0..9 do
      p = Volley.at(sphere, i)
      {px, py, pz} = p.target
      {dx, dy, dz} = p.direction
      vx = scx - px
      vy = scy - py
      vz = elem(sphere.center, 2) - pz
      len = :math.sqrt(vx * vx + vy * vy + vz * vz)
      assert_in_delta len, 2.0, 1.0e-5
      assert (py - scy) / len >= 0.30
      assert_in_delta dx, vx / len, 1.0e-6
      assert_in_delta dy, vy / len, 1.0e-6
      assert_in_delta dz, vz / len, 1.0e-6
    end
  end

  test "World 集成：halo_barrage 无需方块目标沿准星连发，逐发扣费并同步 volleys", c do
    halo = Enum.find(c.catalog.presets, &(&1.id == "halo_barrage"))
    assert halo != nil

    assert {:ok, %{caster: quote}} = do_spell(c, c.a, halo.program, {1.0, 0.0, 0.0}, action: 0)
    assert quote.rejects == []
    assert quote.quote_j > 0

    before = MagicWorld.balance(c, c.a)
    assert {:ok, %{outcome: nil}} = do_spell(c, c.a, halo.program, {1.0, 0.0, 0.0})

    volleys = fn -> World.simulation_snapshot(c.w, [101], {{-2, -2, -2}, {2, 2, 2}}).volleys end
    assert %{live: 1, emitted: 1, count: 8, radius_m: r} = volleys.()[101]
    assert_in_delta r, 2.1, 1.0e-4
    assert before - MagicWorld.balance(c, c.a) > 0

    # 消费第二发连施消息
    assert_receive {:scheduled, {:volley_step, 101, _} = msg, 350}, 2_000
    :ok = GenServer.call(c.a.player, {:pose, {0.5, 2.5, 1.3}, {0.5, 1.0, 1.3}})
    send(c.w, msg)
    MagicWorld.await(fn -> volleys.()[101][:emitted] == 2 end)
    MagicWorld.closed(c)
  end

  test "光轮首发后在域内移到墙后，按当前眼点拒绝余发且不追扣", c do
    halo = Enum.find(c.catalog.presets, &(&1.id == "halo_barrage"))
    assert {:ok, %{seq: seq}} = do_spell(c, c.a, halo.program, {1.0, 0.0, 0.0})
    assert_receive {:scheduled, {:volley_step, 101, _} = msg, 350}, 2_000
    before = MagicWorld.balance(c, c.a)
    {:ok, _} = World.apply_edits(c.w, for(y <- 1..4, z <- -2..3, do: {{1, y, z}, 11}))
    :ok = GenServer.call(c.a.player, {:pose, {2.2, 2.5, 0.5}, {2.2, 1.0, 0.5}})
    assert stop_log(c, msg) =~ "reason=:cast_obstructed"
    assert MagicWorld.balance(c, c.a) == before
    assert Map.has_key?(MagicWorld.snapshot(c).structures, {seq, 0})
    assert World.simulation_snapshot(c.w, [101], {{-2, -2, -2}, {2, 2, 2}}).volleys == %{}
  end

  test "World 集成：halo_barrage 背后有石墙阻挡生成点时起手拒绝 :cast_obstructed 且不扣能", c do
    halo = Enum.find(c.catalog.presets, &(&1.id == "halo_barrage"))

    # 施法者在 (0.5, 1.0, 0.5)，面向 +X，背后 x = -1 竖起一堵完整石墙阻断眼点到背后发射点的通路
    wall = for y <- 1..4, z <- -2..3, do: {{-1, y, z}, 11}
    {:ok, _} = World.apply_edits(c.w, wall)
    before = MagicWorld.balance(c, c.a)
    assert {:error, :cast_obstructed} = do_spell(c, c.a, halo.program, {1.0, 0.0, 0.0})
    assert MagicWorld.balance(c, c.a) == before
  end

  test "World 集成：sphere_convergence 球壳内向围杀 6m 域内命中且初速指向球心；超 6m 域拒绝", c do
    sphere = Enum.find(c.catalog.presets, &(&1.id == "sphere_convergence"))
    assert sphere != nil

    # 瞄准 (2, 0, 2) 顶面（距眼点 (0.5, 2.5, 0.5) 约 2.6m，加半径 2.0m = 4.6m ≤ 6m）
    dir_near = unit({2.5 - 0.5, 1.0 - 2.5, 2.5 - 0.5})

    assert {:ok, %{caster: q}} =
             do_spell(c, c.a, sphere.program, dir_near, action: 0, resolve_voxel: true)

    assert q.rejects == []

    assert {:ok, %{outcome: nil, seq: seq}} =
             do_spell(c, c.a, sphere.program, dir_near, resolve_voxel: true)

    volleys = fn -> World.simulation_snapshot(c.w, [101], {{-2, -2, -2}, {2, 2, 2}}).volleys end

    assert %{live: 1, emitted: 1, count: 8, target: {2.5, 1.0, 2.5}, sky: {2.5, 2.2, 2.5}} =
             volleys.()[101]

    # 校验首发结构的初速严格指向球心 (2.5, 2.2, 2.5)
    snap = MagicWorld.snapshot(c)
    st = Map.fetch!(snap.structures, {seq, 0})
    {ox, oy, oz} = st.origin
    {vx, vy, vz} = st.velocity
    {tx, ty, tz} = {2.5 - ox, 2.2 - oy, 2.5 - oz}
    dot = vx * tx + vy * ty + vz * tz

    cos =
      dot / (:math.sqrt(vx * vx + vy * vy + vz * vz) * :math.sqrt(tx * tx + ty * ty + tz * tz))

    assert cos > 0.999

    # 第二发不同发射点同样指向球心
    assert_receive {:scheduled, {:volley_step, 101, _} = msg, 220}, 2_000
    :ok = GenServer.call(c.a.player, {:pose, {-0.3, 2.5, 0.5}, {-0.3, 1.0, 0.5}})
    send(c.w, msg)
    MagicWorld.await(fn -> volleys.()[101][:emitted] == 2 end)
    MagicWorld.closed(c)

    # 超 6m 域拒绝：瞄准 (5, 0, 5) 距眼点 ~6.5m，加球壳半径必拒 :domain
    dir_far = unit({5.5 - 0.5, 1.0 - 2.5, 5.5 - 0.5})

    assert {:ok, %{caster: q_far}} =
             do_spell(c, c.a, sphere.program, dir_far, action: 0, resolve_voxel: true)

    assert :domain in q_far.rejects
  end
end
