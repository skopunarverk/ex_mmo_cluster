for file <- ~w(world_fixtures world_clock blueprint_fixture movable_fixture) do
  Code.require_file("../../../../voxel_region/test/support/#{file}.exs", __DIR__)
end

defmodule SceneServer.Movement.TransferTailTest do
  @moduledoc """
  只测试：无 stream 移交时，canonical 副本已退休 cut 之后的历史（m2a §6.3）。时钟、canonical 来源与身体持久化用本例独占替身；
  Scene、Player 与碰撞 NIF 为真实模块，cut 经真实移动与 `Player.seal` 产生。
  可动件用例额外使用真实 World、文件日志和 canonical 订阅，移交前后只有角色存档、时钟及底图用替身。
  """
  use ExUnit.Case, async: false
  alias MmoContracts.{Movement, Session, Voxel}
  alias SceneServer.Movement.{Player, Scene}

  defmodule Clock do
    def now(ref), do: :atomics.get(ref, 1)
    def schedule(_, _, _), do: :ok
  end

  defmodule Source do
    @moduledoc "只测试：固定快照；cut 之后的增量已被退休（同 `Replica.canonical_deltas_after/2` 的显式拒绝）。"
    use GenServer
    def start_link(snapshot), do: GenServer.start_link(__MODULE__, snapshot)
    def authority_ref(_), do: nil
    def init(snapshot), do: {:ok, snapshot}

    def canonical_snapshot_and_subscribe(pid, _, subscriber, ref, _),
      do: GenServer.call(pid, {:snapshot, subscriber, ref})

    def canonical_deltas_after(pid, seq), do: GenServer.call(pid, {:deltas_after, seq})

    def handle_call({:snapshot, subscriber, ref}, _, snapshot) do
      send(subscriber, {:canonical_snapshot, ref, snapshot})
      {:reply, :ok, snapshot}
    end

    def handle_call({:deltas_after, _seq}, _, %{transaction_seq: 1} = snapshot),
      do: {:reply, [], snapshot}

    def handle_call({:deltas_after, _seq}, _, snapshot),
      do: {:reply, {:error, :before_replica_snapshot}, snapshot}
  end

  setup tags do
    profile =
      Path.expand("../../../../../../Voxim/Docs/M0/fixtures/suite.json", __DIR__)
      |> File.read!()
      |> Jason.decode!()
      |> Map.fetch!("profile")
      |> Map.put("fixed_hz", 60)

    base = %{
      "combat_bounds_m" => [[-30, -30, -30], [30, 30, 30]],
      "schema" => "voxim-m1-demo-v1",
      "l0_min" => [-1, -1, -1],
      "l0_max_exclusive" => [1, 1, 1],
      "spawn_min_y_m" => -20.0,
      "profile" => profile
    }

    snapshot = %Voxel.CanonicalSnapshot{
      content_version: 9,
      transaction_seq: if(tags[:combat], do: 1, else: 0),
      l0_min: {-1, -1, -1},
      l0_max_exclusive: {1, 1, 1},
      chunks:
        for(
          x <- 0..1,
          do: %Voxel.ChunkOccupancy{
            coord: {x, 0, 0},
            n: 16,
            scale_m: 1.0,
            origin_m: {x * 16.0, 0.0, 0.0},
            cells:
              for(
                _z <- 0..15,
                y <- 0..15,
                _x <- 0..15,
                into: <<>>,
                do: <<if(y == 0, do: 1, else: 0)>>
              )
          }
        ),
      regions: for(x <- -1..0, y <- -1..0, z <- -1..0, do: {{x, y, z}, <<>>})
    }

    clock = :atomics.new(1, signed: true)

    door =
      if tags[:movable] do
        c = VoxelRegion.TestSupport.Movable.door(tags)

        {:ok, _} =
          VoxelRegion.World.apply_edits(c.w, for(x <- 0..12, z <- 0..5, do: {{x, 0, z}, 11}))

        {:ok, _} = VoxelRegion.World.claim_units(c.w, c.actor, :character, [{0, 0}])
        :ok = VoxelRegion.World.compact(c.w)
        c
      end

    source = if door, do: door.w, else: start_supervised!({Source, snapshot})
    store = start_supervised!({MmoTest.BodyStore, []})

    # 两个相邻 Scene 以 x = 3 m 为界；源 Scene 只在界内出生。
    [scene, other] =
      for {id, travel_min, travel_max, spawn} <- [
            {1, [-30.0, -30.0, -30.0], [3.0, 30.0, 30.0], [2.0, 10.0, 2.0]},
            {2, [3.0, -30.0, -30.0], [30.0, 30.0, 30.0], [5.0, 10.0, 2.0]}
          ] do
        config =
          Map.merge(base, %{
            "travel_min_m" => travel_min,
            "travel_max_exclusive_m" => travel_max,
            "spawn_probes_m" => [spawn]
          })

        start_supervised!(
          Supervisor.child_spec(
            {Scene,
             [
               scene_id: id,
               scene_epoch: 7,
               world_ref: source,
               world_api: if(door, do: VoxelRegion.World, else: Source),
               config: config,
               clock: {Clock, clock},
               body_store: {MmoTest.BodyStore, store: store}
             ]},
            id: {:scene, id}
          )
        )
      end

    for s <- [scene, other], do: await(fn -> Scene.observe(s).initialized end)
    {:ok, endpoint} = Scene.neighbour_endpoint(other)
    :ok = Scene.connect_neighbour(scene, endpoint.pid, 0, endpoint)
    %{scene: scene, other: other, clock: clock, door: door}
  end

  test "无 stream 移交遇到已退休的增量历史：目标 Scene 显式拒绝、不建 Player、自身照常运行", ctx do
    {who, player} = crossing(ctx, false)
    assert {:ok, cut} = Player.seal(player, who)
    assert cut.stream == nil

    next = %Session.Identity{session_epoch: 2, scene_id: 2, scene_epoch: 7}

    assert {:error, :before_replica_snapshot} =
             Scene.prepare_transfer(ctx.other, next, cut, self())

    assert Process.alive?(ctx.other)
    assert Scene.observe(ctx.other).characters == []
  end

  defp tick(ctx) do
    target = Scene.observe(ctx.scene).tick + 1
    :atomics.put(ctx.clock, 1, div(target * 1_000_000 + 59, 60))
    send(ctx.scene, :tick)
    await(fn -> Scene.observe(ctx.scene).tick == target end)
  end

  defp await(predicate, attempts \\ 1000) do
    if predicate.() do
      :ok
    else
      assert attempts > 0
      Process.sleep(1)
      await(predicate, attempts - 1)
    end
  end

  defp crossing(ctx, combat) do
    who = %Session.Identity{session_epoch: 1, scene_id: 1, scene_epoch: 7}
    profile = %{MmoContracts.Relation.blank() | name: "移交玩家"}

    {:ok, player} =
      Scene.join(ctx.scene, who, %{id: 10, kind: "player", profile: profile}, self())

    await(fn -> Scene.observe(ctx.scene).queue_length > 0 end)
    tick(ctx)
    assert_receive {:mmo_reliable, ^who, 1, %Session.SessionStart{} = start}, 2000
    Player.time_probe(player, who, %Session.TimeProbe{request_id: 1, client_send_us: 0})
    Player.ready(player, who, start.baseline_transaction_seq, start.collision_revision)
    Player.observe(player)
    tick(ctx)
    info = Player.observe(player)
    for _ <- (Scene.observe(ctx.scene).tick + 1)..(info.origin_tick - 1), do: tick(ctx)

    if combat do
      {:ok, target} = Player.hit_context(player)

      actor = %{
        cid: 99,
        identity: %{who | session_epoch: 55},
        position: target.position,
        life_generation: 1
      }

      hit = %{
        key: {actor.identity, 1},
        actor: actor,
        target: target,
        request_id: 1,
        part: :torso,
        impact: %{energy_j: 400.0, impulse_ns: 0.0, contact_kind: :blunt}
      }

      assert {:ok, _} = Player.receive_effect(player, hit)
    end

    frames =
      for seq <- 1..60,
          do: %Movement.InputFrame{
            input_seq: seq,
            axis_x: 32767,
            axis_z: 0,
            yaw: 0,
            action_flags: 0
          }

    for batch <- Enum.chunk_every(frames, 6),
        do: Player.input(player, who, %Movement.InputBatch{identity: who, frames: batch})

    Player.observe(player)

    Enum.reduce_while(1..60, :ok, fn _, _ ->
      tick(ctx)

      if combat == :request_tick and :sys.get_state(player).transfer == :requested,
        do: {:halt, :ok},
        else: {:cont, :ok}
    end)

    assert_receive {:mmo_transfer_request, ^who, ^player, 2}, 2000
    {who, player}
  end

  for phase <- [:requested, :sealed, :prepared, :committed] do
    @tag combat: true
    test "移交 #{phase} 断开仅唯一身体持有存档与碰撞时间线", ctx do
      check_disconnect(ctx, unquote(phase))
    end
  end

  defp check_disconnect(ctx, phase) do
    {old, player} = crossing(ctx, true)
    fresh = %{old | scene_id: 2, session_epoch: 2}
    cut = if phase != :requested, do: elem(Player.seal(player, old), 1)

    prepared =
      if phase in [:prepared, :committed] do
        assert {:ok, target} = Scene.prepare_transfer(ctx.other, fresh, cut, self())
        target
      end

    {scene, who, owner, other} =
      if phase == :committed do
        assert {:ok, observer} = Scene.detach_transfer(ctx.scene, old, fresh)
        assert :ok = Scene.activate_transfer(ctx.other, fresh, observer)
        {ctx.other, fresh, prepared, ctx.scene}
      else
        if prepared, do: Scene.leave(ctx.other, fresh)
        {ctx.scene, old, player, ctx.other}
      end

    assert {:ok, :lingering, _} = Scene.disconnect(scene, who)
    assert Scene.observe(other).characters == []
    assert {:ok, %{id: 10}} = Player.hit_context(owner)

    assert %{body_owned: true, transfer: nil, gate: nil, updates: %{world: world}} =
             :sys.get_state(owner)

    refute is_nil(world)
    assert :sys.get_state(owner).slots == nil
    before_tick = Player.observe(owner).simulation_tick
    for _ <- Scene.observe(scene).tick..before_tick, do: tick(%{ctx | scene: scene})
    assert Player.observe(owner).simulation_tick > before_tick
  end

  @tag combat: true
  test "移交提交后首拍前断开，留场身体仍按中性输入推进", ctx do
    {old, player} = crossing(ctx, :request_tick)
    assert {:ok, cut} = Player.seal(player, old)
    assert cut.simulation_tick == cut.published_tick
    for _ <- 1..cut.published_tick, do: send(ctx.other, :tick)
    assert Scene.observe(ctx.other).tick == cut.published_tick
    fresh = %{old | scene_id: 2, session_epoch: 2}
    assert {:ok, target} = Scene.prepare_transfer(ctx.other, fresh, cut, self())
    assert {:ok, observer} = Scene.detach_transfer(ctx.scene, old, fresh)
    assert :ok = Scene.activate_transfer(ctx.other, fresh, observer)
    assert {:ok, :lingering, _} = Scene.disconnect(ctx.other, fresh)
    tick(%{ctx | scene: ctx.other})
    assert Player.observe(target).simulation_tick == cut.published_tick + 1
    assert {:ok, %{id: 10}} = Player.hit_context(target)
  end

  @tag movable: true
  test "固定窗封口后的改锁、起步和落定补尾按同一窗口交付", ctx do
    assert_movable_tail(ctx, false)
  end

  @tag movable: true
  test "目标首拍前激活不重发旧门态，首拍消费尾段后再发全量", ctx do
    assert_movable_tail(ctx, true)
  end

  @tag movable: true
  test "窗外滑门补尾起步、实时落定，移交与正常时间线的碰撞表和修订一致", ctx do
    alias VoxelRegion.{World, Prefab, TestSupport}
    alias SceneServer.Movement.CollisionUpdates
    alias SceneServer.Native.VoximMovement

    c = ctx.door
    # 独立订阅远窗，确保该笔既有运动碰撞也有真实的窗外 chunk 后像。
    far = {{1, 0, 0}, {2, 1, 1}}
    :ok = World.canonical_snapshot_and_subscribe(c.w, far, self(), :far, true)
    assert_receive {:canonical_snapshot, :far, _}, 5000

    {:ok, leaf} =
      World.publish_prefab(
        c.w,
        c.actor,
        Prefab.encode(%{cells: [{{0, 0, 0}, 11}], children: []}),
        "slider"
      )

    joint = %{
      kind: :linear,
      delta_micro: {8, 0, 0},
      child_slot: 1,
      trigger_mode: :manual,
      group_id: 0,
      label: "",
      duration_ms: 500
    }

    bytes =
      Prefab.encode(%{
        cells: [{{-1, 0, 0}, 11}],
        children: [%{slot: 1, definition_id: leaf, anchor: {0, 0, 0}, orientation: 0}],
        movable_joints: [joint]
      })

    {:ok, id} = World.publish_prefab(c.w, c.actor, bytes, "outside")
    {:ok, birth} = World.place_prefab(c.w, id, {640, 8, 8}, 0)
    GenServer.call(c.actor.player, {:position, {80.5, 1.5, 1.5}, {80.5, 2.0, 1.5}})
    await(fn -> Scene.observe(ctx.scene).queue_length > 0 end)
    tick(ctx)
    {old, player} = crossing(ctx, false)
    {:ok, cut} = Player.seal(player, old)
    fresh = %{old | scene_id: 2, session_epoch: 2}

    {:ok, start} =
      World.movable_part_intent(c.w, c.actor, %{
        parent_id: {birth, 0},
        child_slot: 1,
        request_id: 1,
        client_intent_seq: 1,
        action: 1,
        param: 0
      })

    assert start == cut.transaction_seq + 1

    assert_receive {:canonical_delta,
                    %{
                      transaction_seq: ^start,
                      chunks: [_ | _],
                      solid_ops: [%{op: :set, seq: ^start, n: 0, vel_mps: vel}]
                    } = far_set}

    assert vel == {2.0, 0.0, 0.0}
    history = World.canonical_deltas_after(c.w, cut.transaction_seq)
    [far_tail] = World.window_tail(history, far)
    assert far_tail.solid_ops == far_set.solid_ops
    assert far_tail.chunks == far_set.chunks
    await(fn -> Scene.observe(ctx.other).queue_length >= 2 end)
    for _ <- 1..cut.published_tick, do: send(ctx.other, :tick)
    assert Scene.observe(ctx.other).tick == cut.published_tick
    assert {:ok, target} = Scene.prepare_transfer(ctx.other, fresh, cut, self())
    assert {:ok, observer} = Scene.detach_transfer(ctx.scene, old, fresh)
    :ok = Scene.activate_transfer(ctx.other, fresh, observer)
    tick(%{ctx | scene: ctx.other})
    Player.observe(target)
    TestSupport.WorldClock.advance(c.clock, 500)
    # 同时到期的热步也会提交，以同一碰撞身份的实际撤除序号为准。
    assert_receive {:canonical_delta,
                    %{transaction_seq: last, solid_ops: [%{op: :remove, seq: ^start, n: 0}]}}

    await(fn -> Scene.observe(ctx.other).queue_length >= last - start end)
    tick(%{ctx | scene: ctx.other})
    Player.observe(target)
    live = :sys.get_state(ctx.other).updates
    moved = :sys.get_state(target).updates

    for u <- [live, moved] do
      assert u.transaction_seq == last
      assert CollisionUpdates.solids(u) == %{}
      assert CollisionUpdates.solid_casters_at(u, u.revision) == %{}
      assert u.revision == live.revision
      assert VoximMovement.kinematic_dv_bound(u.world) == 0.0
    end
  end

  defp assert_movable_tail(ctx, early) do
    alias VoxelRegion.World
    {old, player} = crossing(ctx, false)
    assert {:ok, cut} = Player.seal(player, old)
    assert is_nil(cut.stream)
    fresh = %{old | scene_id: 2, session_epoch: 2}
    c = ctx.door
    key = {{c.b, 0}, 1}

    action = fn i, a, p ->
      World.movable_part_intent(c.w, c.actor, %{
        request_id: i,
        client_intent_seq: i,
        parent_id: {c.b, 0},
        child_slot: 1,
        action: a,
        param: p
      })
    end

    assert {:ok, lock} = action.(1, 3, 3)
    assert lock == cut.transaction_seq + 1
    assert {:ok, start} = action.(2, 1, 0)
    VoxelRegion.TestSupport.WorldClock.advance(c.clock, 250)
    last = World.seq(c.w)
    assert last == start + 1
    # 同一发布区间不能把别处的关节投给不相交的目标窗。
    history = World.canonical_deltas_after(c.w, cut.transaction_seq)
    outside = World.window_tail(history, {{2, 0, 0}, {3, 1, 1}})
    assert length(outside) == 3

    assert Enum.all?(outside, fn d ->
             d.chunks == [] and d.solid_ops == [] and d.solid_casters == %{} and
               not Map.has_key?(d.transaction, :movable_sync) and
               not Map.has_key?(d.transaction, :movable_windows) and
               not Map.has_key?(d.transaction, :collision_windows)
           end)

    await(fn -> Scene.observe(ctx.other).queue_length >= 3 end)
    for _ <- 1..cut.published_tick, do: send(ctx.other, :tick)
    assert Scene.observe(ctx.other).tick == cut.published_tick
    assert {:ok, target} = Scene.prepare_transfer(ctx.other, fresh, cut, self())

    unless early do
      tick(%{ctx | scene: ctx.other})
      Player.observe(target)
    end

    assert {:ok, observer} = Scene.detach_transfer(ctx.scene, old, fresh)
    assert :ok = Scene.activate_transfer(ctx.other, fresh, observer)

    if early do
      refute_received {:mmo_reliable, ^fresh, 2,
                       %Voxel.MovablePartSync{full_replace: 1, locks: []}}

      tick(%{ctx | scene: ctx.other})
      Player.observe(target)
    end

    frames =
      for _ <- 1..4 do
        assert_receive {:mmo_reliable, ^fresh, 2, %Voxel.MovablePartSync{} = msg}
        msg
      end

    assert [
             %{full_replace: 0, locks: [%{key: ^key, lock_mode: 3, flags: 0}], transitions: []},
             %{full_replace: 0, transitions: [%{key: ^key, phase: 1, start_seq: ^start}]},
             %{full_replace: 0, transitions: [%{key: ^key, phase: 2, end_seq: ^last}]},
             %{full_replace: 1, locks: [%{key: ^key, lock_mode: 3, flags: 4}], transitions: []}
           ] = frames

    assert :sys.get_state(target).queued_seq == last
  end
end
