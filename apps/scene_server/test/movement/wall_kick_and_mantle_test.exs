defmodule SceneServer.Movement.WallKickAndMantleTest do
  @moduledoc """
  分类：Test-only（单次蹬墙跳 + 摸沿翻越 Hello 62 真实模块集成测试，Testing.md §2.2）。
  真实生产 `VoximMovement` Rustler NIF + `Player` + `Replication` + `CollisionUpdates` + `Movement.Codec`：
  1. 4.0 m 院墙：一跳摸不到沿 → 顶点附近单次蹬墙跳（`wall_kick_used=1`）→ 按住 `ACTION_JUMP_HOLD` 摸沿翻越
     （`mantle_phase` 经 `1 -> 2 -> 0`），且真实 `OwnerAck`（134 B）与 `Snapshot`（119 B 记录）完整携带并编码往返。
  2. 5.0 m 城墙：一跳 + 单次蹬墙 + 持续按住 `ACTION_JUMP_HOLD` 严格达不到顶沿，不触发翻越并自然落回地面。
  3. 西院池 `+2.0 m` 驳岸：深水中仅按住前进 + `ACTION_JUMP_HOLD` 经 `Rise -> Step` 摸沿翻上岸顶。
  4. 翻越途中落脚块被挖空（真实 `CanonicalDelta` 更新碰撞版本）：安全打断翻越并清零状态，下落不悬空不卡死。
  """
  use ExUnit.Case, async: false
  @moduletag :t0
  import Bitwise

  alias MmoContracts.{Movement, Session}
  alias MmoContracts.Voxel.{CanonicalDelta, CanonicalSnapshot, ChunkOccupancy}
  alias SceneServer.Movement.{CollisionUpdates, InputSlots, Player, Replication}
  alias SceneServer.Native.VoximMovement, as: Physics

  @profile_tuple {
    0.35,
    0.9,
    8.0,
    20.48,
    20.0,
    15.0,
    8.0,
    2.0,
    0.35,
    9.8,
    7.0,
    1.0,
    0.2,
    0.01,
    0.7812980937412168,
    74.4,
    0.6,
    0.0058,
    60.0
  }

  @profile_struct %Session.Profile{
    radius: 0.35,
    half_height: 0.9,
    speed: 8.0,
    acceleration: 20.48,
    braking: 20.0,
    air_braking: 15.0,
    friction: 8.0,
    braking_friction_factor: 2.0,
    air_control: 0.35,
    gravity: 9.8,
    jump_speed: 7.0,
    step_height: 1.0,
    snap_distance: 0.2,
    skin: 0.01,
    slope_radians: 0.7812980937412168,
    mass_kg: 74.4,
    ground_slide_friction: 0.6,
    air_drag_coeff: 0.0058,
    max_speed_mps: 60.0,
    fixed_hz: 60
  }

  defmodule FixedClock do
    def now(_), do: 200_000
  end

  defmodule Sink do
    def reliable(pid, identity, purpose, event),
      do: send(pid, {:reliable, identity, purpose, event})

    def datagram(pid, identity, event), do: send(pid, {:datagram, identity, event})
  end

  setup do
    store = start_supervised!({MmoTest.BodyStore, []})
    %{body_store: {MmoTest.BodyStore, store: store}}
  end

  defp identity(epoch),
    do: %Session.Identity{session_epoch: epoch, scene_id: 1, scene_epoch: 1}

  defp wall_chunk(wall_height_m) do
    cells =
      for _z <- 0..15, y <- 0..15, x <- 0..15, into: <<>> do
        code =
          cond do
            y == 0 -> 1
            x in 8..11 and y in 1..wall_height_m -> 1
            true -> 0
          end

        <<code::8>>
      end

    %ChunkOccupancy{
      coord: {0, 0, 0},
      n: 16,
      scale_m: 1.0,
      origin_m: {0.0, 0.0, 0.0},
      cells: cells
    }
  end

  defp pool_with_bank_chunk(bank_top_y) do
    cells =
      for _z <- 0..15, y <- 0..15, x <- 0..15, into: <<>> do
        code =
          cond do
            y == 0 -> 1
            x < 8 and y in 1..3 -> 136
            x >= 8 and y >= 1 and y < bank_top_y -> 1
            true -> 0
          end

        <<code::8>>
      end

    %ChunkOccupancy{
      coord: {0, 0, 0},
      n: 16,
      scale_m: 1.0,
      origin_m: {0.0, 0.0, 0.0},
      cells: cells
    }
  end

  defp build_player(body_store, chunks, cid, position, grounded, opts \\ []) do
    id = Keyword.get(opts, :identity, identity(1))
    replication = Keyword.get(opts, :replication, self())

    snapshot = %CanonicalSnapshot{
      content_version: 1,
      transaction_seq: 0,
      l0_min: {0, 0, 0},
      l0_max_exclusive: {1, 1, 1},
      chunks: chunks,
      regions: []
    }

    updates = CollisionUpdates.new(Physics) |> CollisionUpdates.initialize(snapshot)
    domain = {{-100.0, -100.0, -100.0}, {100.0, 100.0, 100.0}}

    config = %{
      streaming_radius: 0,
      bounds: domain,
      travel: domain,
      authority: domain,
      neighbours: [],
      combat_scope: domain,
      profile: @profile_struct,
      profile_tuple: @profile_tuple,
      spawn_min_y: -50.0
    }

    {:ok, state} =
      Player.init(
        id: cid,
        body_store: body_store,
        epoch: 1,
        kind: 0,
        identity: id,
        scene: self(),
        gate: self(),
        replication: replication,
        scene_id: 1,
        scene_epoch: 1,
        sink: Sink,
        clock: {FixedClock, nil},
        time_origin: 0,
        time_mono_origin: 0,
        mono_origin: 0,
        updates: updates,
        config: config,
        content_version: 1,
        probe: {3.0, 4.0, 3.0}
      )

    %{
      state
      | state: %Session.State{
          position: position,
          velocity: Keyword.get(opts, :velocity, {0.0, 0.0, 0.0}),
          grounded: grounded,
          yaw: 0
        },
        origin: 1,
        tick: 0,
        simulation_tick: 0,
        simulation_revision: 1,
        baseline: {0, 1},
        ready: true,
        clock_ready: true,
        slots: InputSlots.new(id, 1),
        climate: %{"ambient_kelvin" => 293.15, "climate_zones" => []}
    }
  end

  defp step_one(state, tick, {ax, az, flags}) do
    frame = %Movement.InputFrame{
      input_seq: tick,
      axis_x: ax,
      axis_z: az,
      yaw: 0,
      action_flags: flags
    }

    arrived = div((tick - 1) * 1_000_000, 60)

    {:noreply, acc} =
      Player.handle_cast(
        {:input, state.identity, %Movement.InputBatch{identity: state.identity, frames: [frame]},
         arrived},
        state
      )

    {:noreply, acc} =
      Player.handle_info(
        {:timeline, tick, acc.updates.transaction_seq, acc.updates.revision, [], []},
        acc
      )

    acc
  end

  defp publish_chunk_edit(state, tick, seq, revision, chunk, {ax, az, flags}) do
    frame = %Movement.InputFrame{
      input_seq: tick,
      axis_x: ax,
      axis_z: az,
      yaw: 0,
      action_flags: flags
    }

    arrived = div((tick - 1) * 1_000_000, 60)

    {:noreply, acc} =
      Player.handle_cast(
        {:input, state.identity, %Movement.InputBatch{identity: state.identity, frames: [frame]},
         arrived},
        state
      )

    op = {:set, chunk.coord, chunk.n, chunk.scale_m, chunk.origin_m, chunk.cells}
    world = Physics.set_chunks(acc.updates.world, [op])
    delta = %CanonicalDelta{transaction_seq: seq, transaction: %{seq: seq}, chunks: [chunk]}
    event = {<<>>, seq, revision, [chunk], delta}

    {:noreply, next} =
      Player.handle_info(
        {:timeline, tick, seq, revision, [{tick, revision, world}], [event]},
        acc
      )

    next
  end

  defp drain_datagrams(acc \\ []) do
    receive do
      {:datagram, id, msg} -> drain_datagrams([{id, msg} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp wait_for_snapshot(observer_id, tick, timeout_ms \\ 500) do
    receive do
      {:datagram, ^observer_id, %Movement.Snapshot{server_tick: ^tick} = snap} ->
        snap
    after
      timeout_ms -> nil
    end
  end

  test "4.0 m 院墙：无蹬墙摸不到沿；一跳+单次蹬墙+摸沿稳翻墙顶，且 OwnerAck 与 Snapshot 携带状态并线编解码往返",
       %{body_store: bs} do
    chunk = wall_chunk(4)
    jump = Movement.Codec.action_jump()
    jump_hold = Movement.Codec.action_jump_hold()
    start_pos = {7.55, 1.0 + @profile_struct.half_height + @profile_struct.skin, 8.0}

    # 1. 仅一跳 + 持续按住 ACTION_JUMP_HOLD（不二次按 ACTION_JUMP 蹬墙）：最高脚底 ~2.41 m，摸不到 4.0 m 墙顶（y=5.0）。
    no_kick_final =
      Enum.reduce(1..120, build_player(bs, [chunk], 9001, start_pos, 1), fn tick, st ->
        flags = if tick == 1, do: bor(jump, jump_hold), else: jump_hold
        next = step_one(st, tick, {32767, 0, flags})
        assert next.state.mantle_phase == 0
        next
      end)

    {nk_x, nk_y, _} = no_kick_final.state.position
    assert nk_x < 8.0 and nk_y - @profile_struct.half_height < 4.0

    # 清空上一小节信箱。
    drain_datagrams()

    # 2. 启动真实 Replication 与旁观者（验证 Snapshot 同步携带 wall_kick_used / mantle_*）。
    rep = start_supervised!({Replication, sink: Sink})
    climber_id = identity(1)
    observer_id = identity(2)
    Replication.join(rep, climber_id, 9002, 1, self(), self())
    Replication.join(rep, observer_id, 9003, 1, self(), self())

    observer =
      build_player(bs, [chunk], 9003, {5.0, 1.91, 8.0}, 1,
        identity: observer_id,
        replication: rep
      )

    climber0 =
      build_player(bs, [chunk], 9002, start_pos, 1, identity: climber_id, replication: rep)

    # 先让旁观者推进到 20 Hz 发布拍（rem(tick, 3) == 0）上报位置，使其成为 climber 的合法 AOI 观察者。
    _observer = Enum.reduce(1..3, observer, fn t, st -> step_one(st, t, {0, 0, 0}) end)
    Replication.publish(rep, 3)

    {final, acc} =
      Enum.reduce_while(
        1..180,
        {climber0,
         %{
           kicked: false,
           saw_kick_ack: false,
           saw_rise_ack: false,
           saw_step_ack: false,
           saw_kick_snap: false,
           saw_mantle_snap: false,
           climbed: false
         }},
        fn tick, {st, m} ->
          {_vx, vy, _vz} = st.state.velocity
          trigger_kick = tick > 15 and not m.kicked and st.state.grounded == 0 and vy <= 0.5
          flags = if tick == 1 or trigger_kick, do: bor(jump, jump_hold), else: jump_hold

          next = step_one(st, tick, {32767, 0, flags})

          snap =
            if rem(tick, 3) == 0 do
              Replication.publish(rep, tick)
              wait_for_snapshot(observer_id, tick)
            else
              nil
            end

          acks =
            for {^climber_id, %Movement.OwnerAck{} = ack} <- drain_datagrams() do
              {:ok, encoded} = Movement.Codec.encode(ack)
              bin = IO.iodata_to_binary(encoded)
              assert byte_size(bin) == 9 + 134
              assert {:ok, ^ack} = Movement.Codec.decode(bin)
              ack
            end

          snap_state =
            case snap do
              %Movement.Snapshot{records: records} ->
                {:ok, encoded} = Movement.Codec.encode(snap)
                bin = IO.iodata_to_binary(encoded)
                assert {:ok, ^snap} = Movement.Codec.decode(bin)

                Enum.find_value(records, fn rec ->
                  if rec.entity_id == 9002, do: rec.state, else: nil
                end)

              nil ->
                nil
            end

          m = %{
            m
            | kicked: m.kicked or next.state.wall_kick_used == 1,
              saw_kick_ack: m.saw_kick_ack or Enum.any?(acks, &(&1.state.wall_kick_used == 1)),
              saw_rise_ack:
                m.saw_rise_ack or
                  Enum.any?(
                    acks,
                    &(&1.state.mantle_phase == 1 and &1.state.mantle_ticks_left in 1..30 and
                        &1.state.mantle_target != {0.0, 0.0, 0.0})
                  ),
              saw_step_ack:
                m.saw_step_ack or
                  Enum.any?(
                    acks,
                    &(&1.state.mantle_phase == 2 and &1.state.mantle_ticks_left in 1..30 and
                        &1.state.mantle_target != {0.0, 0.0, 0.0})
                  ),
              saw_kick_snap:
                m.saw_kick_snap or (snap_state != nil and snap_state.wall_kick_used == 1),
              saw_mantle_snap:
                m.saw_mantle_snap or
                  (snap_state != nil and snap_state.mantle_phase in [1, 2] and
                     snap_state.mantle_ticks_left in 1..30 and
                     snap_state.mantle_target != {0.0, 0.0, 0.0})
          }

          {px, py, _pz} = next.state.position
          foot_y = py - @profile_struct.half_height

          if px > 8.2 and abs(foot_y - 5.0) < 0.05 and next.state.grounded == 1 and
               next.state.mantle_phase == 0 do
            {:halt, {next, %{m | climbed: true}}}
          else
            {:cont, {next, m}}
          end
        end
      )

    assert acc.climbed, "4.0 m 墙应经一跳+单次蹬墙+摸沿翻上墙顶 y=5.0，final=#{inspect(final.state)}"
    assert acc.kicked
    assert acc.saw_kick_ack, "OwnerAck 必须携带 wall_kick_used=1"
    assert acc.saw_rise_ack, "OwnerAck 必须携带 mantle_phase=1 与非零 mantle_target"
    assert acc.saw_step_ack, "OwnerAck 必须携带 mantle_phase=2 与非零 mantle_target"
    assert acc.saw_kick_snap, "Snapshot 必须携带 wall_kick_used=1"
    assert acc.saw_mantle_snap, "Snapshot 必须携带翻越状态"
    assert final.state.wall_kick_used == 0
    assert final.state.mantle_phase == 0
    assert final.state.mantle_ticks_left == 0
    assert final.state.mantle_target == {0.0, 0.0, 0.0}
  end

  test "5.0 m 城墙：一跳+单次蹬墙+持续按住摸沿严格拦住，不得上墙并自然落回地面", %{body_store: bs} do
    chunk = wall_chunk(5)
    jump = Movement.Codec.action_jump()
    jump_hold = Movement.Codec.action_jump_hold()
    start_pos = {7.55, 1.0 + @profile_struct.half_height + @profile_struct.skin, 8.0}
    p0 = build_player(bs, [chunk], 9010, start_pos, 1)

    {final, kicked?, max_foot_y} =
      Enum.reduce(1..180, {p0, false, 0.0}, fn tick, {st, kicked, best_y} ->
        {_vx, vy, _vz} = st.state.velocity
        trigger_kick = tick > 15 and not kicked and st.state.grounded == 0 and vy <= 0.5
        flags = if tick == 1 or trigger_kick, do: bor(jump, jump_hold), else: jump_hold
        next = step_one(st, tick, {32767, 0, flags})
        assert next.state.mantle_phase == 0, "5.0 m 墙不得触发摸沿翻越：#{inspect(next.state)}"
        {px, py, _pz} = next.state.position
        assert px < 8.0, "5.0 m 墙不得越过墙面 x=8.0：#{inspect(next.state)}"
        foot_y = py - @profile_struct.half_height
        {next, kicked or next.state.wall_kick_used == 1, max(best_y, foot_y)}
      end)

    assert kicked?, "角色在 5.0 m 墙前应正常消耗单次蹬墙跳"
    assert max_foot_y < 4.9, "5.0 m 墙脚底高度应严格低于 5.0 m，实际 max_foot_y=#{max_foot_y}"
    assert final.state.grounded == 1
    assert_in_delta elem(final.state.position, 1) - @profile_struct.half_height, 1.0, 0.05
    assert final.state.wall_kick_used == 0
    assert final.state.mantle_phase == 0
  end

  test "西院池 +2.0 m 驳岸：深水中仅按住前进 + ACTION_JUMP_HOLD 经摸沿翻越稳上岸顶", %{
    body_store: bs
  } do
    # 池底 y=1.0、水面 y=4.0、驳岸顶面 y=6.0（高出水面 +2.0 m）。
    chunk = pool_with_bank_chunk(6)
    jump_hold = Movement.Codec.action_jump_hold()
    p0 = build_player(bs, [chunk], 9020, {6.8, 2.5, 8.0}, 0, velocity: {0.0, -0.5, 0.0})

    {final, saw_rise, saw_step, climbed} =
      Enum.reduce_while(1..240, {p0, false, false, false}, fn tick, {st, r?, s?, _} ->
        next = step_one(st, tick, {32767, 0, jump_hold})
        r? = r? or next.state.mantle_phase == 1
        s? = s? or next.state.mantle_phase == 2
        {px, py, _pz} = next.state.position
        foot_y = py - @profile_struct.half_height

        if px > 8.2 and abs(foot_y - 6.0) < 0.05 and next.state.grounded == 1 and
             next.state.mantle_phase == 0 do
          {:halt, {next, r?, s?, true}}
        else
          {:cont, {next, r?, s?, false}}
        end
      end)

    assert saw_rise and saw_step,
           "西院池 +2.0 m 驳岸应经 Rise -> Step 摸沿翻越，final=#{inspect(final.state)}"

    assert climbed, "西院池 +2.0 m 驳岸应稳上岸顶 y=6.0，final=#{inspect(final.state)}"
    assert final.water_immersion == 0.0
    assert final.state.wall_kick_used == 0
    assert final.state.mantle_ticks_left == 0
    assert final.state.mantle_target == {0.0, 0.0, 0.0}
  end

  test "翻越途中落脚块被挖空（CanonicalDelta 切换碰撞版本）安全打断并自然下落", %{body_store: bs} do
    # 3.0 m 墙（地板顶 y=1.0，墙体 y=1..3，墙顶 y=4.0）；进入翻越后挖空顶层 y=3（新墙顶降至 y=3.0）。
    wall_3m = wall_chunk(3)
    dug_wall = wall_chunk(2)
    jump = Movement.Codec.action_jump()
    jump_hold = Movement.Codec.action_jump_hold()
    start_pos = {7.55, 1.0 + @profile_struct.half_height + @profile_struct.skin, 8.0}
    p0 = build_player(bs, [wall_3m], 9030, start_pos, 1)

    {at_mantle, mantle_tick} =
      Enum.reduce_while(1..120, {p0, nil}, fn tick, {st, _} ->
        flags = if tick == 1, do: bor(jump, jump_hold), else: jump_hold
        next = step_one(st, tick, {32767, 0, flags})

        if next.state.mantle_phase in [1, 2] do
          {:halt, {next, tick}}
        else
          {:cont, {next, nil}}
        end
      end)

    assert mantle_tick != nil, "3.0 m 墙必须先进入翻越状态再测试挖空打断"

    # 下一拍通过真实 CanonicalDelta 挖空落脚块（y=3 层清空），revision 1 -> 2。
    after_dig =
      publish_chunk_edit(at_mantle, mantle_tick + 1, 1, 2, dug_wall, {32767, 0, jump_hold})

    {final, aborted?} =
      Enum.reduce(
        (mantle_tick + 2)..(mantle_tick + 60),
        {after_dig, after_dig.state.mantle_phase == 0},
        fn tick, {st, aborted} ->
          next = step_one(st, tick, {0, 0, 0})
          {next, aborted or next.state.mantle_phase == 0}
        end
      )

    assert aborted?, "落脚块被挖空后翻越必须被打断"
    assert final.state.mantle_phase == 0
    assert final.state.mantle_ticks_left == 0
    assert final.state.mantle_target == {0.0, 0.0, 0.0}
    refute final.embedded

    # 原墙顶 y=4.0 已挖空，角色绝不能悬停在 y=4.0，必须落回 <= 3.0 m 的真实支撑面。
    assert elem(final.state.position, 1) - @profile_struct.half_height <= 3.05
  end
end
