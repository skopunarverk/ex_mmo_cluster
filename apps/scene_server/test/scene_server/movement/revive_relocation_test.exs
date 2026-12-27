defmodule SceneServer.Movement.ReviveRelocationTest do
  @moduledoc """
  只测试：身体闭环 H2 死亡 → 复活回会话出生点（Voxim Docs/Magic.md §6.10），经真实 Scene + Player。

  世界：y = 500 一层地面，出生柱 (40, 558, 40)，入场按同一 `find_spawn` 落到地面上（SessionStart.state = 会话出生点）。
  玩家先按 +x 走 12 帧离开出生点，再把身体置为濒死最后 0.5 s（核心 20 °C、循环与神经为 0，夹具经 `:sys.replace_state`
  写入会话内身体；climate 同法给 20 °C 全局空气，因为本夹具的快照不带属性上下文）。期望（独立依据）：

  - 死亡那一秒下发 BodyState status 2；下一秒复活身体：生命 1 − √(0.15² + 0²) = 0.85 → 85（恍惚只降相干度，不进生命），伤病 = 饥饿 + 虚弱（剩 119 s）
    + 恍惚（剩 39 s）（复活后已推进 1 s）。
  - Relocate.state 的位置 / 速度 / 着地 = SessionStart.state（出生柱不变、世界不变 → 同一落脚点）；
    apply_tick 起从它推进：位置 = 在同一世界从出生点用该 tick 的输入走一步（native `step_characters`）。
  - 非流送：apply_tick = 死亡时模拟 tick + 1；流送：先收到同一 apply_tick 的 Relocate 再收到覆盖出生点的新窗口，
    并且 World（authority）收到 `{:body_death, cid, 脚位}` 与每秒携带 gate/identity 的 `body_coherence`（死亡身体核心 20 °C 神经 0 → 系数 0）。
  """
  use ExUnit.Case, async: false
  Code.require_file("../../../../voxel_region/test/support/world_fixtures.exs", __DIR__)
  Code.require_file("../../../../voxel_region/test/support/magic_world.exs", __DIR__)
  alias VoxelRegion.TestSupport.MagicWorld
  alias SceneServer.Body
  alias SceneServer.Movement.{Scene, Player, CollisionUpdates}
  alias MmoContracts.{Session, Movement, Voxel}

  defmodule Clock do
    def now(ref), do: :atomics.get(ref, 1)
    def schedule(_ref, _pid, _delay), do: :ok
  end

  defmodule Sink do
    def reliable(pid, identity, purpose, message),
      do: send(pid, {:reliable, identity, purpose, message})

    def datagram(pid, identity, message), do: send(pid, {:datagram, identity, message})
    def close(pid, identity, reason), do: send(pid, {:closed, identity, reason})
  end

  # 只测试：挂起真实 NIF 前的构建调用，积分与几何查询仍用生产内核。
  defmodule SlowWindowNative do
    alias SceneServer.Native.VoximMovement, as: Native
    defdelegate new_world(), to: Native
    defdelegate world_stats(world), to: Native
    defdelegate kinematic_dv_bound(world), to: Native
    defdelegate query_bounds(profile, state, impulse, kinematic), to: Native
    defdelegate constrain_travel(previous, next, bounds), to: Native
    defdelegate find_spawn(world, profile, probe, min_y), to: Native
    defdelegate recover_geometry(world, profile, state, bounds, time), to: Native
    defdelegate step_characters(world, profile, characters), to: Native

    def set_chunks(world, operations) do
      if observer = Application.get_env(:scene_server, :slow_window_observer) do
        send(observer, {:window_build_blocked, self()})
        receive do: (:continue_window_build -> :ok)
      end

      Native.set_chunks(world, operations)
    end
  end

  # 只测试：挂起目标 owner 的身体 claim，存储所有权与保存仍调用本测试的真实内存适配器。
  defmodule HeldClaimStore do
    def claim(cid, epoch, opts) do
      send(Keyword.fetch!(opts, :observer), {:claim_blocked, self()})

      receive do
        {:continue_claim, :ok} -> MmoTest.BodyStore.claim(cid, epoch, opts)
        {:continue_claim, :stale_owner} -> {:error, :stale_owner}
      end
    end

    defdelegate save(cid, epoch, snapshot, opts), to: MmoTest.BodyStore
  end

  # 同一进程既是 Scene 的 world_ref（初始快照）也是流送窗口的 authority（`VoxelRegion.World` 的 prepare / canonical_snapshot 调用形状）；
  # 身体消息转给测试进程。
  defmodule Source do
    use MmoTest.WorldAuthorityDouble
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)
    def init(opts), do: {:ok, opts}
    def authority_ref(pid), do: pid

    def canonical_snapshot_and_subscribe(pid, box, subscriber, ref, _include_chunks \\ true),
      do: GenServer.call(pid, {:canonical_snapshot, box, subscriber, ref, true})

    # 本文件的静态地面没有事务，非流送移交的同一零前缀没有后续增量。
    def canonical_deltas_after(_pid, 0), do: []

    def ensure(_state, _level, _region), do: :ok

    def world_call({:subscribe, _}, _, state) do
      snap = %{island_id: "test", active_anchor: {16, 0, 0}, active_step: 1, next_move_at_us: 0}
      {:reply, {:ok, snap}, state}
    end

    def world_call(:routing_info, _, state) do
      island =
        struct(MmoContracts.FloatingIsland,
          envelope: %{shape: :cylinder, radius_m: 120, min_y: 490, max_y: 520}
        )

      {:reply, %{island: island, island_world: self()}, state}
    end

    def world_call({:footing_at, _, _}, _, state),
      do: {:reply, {:ok, %{material: 11, writable: false}}, state}

    def world_call(:hold_windows, _, state), do: {:reply, :ok, Map.put(state, :hold, true)}

    def world_call(:window_contributions, _, state),
      do: {:reply, Map.get(state, :window_contributions, %{}), state}

    def world_call({:window_properties, properties}, _, state),
      do: {:reply, :ok, Map.put(state, :window_properties, properties)}

    def world_call(:release_windows, _, state) do
      for {subscriber, ref, box} <- Map.get(state, :held_windows, []) do
        send(
          subscriber,
          {:canonical_snapshot, ref, SceneServer.Movement.ReviveRelocationTest.snapshot(box)}
        )

        if properties = Map.get(state, :window_properties),
          do: send(subscriber, {:canonical_window_properties, ref, properties, box})
      end

      {:reply, :ok, Map.merge(state, %{hold: false, held_windows: []})}
    end

    def world_call({:canonical_snapshot, box, subscriber, ref, _}, _, %{hold: true} = state) do
      send(state.owner, {:window_held, subscriber, box})

      {:reply, :ok,
       Map.update(state, :held_windows, [{subscriber, ref, box}], &[{subscriber, ref, box} | &1])}
    end

    def world_call({:canonical_snapshot, box, subscriber, ref, _}, _, state) do
      send(
        subscriber,
        {:canonical_snapshot, ref, SceneServer.Movement.ReviveRelocationTest.snapshot(box)}
      )

      {:reply, :ok, state}
    end

    # 只测试世界数据与接纳回执；窗口生命周期仍由真实 Player 和 CollisionStream 维护。
    def handle_info({:simulation_windows, source, boxes, ref}, state) do
      send(source, {:simulation_windows_result, ref, :ok})

      {:noreply,
       Map.update(state, :window_contributions, %{source => boxes}, &Map.put(&1, source, boxes))}
    end

    def handle_info({:body_detach, _cid, player, ref}, state) do
      send(player, {:body_detached, ref})
      send(state.owner, {:body_detach_seen, player})
      {:noreply, state}
    end

    def handle_info(message, state) do
      send(state.owner, {:authority, message})
      {:noreply, state}
    end
  end

  @probe [40.0, 558.0, 40.0]

  def snapshot({{x0, y0, z0}, {x1, y1, z1}} = box) do
    floor =
      for _z <- 0..15,
          cy <- 0..15,
          _x <- 0..15,
          into: <<>>,
          do: <<if(31 * 16 + cy == 500, do: 1, else: 0)>>

    chunks =
      for x <- (x0 * 4)..(x1 * 4 - 1),
          y <- (y0 * 4)..(y1 * 4 - 1),
          z <- (z0 * 4)..(z1 * 4 - 1),
          y == 31 do
        %Voxel.ChunkOccupancy{
          coord: {x, y, z},
          n: 16,
          scale_m: 1.0,
          origin_m: {x * 16.0, y * 16.0, z * 16.0},
          cells: floor
        }
      end

    %Voxel.CanonicalSnapshot{
      content_version: 9,
      transaction_seq: 0,
      l0_min: elem(box, 0),
      l0_max_exclusive: elem(box, 1),
      chunks: chunks,
      regions: for(x <- x0..(x1 - 1), y <- y0..(y1 - 1), z <- z0..(z1 - 1), do: {{x, y, z}, <<>>})
    }
  end

  defp config(radius) do
    path = Path.expand("../../../../../../Voxim/Docs/M0/fixtures/suite.json", __DIR__)

    profile =
      File.read!(path) |> Jason.decode!() |> Map.fetch!("profile") |> Map.put("fixed_hz", 60)

    %{
      "schema" => "voxim-m1-demo-v1",
      "l0_min" => [-1, 7, -1],
      "l0_max_exclusive" => [2, 10, 2],
      "travel_min_m" => [-48.0, 464.0, -48.0],
      "travel_max_exclusive_m" => [112.0, 624.0, 112.0],
      "spawn_probes_m" => [@probe],
      "spawn_min_y_m" => 464.0,
      "profile" => profile,
      "collision_window_radius_tiles" => radius
    }
  end

  defp identity, do: %Session.Identity{session_epoch: 1, scene_id: 1, scene_epoch: 7}

  defp setup_scene(
         radius,
         overrides \\ %{},
         native \\ SceneServer.Native.VoximMovement,
         world \\ nil
       ) do
    clock = :atomics.new(1, signed: true)
    source = world || start_supervised!({Source, %{owner: self()}})
    body_store = start_supervised!({MmoTest.BodyStore, []})

    scene =
      start_supervised!(
        {Scene,
         [
           scene_id: 1,
           scene_epoch: 7,
           world_ref: source,
           config: Map.merge(config(radius), overrides),
           clock: {Clock, clock},
           sink: Sink,
           native: native,
           body_store: {MmoTest.BodyStore, store: body_store},
           world_api: if(world, do: VoxelRegion.World, else: Source)
         ]}
      )

    wait(fn -> Scene.observe(scene).initialized end)
    %{scene: scene, clock: clock, radius: radius, source: source, body_store: body_store}
  end

  defp wait(fun, attempts \\ 4000) do
    if value = fun.(),
      do: value,
      else:
        (
          assert(attempts > 0)
          Process.sleep(1)
          wait(fun, attempts - 1)
        )
  end

  defp tick(ctx, tick) do
    :atomics.put(ctx.clock, 1, div(tick * 1_000_000 + 59, 60))
    send(ctx.scene, :tick)
    wait(fn -> Scene.observe(ctx.scene).tick >= tick end)
  end

  defp frame(seq, axis_x),
    do: %Movement.InputFrame{input_seq: seq, axis_x: axis_x, axis_z: 0, yaw: 0, action_flags: 0}

  defp step(ctx, p, seq, axis_x) do
    Player.input(p, identity(), %Movement.InputBatch{
      identity: identity(),
      frames: [frame(seq, axis_x)]
    })

    tick(ctx, seq + ctx.origin - 1)
    wait(fn -> Player.observe(p).processed_input_seq == seq end)
  end

  # 入场、就绪，按 +x 走 12 帧（模拟 tick = origin + 11）。
  defp walk(ctx) do
    {:ok, p} = Scene.join(ctx.scene, identity(), %{id: 20}, self())
    if ctx.radius == 0, do: wait(fn -> Scene.observe(ctx.scene).queue_length > 0 end)
    tick(ctx, 1)
    assert_receive {:reliable, _, :control, %Session.SessionStart{} = start}, 2000
    # P0 入场即报告身体；它与本例随后触发的死亡、复活报告分别核对。
    assert_receive {:reliable, _, :control,
                    %Session.BodyState{status: 0, life: 100, protein_g: 100.0}},
                   2000

    Player.time_probe(p, identity(), %Session.TimeProbe{request_id: 1, client_send_us: 1})
    %{baseline: {seq, revision}} = :sys.get_state(p)
    Player.ready(p, identity(), seq, revision)
    tick(ctx, 3)
    assert_receive {:reliable, _, :control, %Session.InputStart{origin_tick: origin}}, 2000
    ctx = Map.put(ctx, :origin, origin)
    tick(ctx, origin - 1)
    wait(fn -> Player.observe(p).simulation_tick == origin - 1 end)
    for seq <- 1..12, do: step(ctx, p, seq, 32767)
    assert Player.observe(p).simulation_tick == origin + 11
    {ctx, p, start}
  end

  defp kill(p) do
    :sys.replace_state(p, fn s ->
      %{
        s
        | climate: %{"ambient_kelvin" => 293.15, "climate_zones" => []},
          body: %{Body.new() | core_k: 293.15, status: :dying, lethal_s: 129.5}
      }
    end)

    send(p, :body_tick)
    assert_receive {:reliable, _, :control, %Session.BodyState{status: 2}}, 2000
  end

  defp stepped(start, spawned, axis_x) do
    native = SceneServer.Native.VoximMovement

    world =
      native.set_chunks(
        native.new_world(),
        CollisionUpdates.operations(snapshot({{-1, 7, -1}, {2, 10, 2}}).chunks)
      )

    profile_bytes = Session.Codec.profile_float_bytes()
    <<bytes::binary-size(^profile_bytes), 60::16>> = Session.Codec.encode_profile(start.profile)
    profile = for(<<v::float-64 <- bytes>>, do: v) |> List.to_tuple()
    {x, z} = Movement.Codec.axes(frame(0, axis_x))

    [{20, {pos, vel, grounded, _, _, _, _}, _, _}] =
      native.step_characters(world, profile, [
        {20,
         {spawned.position, spawned.velocity, spawned.grounded, spawned.wall_kick_used,
          spawned.mantle_phase, spawned.mantle_ticks_left, spawned.mantle_target}, {x, z, 0}, 1.0,
         1.0, []}
      ])

    {pos, vel, grounded}
  end

  defp revived(p) do
    send(p, :body_tick)
    assert_receive {:reliable, _, :control, %Session.BodyState{status: 0} = revived}, 2000
    assert revived.life == 85
    assert {"recovery.weakness", 119.0} in Enum.map(revived.injuries, &{&1.tag, &1.remaining_s})
    assert {"nervous.daze", 39.0} in Enum.map(revived.injuries, &{&1.tag, &1.remaining_s})
    assert "nutrition.hunger" in Enum.map(revived.injuries, & &1.tag)
  end

  defp same_spot?(a, b),
    do: {a.position, a.velocity, a.grounded} == {b.position, b.velocity, b.grounded}

  defp prepared_activation() do
    ctx = setup_scene(0, %{"travel_max_exclusive_m" => [80.0, 624.0, 112.0]})

    target_config =
      Map.merge(config(0), %{
        "travel_min_m" => [80.0, 464.0, -48.0],
        "spawn_probes_m" => [[100.0, 558.0, 40.0]]
      })

    target =
      start_supervised!(
        Supervisor.child_spec(
          {Scene,
           [
             scene_id: 2,
             scene_epoch: 7,
             world_ref: ctx.source,
             config: target_config,
             clock: {Clock, ctx.clock},
             sink: Sink,
             body_store: {HeldClaimStore, store: ctx.body_store, observer: self()},
             world_api: Source
           ]},
          id: :activation_target
        )
      )

    wait(fn -> Scene.observe(target).initialized end)
    {:ok, endpoint} = Scene.neighbour_endpoint(target)
    :ok = Scene.connect_neighbour(ctx.scene, endpoint.pid, 0, endpoint)
    {ctx, player, _} = walk(ctx)

    last =
      Enum.reduce_while(13..1_500, nil, fn seq, _ ->
        step(ctx, player, seq, 32767)

        if elem(Player.observe(player).state.position, 0) >= 80.0,
          do: {:halt, seq},
          else: {:cont, nil}
      end)

    assert is_integer(last)
    who = identity()
    assert_receive {:mmo_transfer_request, ^who, ^player, 2}, 2_000
    request = Player.seal_request(player, who)
    assert {:reply, {:ok, cut}} = :gen_server.wait_response(request, 2_000)
    next_identity = %Session.Identity{session_epoch: 2, scene_id: 2, scene_epoch: 7}
    assert {:ok, imported} = Scene.prepare_transfer(target, next_identity, cut, self())
    assert {:ok, _observer} = Scene.detach_transfer(ctx.scene, who, next_identity)
    {%{ctx | scene: target}, imported, next_identity, cut, last}
  end

  @tag :activation_mailbox
  test "claim 阻塞期间合法输入在 timeline 后排队，激活不得先代填这些槽" do
    {ctx, player, who, cut, last} = prepared_activation()
    before = Player.observe(player)
    activating = Task.async(fn -> Player.activate(player, who) end)
    assert_receive {:claim_blocked, ^player}, 2_000

    # Gate 在切点冻结的合法到达戳。跨发送者运输让 timeline 先排入繁忙 owner 邮箱，输入随后送达；
    # timestamp 与 origin 不变，不能把 owner 自身处理延迟误判为输入迟到。
    arrived = div(cut.published_tick * 1_000_000 + 59, 60)
    tick(ctx, cut.published_tick + 6)
    frames = for seq <- (last + 1)..(last + 6), do: frame(seq, -32767)
    Player.input(player, who, %Movement.InputBatch{identity: who, frames: frames}, arrived)
    send(player, {:continue_claim, :ok})
    assert :ok = Task.await(activating, 2_000)
    wait(fn -> Player.observe(player).processed_input_seq == last + 6 end)
    after_activate = Player.observe(player)
    assert after_activate.substitutions == before.substitutions
    assert after_activate.rejected_inputs == before.rejected_inputs
    assert after_activate.pending_inputs == 0
    assert after_activate.active
  end

  @tag :activation_mailbox
  test "重复 activate 共享同一 claim 结果且不重复推进" do
    {_ctx, player, who, _cut, _last} = prepared_activation()
    activating = Task.async(fn -> Player.activate(player, who) end)
    assert_receive {:claim_blocked, ^player}, 2_000
    duplicate = :gen_server.send_request(player, {:activate, who})
    send(player, {:continue_claim, :ok})
    assert :ok = Task.await(activating, 2_000)
    assert {:reply, :ok} = :gen_server.wait_response(duplicate, 2_000)
    before = Player.observe(player)
    assert :ok = Player.activate(player, who)
    assert Player.observe(player).physics_steps == before.physics_steps
    refute_receive {:claim_blocked, ^player}
  end

  @tag :activation_mailbox
  test "claim 期间已排队的 stop 优先于激活切点，原 activate 调用明确结束" do
    {_ctx, player, who, _cut, _last} = prepared_activation()

    activating =
      Task.async(fn ->
        try do
          Player.activate(player, who)
        catch
          :exit, reason -> {:exit, reason}
        end
      end)

    assert_receive {:claim_blocked, ^player}, 2_000
    monitor = Process.monitor(player)
    stopping = :gen_server.send_request(player, :stop)
    send(player, {:continue_claim, :ok})
    assert {:reply, :ok} = :gen_server.wait_response(stopping, 2_000)
    assert {:exit, {:normal, _call}} = Task.await(activating, 2_000)
    assert_receive {:DOWN, ^monitor, :process, ^player, :normal}, 2_000
  end

  @tag :activation_mailbox
  test "claim 已被更高 epoch 取代时不排入激活切点" do
    {_ctx, player, who, _cut, _last} = prepared_activation()
    activating = Task.async(fn -> Player.activate(player, who) end)
    assert_receive {:claim_blocked, ^player}, 2_000
    monitor = Process.monitor(player)
    send(player, {:continue_claim, :stale_owner})
    assert {:error, :stale_owner} = Task.await(activating, 2_000)
    assert_receive {:DOWN, ^monitor, :process, ^player, :normal}, 2_000
  end

  @tag :simulation_windows
  @tag :async_window
  test "慢碰撞构建期间 Player 继续接收输入、积分和 ACK，完成后才发布窗口" do
    on_exit(fn -> Application.delete_env(:scene_server, :slow_window_observer) end)
    {ctx, player, _} = walk(setup_scene(1, %{}, SlowWindowNative))
    :ok = GenServer.call(ctx.source, :hold_windows)

    last =
      Enum.reduce_while(13..1_500, nil, fn seq, _ ->
        step(ctx, player, seq, 32767)

        if elem(Player.observe(player).state.position, 0) > 80.0,
          do: {:halt, seq},
          else: {:cont, nil}
      end)

    assert_receive {:window_held, _, _}, 2_000

    properties = %{
      transaction_seq: 0,
      property_context: %{
        hp_enabled: false,
        digest: <<0::256>>,
        thermal_enabled: false,
        ambient_kelvin: 293.15
      }
    }

    :ok = GenServer.call(ctx.source, {:window_properties, properties})
    Application.put_env(:scene_server, :slow_window_observer, self())
    :ok = GenServer.call(ctx.source, :release_windows)
    wait(fn -> Player.observe(player).collision_queue_length > 0 end)
    tick(ctx, ctx.origin + last)
    assert_receive {:window_build_blocked, builder}, 2_000

    try do
      # 此 call 在旧实现会超时：构建就在 Player 自身回调内，无法处理任何消息。
      before = GenServer.call(player, :observe, 200)
      assert builder != player
      for seq <- (last + 2)..(last + 7), do: step(ctx, player, seq, 32767)
      after_move = Player.observe(player)
      assert elem(after_move.state.position, 0) > elem(before.state.position, 0)
      assert after_move.collision_revision == before.collision_revision
      assert after_move.collision_queue_length > 0
      final_seq = last + 7
      ack_seq = final_seq - rem(ctx.origin + final_seq - 1, 3)
      assert_receive {:datagram, _, %Movement.OwnerAck{processed_input_seq: ^ack_seq}}
      refute_receive {:reliable, _, :voxel, %Voxel.CollisionWindow{}}
      refute_receive {:reliable, _, :voxel, %Voxel.PropertyBatch{}}
    after
      Application.delete_env(:scene_server, :slow_window_observer)
      send(builder, :continue_window_build)
    end

    wait(fn -> Player.observe(player).collision_window_build == :ready end)
    step(ctx, player, last + 8, 32767)
    assert_receive {:reliable, _, :voxel, %Voxel.CollisionWindow{}}, 2_000
    step(ctx, player, last + 9, 32767)

    assert_receive {:reliable, _, :voxel, %Voxel.PropertyBatch{transaction_seq: 0, complete: 1}},
                   2_000

    assert Player.observe(player).collision_queue_length == 0
  end

  @tag :simulation_windows
  test "正常跨窗保留旧窗和请求窗，收到快照仍保留，到模拟 tick 消费后才退休" do
    {ctx, player, _} = walk(setup_scene(1))
    old = {{-1, 7, -1}, {2, 10, 2}}

    # X 越过滞回边界时仅推进越界轴，Y 仍在滞回带内故保持第 7..10 页。
    next = {{0, 7, -1}, {3, 10, 2}}

    contributions = fn ->
      GenServer.call(ctx.source, :window_contributions)
      |> Map.values()
      |> List.flatten()
      |> Enum.sort()
    end

    assert contributions.() == [old]
    assert :ok = GenServer.call(ctx.source, :hold_windows)

    last =
      Enum.reduce_while(13..1_500, nil, fn seq, _ ->
        step(ctx, player, seq, 32767)

        if elem(Player.observe(player).state.position, 0) > 80.0,
          do: {:halt, seq},
          else: {:cont, nil}
      end)

    assert is_integer(last)
    assert_receive {:window_held, _stream, ^next}, 2_000
    assert contributions.() == [old, next]
    assert :ok = GenServer.call(ctx.source, :release_windows)
    wait(fn -> Player.observe(player).collision_queue_length > 0 end)
    assert Player.observe(player).simulation_windows == [old, next]
    assert contributions.() == [old, next]
    wait(fn -> Player.observe(player).collision_window_build == :ready end)
    step(ctx, player, last + 1, 0)
    wait(fn -> contributions.() == [next] end)
    assert Player.observe(player).simulation_windows == [next]
  end

  @tag :simulation_windows
  @tag :simulation_handoff
  test "真实 seal/import 保留已接纳请求，prepared Player 提前安装也不退休未消费的旧域" do
    {ctx, player, target, hit, receipt} = streaming_combat()
    old = {{-1, 7, -1}, {2, 10, 2}}
    next_box = {{0, 7, -1}, {3, 10, 2}}
    [stream] = Map.keys(GenServer.call(ctx.source, :window_contributions))
    :ok = GenServer.call(ctx.source, :hold_windows)
    :sys.suspend(stream)
    next_identity = %Session.Identity{session_epoch: 2, scene_id: 2, scene_epoch: 7}

    {cut, imported} =
      try do
        last =
          Enum.reduce_while(13..1_500, nil, fn seq, _ ->
            step(ctx, player, seq, 32767)

            if elem(Player.observe(player).state.position, 0) >= 80.0,
              do: {:halt, seq},
              else: {:cont, nil}
          end)

        assert is_integer(last)
        who = identity()
        assert_receive {:mmo_transfer_request, ^who, ^player, 2}, 2_000
        sealing = Task.async(fn -> Player.seal(player, who) end)
        assert_receive {:body_detach_seen, ^player}, 2_000
        # 流尚未接纳新请求，不能提前交出声称 window_pending 的 cut。
        assert Task.yield(sealing, 100) == nil
        :sys.suspend(ctx.source)

        try do
          :sys.resume(stream)
          assert {:ok, cut} = Task.await(sealing, 2_000)
          assert cut.window_pending and cut.requested_window == next_box
          assert cut.effect_receipts[hit.key] == receipt
          assert {:ok, imported} = Scene.prepare_transfer(target, next_identity, cut, self())
          assert Player.observe(imported).simulation_windows == [old, next_box]
          saved_body = Player.body_snapshot(imported)
          assert saved_body.effect_receipts[hit.key] == receipt
          assert {:ok, ^receipt} = Player.receive_effect(imported, hit)
          assert Player.body_snapshot(imported) == saved_body
          {cut, imported}
        after
          :sys.resume(ctx.source)
        end
      after
        :sys.resume(stream)
      end

    assert_receive {:window_held, ^stream, ^next_box}, 2_000
    :ok = GenServer.call(ctx.source, :release_windows)
    wait(fn -> Player.observe(imported).collision_queue_length > 0 end)
    wait(fn -> Player.observe(imported).collision_window_build == :ready end)
    tick(%{ctx | scene: target}, cut.published_tick + 1)
    wait(fn -> Player.observe(imported).collision_queue_length == 0 end)
    prepared = Player.observe(imported)
    assert prepared.published_tick > prepared.simulation_tick
    assert prepared.simulation_windows == [old, next_box]
    assert :ok = VoxelRegion.CollisionStream.synchronize(stream)
    assert GenServer.call(ctx.source, :window_contributions)[stream] == [old, next_box]
    assert {:ok, observer} = Scene.detach_transfer(ctx.scene, identity(), next_identity)
    assert :ok = Scene.activate_transfer(target, next_identity, observer)
    wait(fn -> GenServer.call(ctx.source, :window_contributions)[stream] == [next_box] end)
    assert Player.observe(imported).simulation_windows == [next_box]
    assert Map.keys(GenServer.call(ctx.source, :window_contributions)) == [stream]
  end

  @tag :async_window_lifecycle
  test "源 Player 已在构建窗口时 seal/import 运输 marker，目标重建且源退出取消旧 worker" do
    on_exit(fn -> Application.delete_env(:scene_server, :slow_window_observer) end)
    combat = [[-48.0, 464.0, -48.0], [240.0, 624.0, 112.0]]

    ctx =
      setup_scene(
        1,
        %{
          "travel_max_exclusive_m" => [96.0, 624.0, 112.0],
          "test_combat_bounds_m" => combat
        },
        SlowWindowNative
      )

    target_config =
      Map.merge(config(1), %{
        "travel_min_m" => [96.0, 464.0, -48.0],
        "travel_max_exclusive_m" => [240.0, 624.0, 112.0],
        "spawn_probes_m" => [[100.0, 558.0, 40.0]],
        "test_combat_bounds_m" => combat
      })

    target =
      start_supervised!(
        Supervisor.child_spec(
          {Scene,
           [
             scene_id: 2,
             scene_epoch: 7,
             world_ref: ctx.source,
             config: target_config,
             clock: {Clock, ctx.clock},
             sink: Sink,
             body_store: {MmoTest.BodyStore, store: ctx.body_store},
             world_api: Source
           ]},
          id: :building_window_target
        )
      )

    wait(fn -> Scene.observe(target).initialized end)
    {:ok, endpoint} = Scene.neighbour_endpoint(target)
    :ok = Scene.connect_neighbour(ctx.scene, endpoint.pid, 0, endpoint)
    {ctx, player, _} = walk(ctx)
    :ok = GenServer.call(ctx.source, :hold_windows)

    requested_at =
      Enum.reduce_while(13..1_500, nil, fn seq, _ ->
        step(ctx, player, seq, 32767)

        if elem(Player.observe(player).state.position, 0) > 80.0,
          do: {:halt, seq},
          else: {:cont, nil}
      end)

    next_box = {{0, 7, -1}, {3, 10, 2}}
    assert_receive {:window_held, stream, ^next_box}, 2_000
    Application.put_env(:scene_server, :slow_window_observer, self())
    :ok = GenServer.call(ctx.source, :release_windows)
    assert_receive {:window_build_blocked, builder}, 2_000
    assert builder != player
    builder_monitor = Process.monitor(builder)
    assert Player.observe(player).collision_window_build == :building

    # 窗口已送达源 owner、后台 NIF 尚未运行；继续普通输入到真正 Scene 边界。
    last =
      Enum.reduce_while((requested_at + 1)..1_500, nil, fn seq, _ ->
        step(ctx, player, seq, 32767)

        if elem(Player.observe(player).state.position, 0) >= 96.0,
          do: {:halt, seq},
          else: {:cont, nil}
      end)

    assert is_integer(last)
    who = identity()
    assert_receive {:mmo_transfer_request, ^who, ^player, 2}, 2_000
    assert {:ok, cut} = Player.seal(player, who)
    assert cut.window_pending and cut.requested_window == next_box

    assert [{{:marker, :stream_window, snapshot}, _}] =
             :queue.to_list(cut.collision_checkpoint.queue)

    assert {snapshot.l0_min, snapshot.l0_max_exclusive} == next_box
    refute Map.has_key?(cut, :window_build)
    assert Process.alive?(builder)

    next_identity = %Session.Identity{session_epoch: 2, scene_id: 2, scene_epoch: 7}
    assert {:ok, imported} = Scene.prepare_transfer(target, next_identity, cut, self())
    assert Player.observe(imported).collision_window_build in [:building, :ready]
    wait(fn -> Player.observe(imported).collision_window_build == :ready end)
    assert Player.observe(imported).collision_revision == cut.collision_checkpoint.revision
    assert Player.observe(imported).processed_input_seq == last
    assert Player.observe(imported).simulation_windows == [{{-1, 7, -1}, {2, 10, 2}}, next_box]

    # prepared owner 只预安装、不积分；此时不能提前发布窗口或退休旧域。
    tick(%{ctx | scene: target}, cut.published_tick + 1)
    wait(fn -> Player.observe(imported).collision_queue_length == 0 end)
    prepared = Player.observe(imported)
    assert prepared.collision_window_build == :idle

    # observe 暴露已模拟的 R；prepared 的新安装 R 要到激活后才成为运动真值。
    assert prepared.collision_revision == cut.simulation_revision
    assert prepared.simulation_tick == cut.simulation_tick
    refute_receive {:reliable, ^next_identity, :voxel, %Voxel.CollisionWindow{}}

    assert {:ok, observer} = Scene.detach_transfer(ctx.scene, who, next_identity)
    # Scene 通过监督树 shutdown 源 owner；链接的构建任务随该原因退出。
    assert_receive {:DOWN, ^builder_monitor, :process, ^builder, :shutdown}, 2_000
    refute Process.alive?(player)
    assert Process.alive?(stream)
    assert :ok = Scene.activate_transfer(target, next_identity, observer)

    assert_receive {:reliable, ^next_identity, :voxel,
                    %Voxel.CollisionWindow{transaction_seq: 0, collision_revision: revision}},
                   2_000

    assert revision == cut.collision_checkpoint.revision + 1
    wait(fn -> Player.observe(imported).simulation_windows == [next_box] end)
    assert Player.observe(imported).active
    assert Map.keys(GenServer.call(ctx.source, :window_contributions)) == [stream]
  end

  @tag :async_window_lifecycle
  test "正常 Player.stop 在窗口构建未完成时结束所拥有的 worker" do
    on_exit(fn -> Application.delete_env(:scene_server, :slow_window_observer) end)
    {ctx, player, _} = walk(setup_scene(1, %{}, SlowWindowNative))
    :ok = GenServer.call(ctx.source, :hold_windows)

    Enum.reduce_while(13..1_500, nil, fn seq, _ ->
      step(ctx, player, seq, 32767)

      if elem(Player.observe(player).state.position, 0) > 80.0,
        do: {:halt, seq},
        else: {:cont, nil}
    end)

    assert_receive {:window_held, stream, _}, 2_000
    Application.put_env(:scene_server, :slow_window_observer, self())
    :ok = GenServer.call(ctx.source, :release_windows)
    assert_receive {:window_build_blocked, builder}, 2_000
    builder_monitor = Process.monitor(builder)
    player_monitor = Process.monitor(player)
    stream_monitor = Process.monitor(stream)
    assert Player.observe(player).collision_window_build == :building
    assert :ok = Player.stop(player)
    assert_receive {:DOWN, ^player_monitor, :process, ^player, :normal}, 2_000
    assert_receive {:DOWN, ^builder_monitor, :process, ^builder, :killed}, 2_000
    assert_receive {:DOWN, ^stream_monitor, :process, ^stream, :normal}, 2_000
    refute_receive {:reliable, _, :voxel, %Voxel.CollisionWindow{}}
  end

  test "非流送：死亡下发 status 2 与 Relocate（apply_tick = 死亡时模拟 tick + 1，出生点 = SessionStart），该 tick 从出生点推进；下一秒复活身体" do
    {ctx, p, start} = walk(setup_scene(0))
    refute same_spot?(Player.observe(p).state, start.state)
    # Test-only owner fixture: emulate a generation imported from a different node.
    :sys.replace_state(p, &%{&1 | life_generation: 1_000_000_000_000})
    kill(p)
    apply_tick = ctx.origin + 12

    assert_receive {:reliable, _, :voxel,
                    %Voxel.Relocate{apply_tick: ^apply_tick, state: spawned}},
                   2000

    assert same_spot?(spawned, start.state)
    step(ctx, p, 13, 0)

    assert Player.observe(p).state |> then(&{&1.position, &1.velocity, &1.grounded}) ==
             stepped(start, spawned, 0)

    revived(p)
    assert :sys.get_state(p).life_generation == 1_000_000_000_001
  end

  test "流送：死亡请求覆盖出生点的新窗口，Relocate 先于同一 apply_tick 的 CollisionWindow；World 收到死亡脚位与相干度系数" do
    {ctx, p, start} = walk(setup_scene(1))
    dead_at = Player.observe(p).state.position
    refute same_spot?(Player.observe(p).state, start.state)
    key = {start.identity, 11}
    life = :sys.get_state(p).life_generation
    shape = %{pattern: :halo, center: Player.eye_position(dead_at), radius: 1.0}
    send(p, {:volley_origin, key, {shape, 6}, 0})
    assert {^key, _} = :sys.get_state(p).volley_origin
    kill(p)
    assert_receive {:authority, {:volley_dead, 20, ^p, ^key, ^life}}, 2000
    assert :sys.get_state(p).volley_origin == nil
    {x, y, z} = dead_at
    half = start.profile.half_height
    assert_receive {:authority, {:body_death, 20, {^x, feet_y, ^z}}}, 2000
    assert_in_delta feet_y, y - half, 1.0e-12
    gate = self()
    identity = start.identity

    # 上报者带自身 Player PID，World 据此监视并清理施法者缓存（决策稿 §4.2 第 4 条 caster_monitors）。
    assert_receive {:authority, {:body_coherence, 20, ^p, factor, ^gate, ^identity}}, 2000
    assert factor == 0.0

    # 覆盖出生点的窗口异步到达：等它排进 Player 的 FIFO 再推进 tick，窗口在下一个 tick 安装。
    wait(fn ->
      s = :sys.get_state(p)
      s.revive == :window and :queue.len(s.updates.queue) > 0
    end)

    wait(fn -> Player.observe(p).collision_window_build == :ready end)

    # 中性输入须在该 tick 截止前到达；先 tick 再送同 tick 输入只会保留旧 +x，不能证明复活后的中性积分。
    step(ctx, p, 13, 0)

    assert_receive {:reliable, _, :voxel,
                    %Voxel.Relocate{apply_tick: apply_tick, state: spawned}},
                   2000

    assert_receive {:reliable, _, :voxel,
                    %Voxel.CollisionWindow{apply_tick: ^apply_tick, l0_min: {-1, 7, -1}}},
                   2000

    assert apply_tick == ctx.origin + 12
    assert same_spot?(spawned, start.state)

    assert Player.observe(p).state |> then(&{&1.position, &1.velocity, &1.grounded}) ==
             stepped(start, spawned, 0)

    assert :sys.get_state(p).revive == nil
    revived(p)
  end

  @tag :cross_shard_window
  test "流送：普通入场 Player 首次收到跨分片 CollisionWindow（snap_shard != prev）不抛 KeyError，重锚 seq 并随 seal 保留 stream_shard_id" do
    {ctx, p, start} = walk(setup_scene(1))
    st = :sys.get_state(p)
    {_, %{l0_box: box}} = hd(st.window_domains)
    cross_snap = %{snapshot(box) | shard_id: 2, transaction_seq: 42}

    send(p, {:collision_stream, st.stream, st.stream_cursor + 1, {:window, cross_snap}})

    wait(fn ->
      Process.alive?(p) and Player.observe(p).collision_window_build == :ready
    end)

    step(ctx, p, 13, 0)

    assert_receive {:reliable, _, :voxel,
                    %Voxel.CollisionWindow{shard_id: 2, transaction_seq: 42}},
                   2_000

    after_state = :sys.get_state(p)
    assert after_state.stream_shard_id == 2
    assert after_state.queued_seq == 42
    assert after_state.updates.shard_id == 2

    :sys.replace_state(p, &%{&1 | transfer: :requested})
    assert {:ok, cut} = Player.seal(p, start.identity)
    assert cut.stream_shard_id == 2
    assert cut.shard_id == 2
  end

  defp streaming_combat(world \\ nil) do
    combat = [[-48.0, 464.0, -48.0], [240.0, 624.0, 112.0]]

    ctx =
      setup_scene(
        1,
        %{
          "travel_max_exclusive_m" => [80.0, 624.0, 112.0],
          "test_combat_bounds_m" => combat
        },
        SceneServer.Native.VoximMovement,
        world
      )

    target_config =
      Map.merge(config(1), %{
        "travel_min_m" => [80.0, 464.0, -48.0],
        "travel_max_exclusive_m" => [240.0, 624.0, 112.0],
        "spawn_probes_m" => [[100.0, 558.0, 40.0]],
        "test_combat_bounds_m" => combat
      })

    target =
      start_supervised!(
        Supervisor.child_spec(
          {Scene,
           [
             scene_id: 2,
             scene_epoch: 7,
             world_ref: ctx.source,
             config: target_config,
             clock: {Clock, ctx.clock},
             sink: Sink,
             body_store: {MmoTest.BodyStore, store: ctx.body_store},
             world_api: if(world, do: VoxelRegion.World, else: Source)
           ]},
          id: :scope_target_scene
        )
      )

    wait(fn -> Scene.observe(target).initialized end)
    {:ok, endpoint} = Scene.neighbour_endpoint(target)
    :ok = Scene.connect_neighbour(ctx.scene, endpoint.pid, 0, endpoint)
    {ctx, player, _} = walk(ctx)

    # 只测试作用接缝：经真实目标 owner 接纳工具伤害，World 授权/几何不在本例验证范围。
    {:ok, target_context} = Player.hit_context(player)

    hit = %{
      key: {identity(), 11},
      target: target_context,
      request_id: 42,
      part: :torso,
      impact: %{energy_j: 1614.43, impulse_ns: 0.0, contact_kind: :blunt},
      actor: %{
        identity: identity(),
        position: target_context.position,
        cid: 999,
        life_generation: 1
      }
    }

    assert {:ok, receipt} = Player.receive_effect(player, hit)
    {ctx, player, target, hit, receipt}
  end

  test "协调器退出时拒绝着地施法，迟到锚点不恢复失效桥" do
    alias SceneServer.Movement.FloatingIslandBridge, as: Bridge
    {pid, monitor} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}
    bridge = Bridge.attach(floating_island: pid)
    assert {:error, :island_unavailable} = Bridge.footing(bridge, %{}, true)
    assert {:ok, nil} = Bridge.footing(bridge, %{}, false)
    assert {^bridge, :stay} = Bridge.on_anchor_update(bridge, %{}, nil)
    assert Bridge.stream_spec(bridge) == nil
    assert Bridge.wire_msg(identity(), bridge) == nil
  end

  test "同片移交保留受保护岛碰撞，协调器消失时施法不得进入结算" do
    # 主世界在此高度为空，只有叠加的岛面能提供地板。岛服替身同时返回禁止写入。
    c = MagicWorld.setup_world(%{})
    island = start_supervised!({Source, %{owner: self()}})
    Process.register(island, WorldServer.FloatingIsland.Galaxia)
    {ctx, player, target, _, _} = streaming_combat(c.w)
    who = identity()

    Enum.reduce_while(13..1500, nil, fn seq, _ ->
      step(ctx, player, seq, 32767)

      if elem(Player.observe(player).state.position, 0) >= 80.0,
        do: {:halt, seq},
        else: {:cont, nil}
    end)

    assert_receive {:mmo_transfer_request, ^who, ^player, 2}, 2000
    assert {:ok, cut} = Player.seal(player, who)
    bridge = :sys.get_state(player).floating_island
    assert cut.state.grounded == 1

    assert {:ok, %{writable: false}} =
             SceneServer.Movement.FloatingIslandBridge.footing(
               bridge,
               %{feet: cut.state.position},
               true
             )

    Process.unregister(WorldServer.FloatingIsland.Galaxia)
    next = %{who | scene_id: 2, session_epoch: 2}
    assert {:ok, imported} = Scene.prepare_transfer(target, next, cut, self())
    assert {:ok, observer} = Scene.detach_transfer(ctx.scene, who, next)
    assert :ok = Scene.activate_transfer(target, next, observer)

    assert %{owner: ^imported, floating_island: %{island_world: world}} =
             :sys.get_state(cut.stream)

    assert world == island
    {:ok, before} = VoxelRegion.World.send_caster_state(c.w, 20, 0, {self(), next})
    program = Enum.find(c.catalog.presets, &(&1.id == "halo_barrage")).program

    req = %{
      action: 1,
      client_intent_seq: 20,
      request_id: 20,
      logical_scene_id: 2,
      catalog_digest: c.catalog.digest,
      program: program,
      direction: {1.0, 0.0, 0.0},
      micro: {0, 0, 0},
      granularity: 0,
      incarnation: 0,
      owner: {0, 0},
      material: 0
    }

    tag = make_ref()

    Player.cast_spell(
      imported,
      next,
      req,
      %{caster_recipient: {self(), next}, received_us: 1_000_000, clock_node: node()},
      {self(), tag}
    )

    assert_receive {^tag, {:error, :island_unavailable}}, 3000

    assert VoxelRegion.World.simulation_snapshot(c.w, [20], {{0, 7, -1}, {3, 10, 2}}).structures ==
             %{}

    assert {:ok, after_cast} = VoxelRegion.World.caster_state(c.w, 20)
    assert after_cast.energy_j == before.energy_j
  end

  test "战斗留场向权威撤阵，迟到的登记也立即撤销，重接不恢复" do
    {ctx, p, _, _, _} = streaming_combat()
    who = identity()
    key = {who, 11}
    life = :sys.get_state(p).life_generation

    shape = %{
      pattern: :halo,
      center: Player.eye_position(Player.observe(p).state.position),
      radius: 1.0
    }

    send(p, {:volley_origin, key, {shape, 6}, 0})
    assert {^key, _} = :sys.get_state(p).volley_origin
    assert {:ok, :lingering, _} = Scene.disconnect(ctx.scene, who)
    assert :sys.get_state(p).volley_origin == nil
    assert_receive {:authority, {:volley_disconnected, 20, ^p, ^key, ^life}}
    late = {who, 12}
    send(p, {:volley_origin, late, {shape, 6}, 0})
    assert_receive {:authority, {:volley_disconnected, 20, ^p, ^late, ^life}}
    fresh = %{who | session_epoch: 4}
    assert {:ok, ^p} = Scene.reattach_linger(ctx.scene, {20, fresh}, self())
    assert :sys.get_state(p).volley_origin == nil
  end

  test "同流预备方退出后封口源恢复窗口、接纳冲量并重发基线", _ do
    {ctx, player, target, hit, _} = streaming_combat()
    who = identity()
    :ok = GenServer.call(ctx.source, :hold_windows)

    last =
      Enum.reduce_while(13..1500, nil, fn seq, _ ->
        step(ctx, player, seq, 32767)

        if elem(Player.observe(player).state.position, 0) >= 80.0,
          do: {:halt, seq},
          else: {:cont, nil}
      end)

    assert is_integer(last)
    assert_receive {:mmo_transfer_request, ^who, ^player, 2}
    assert {:ok, cut} = Player.seal(player, who)
    next = %{who | scene_id: 2, session_epoch: 2}
    assert {:ok, imported} = Scene.prepare_transfer(target, next, cut, self())
    assert :ok = Scene.leave(target, next)
    refute Process.alive?(imported)
    assert {:ok, :lingering, _} = Scene.disconnect(ctx.scene, who)
    assert Process.alive?(cut.stream)
    assert :sys.get_state(cut.stream).owner == player
    fresh = %{who | session_epoch: 3}
    assert {:ok, ^player} = Scene.reattach_linger(ctx.scene, {20, fresh}, self())
    {:ok, current} = Player.hit_context(player)
    push = %{hit | key: {who, 12}, target: current, impact: %{hit.impact | impulse_ns: 10.0}}
    task = Task.async(fn -> Player.receive_effect(player, push) end)
    wait(fn -> Player.observe(player).pending_impulses == 1 end)
    tick(ctx, cut.published_tick + 3)
    assert {:ok, receipt} = Task.await(task, 2000)
    assert receipt.apply_tick == cut.published_tick + 1
    assert receipt.body.life == 64
    assert Player.observe(player).pending_impulses == 0
    :ok = GenServer.call(ctx.source, :release_windows)
    wait(fn -> Player.observe(player).collision_window_build == :ready end)
    tick(ctx, cut.published_tick + 4)
    assert_receive {:reliable, ^fresh, :control, %Session.SessionStart{}}

    assert_receive {:reliable, ^fresh, :control,
                    %Session.ToolState{source_id: 0, target_id: 20, life: 64}}

    assert {:ok, ^receipt} = Player.receive_effect(player, push)
  end

  test "断开清旧输入与追踪 waiter，换代拒绝回投并重发腿伤倍率" do
    {ctx, p, _, hit, _} = streaming_combat()
    who = identity()
    assert {:ok, _} = Player.receive_effect(p, %{hit | key: {who, 15}, part: :legs})
    step(ctx, p, 13, 0)
    factor = Player.observe(p).movement_factor
    assert factor < 1
    req = %{action: 1, client_intent_seq: 20, request_id: 20}
    ingress = %{caster_recipient: {self(), who}, received_us: 1_000_000, clock_node: node()}
    tag = make_ref()
    Player.cast_spell(p, who, req, ingress, {self(), tag})

    assert_receive {:authority,
                    {:player_spell_request, ref, from, {:prepare_cast, key, actor, ^req, _}}}

    late =
      {:track_checked, ref,
       {:prepare_cast, key, Map.put(actor, :track_admission, :ok), req, from}}

    Player.input(p, who, %Movement.InputBatch{identity: who, frames: [frame(14, 32767)]})
    assert Player.observe(p).pending_inputs > 0
    assert {:ok, :lingering, _} = Scene.disconnect(ctx.scene, who)
    assert_receive {^tag, {:error, :cast_cancelled}}
    send(p, late)
    assert %{pending_inputs: 0, pending_spell_requests: 0} = Player.observe(p)
    fresh = %{who | session_epoch: 4}
    assert {:ok, ^p} = Scene.reattach_linger(ctx.scene, {20, fresh}, self())
    send(p, late)
    wait(fn -> Player.observe(p).collision_window_build == :ready end)
    tick(ctx, ctx.origin + 14)
    assert_receive {:reliable, ^fresh, :control, %Session.SessionStart{} = baseline}

    assert_receive {:reliable, ^fresh, :voxel,
                    %Movement.SpeedScale{factor: ^factor, input_limit: 1.0, apply_tick: apply}}

    assert apply > baseline.server_tick
    refute_received {:authority, {:player_spell_request, ^ref, _, _}}
  end
end
