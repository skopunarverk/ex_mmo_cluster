defmodule SceneServer.Movement.MomentumMagicSlice2Test do
  @moduledoc """
  分类：Test-only（真实模块集成测试，Testing.md §2.2）。
  验证动量 × 魔法切片 2（K1 / K3a / K3b / K3c）真实生产 `VoximMovement` NIF + `Player` + `CollisionUpdates` + `PlayerWire`：
  1. K1：`recover_geometry/5` 传入 `step_time_us` 检测运动学结构并在可避让时恢复；仅被运动学结构包围时不锁 `:embedded`。
  2. K3a：同拍脚下升降平台 A 抬升 + 侧面旋转门 B 推挡，按 `structure_works` 分别向 A、B 上报各自 `work_mj`，平台 A 不替门 B 买单。
  3. K3b：被石地抓地吸收的微弱冲量（120 N·s）不覆写已有 F2 `push_attribution`；同拍两笔冲量不把整步 `impulse_dk` 复制进每笔 `delta_k_j`，仅主导有效推力源写 F2。
  4. K3c：其他玩家施放的 `:revolute` 旋转门推飞角色时写入 F2 `push_attribution`（`actor_cid == caster_cid`），同时 `PlayerWire` 剥离服务端内部 `caster_cid` 保持零线协议变化。
  """
  use ExUnit.Case, async: false
  @moduletag :t0
  import ExUnit.CaptureLog

  alias MmoContracts.{Movement, Session, Voxel}

  alias MmoContracts.Voxel.{
    CanonicalSnapshot,
    ChunkOccupancy,
    SolidCollider,
    SolidOp
  }

  alias SceneServer.Body
  alias SceneServer.Movement.{CollisionUpdates, InputSlots, Player, PlayerWire}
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

  @timeline_origin_us 1_700_000_000_000_000

  defmodule FixedClock do
    def now(_), do: 500_000
  end

  defmodule Sink do
    def reliable(pid, identity, purpose, event),
      do: send(pid, {:reliable, identity, purpose, event})

    def datagram(pid, identity, event), do: send(pid, {:datagram, identity, event})
  end

  setup do
    level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: level) end)
    store = start_supervised!({MmoTest.BodyStore, []})
    %{body_store: {MmoTest.BodyStore, store: store}}
  end

  defp identity, do: %Session.Identity{session_epoch: 1, scene_id: 1, scene_epoch: 1}

  defp floor_chunk(wall_x \\ nil) do
    cells =
      for _z <- 0..15, y <- 0..15, x <- 0..15, into: <<>> do
        solid? = y == 0 or (wall_x != nil and x >= wall_x and y >= 1 and y <= 8)
        <<if(solid?, do: 1, else: 0)>>
      end

    %ChunkOccupancy{
      coord: {0, 0, 0},
      n: 16,
      scale_m: 1.0,
      origin_m: {0.0, 0.0, 0.0},
      cells: cells
    }
  end

  defp spawn_player(body_store, cid, solids, position, grounded, opts \\ []) do
    wall_x = Keyword.get(opts, :wall_x, nil)
    solid_casters = Keyword.get(opts, :solid_casters, %{})
    origin_us = @timeline_origin_us
    mono_origin = 500_000
    time_mono_origin = 500_000
    time_origin = origin_us

    snapshot = %CanonicalSnapshot{
      content_version: 1,
      transaction_seq: 0,
      l0_min: {0, 0, 0},
      l0_max_exclusive: {1, 1, 1},
      chunks: [floor_chunk(wall_x)],
      regions: [],
      solids: solids,
      solid_casters: solid_casters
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
        authority_ref: self(),
        epoch: 1,
        kind: 0,
        identity: identity(),
        scene: self(),
        gate: self(),
        replication: self(),
        scene_id: 1,
        scene_epoch: 1,
        sink: Sink,
        clock: {FixedClock, nil},
        time_origin: time_origin,
        time_mono_origin: time_mono_origin,
        mono_origin: mono_origin,
        updates: updates,
        config: config,
        content_version: 1,
        probe: {3.0, 4.0, 3.0}
      )

    %{
      state
      | state: %Session.State{
          position: position,
          velocity: {0.0, 0.0, 0.0},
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
        slots: InputSlots.new(identity(), 1),
        climate: %{"ambient_kelvin" => 293.15, "climate_zones" => []}
    }
  end

  defp step_player(state, ticks) do
    Enum.reduce(ticks, state, fn t, acc ->
      frame = %Movement.InputFrame{input_seq: t, axis_x: 0, axis_z: 0, yaw: 0, action_flags: 0}
      arrived = acc.mono_origin + div((t - 1) * 1_000_000, 60)

      {:noreply, acc} =
        Player.handle_cast(
          {:input, acc.identity, %Movement.InputBatch{identity: acc.identity, frames: [frame]},
           arrived},
          acc
        )

      {:noreply, acc} =
        Player.handle_info(
          {:timeline, t, acc.updates.transaction_seq, acc.updates.revision, [], []},
          acc
        )

      acc
    end)
  end

  defp drain_contact_loads(acc \\ []) do
    receive do
      {:structure_contact_load, cid, pid, loads} ->
        drain_contact_loads([{cid, pid, loads} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "K1: NIF recover_geometry/5 在 step_time_us 避开运动学门，仅被运动学包围时不锁 :embedded" do
    floor = floor_chunk()

    base =
      Physics.new_world()
      |> Physics.set_chunks([{:set, floor.coord, 16, 1.0, floor.origin_m, floor.cells}])

    # 线性运动块：t=0 时在 x=4，t=1s 时移动到 x=8（覆盖角色位置 x=8.0, y=1.91, z=8.0）。
    mover =
      {:set, 501, 0, :linear, {4.0, 1.91, 8.0}, {0.4, 1.0, 0.4}, {4.0, 0.0, 0.0}, {0.0, 1.0, 0.0},
       0.0, 0.0, 0, 1_000_000}

    world = Physics.set_structures(base, [mover])
    travel = {{-100.0, -100.0, -100.0}, {100.0, 100.0, 100.0}}
    stand = {{8.0, 1.91, 8.0}, {0.0, 0.0, 0.0}, 1, 0, 0, 0, {0.0, 0.0, 0.0}}

    # t=0 时运动块远在 x=4 -> 清晰无恢复
    assert {:clear, ^stand} = Physics.recover_geometry(world, @profile_tuple, stand, travel, 0)

    # t=1s 时运动块重合到 x=8 -> 按 step_time_us 推出恢复
    assert {:recovered, {{rx, _ry, rz}, {vx, vy, vz}, _, 0, 0, 0, {tx, ty, tz}}} =
             Physics.recover_geometry(world, @profile_tuple, stand, travel, 1_000_000)

    assert vx == 0.0 and vy == 0.0 and vz == 0.0
    assert tx == 0.0 and ty == 0.0 and tz == 0.0
    assert abs(rx - 8.0) > 0.3 or abs(rz - 8.0) > 0.3

    # 巨型运动学块完全罩住角色且无静态地形重叠 -> 必须返回 :clear 而非 :embedded
    huge_mover =
      {:set, 502, 0, :linear, {8.0, 2.0, 8.0}, {3.0, 3.0, 3.0}, {1.0, 0.0, 0.0}, {0.0, 1.0, 0.0},
       0.0, 0.0, 0, 1_000_000}

    boxed_kin_world = Physics.set_structures(base, [huge_mover])

    assert {:clear, _} =
             Physics.recover_geometry(boxed_kin_world, @profile_tuple, stand, travel, 0)
  end

  test "K3a: 同拍升降平台 A 抬升 + 推门 B 横扫，各自收到独立正 work_mj（平台 A 不替门 B 买单）", %{
    body_store: body_store
  } do
    # 平台 A（seq=501）：以 3 m/s 沿 +Y 上升；顶面初高 5.15 m。
    lift = %SolidCollider{
      seq: 501,
      n: 0,
      center_m: {8.0, 5.0, 8.0},
      half_m: {2.5, 0.15, 2.5},
      motion_kind: :linear,
      vel_mps: {0.0, 3.0, 0.0},
      t0_us: @timeline_origin_us,
      t1_us: @timeline_origin_us + 2_000_000
    }

    # 旋转门 B（seq=502）：与角色齐腰高度，向 +Z 高速横扫角色。
    door = %SolidCollider{
      seq: 502,
      n: 0,
      center_m: {6.0, 6.2, 7.6},
      half_m: {1.2, 1.2, 0.12},
      motion_kind: :revolute,
      arm_m: {1.2, 0.0, 0.0},
      axis: {0.0, 1.0, 0.0},
      angle0_rad: 0.0,
      omega_rad_s: -9.0,
      t0_us: @timeline_origin_us,
      t1_us: @timeline_origin_us + 400_000
    }

    start_y = 5.15 + 0.9 + 0.01
    state = spawn_player(body_store, 6101, [lift, door], {8.0, start_y, 8.15}, 1)

    _after = step_player(state, 1..20)
    msgs = drain_contact_loads()

    lift_work =
      for({6101, _, loads} <- msgs, e = Map.get(loads, {501, 0}), e != nil, do: e.work_mj)
      |> Enum.sum()

    door_work =
      for({6101, _, loads} <- msgs, e = Map.get(loads, {502, 0}), e != nil, do: e.work_mj)
      |> Enum.sum()

    assert lift_work > 0
    assert door_work > 0
  end

  test "K3b: 被石地抓地吸收的微弱冲量不覆写 F2 归因，同拍多笔冲量不重复复制整步 delta_k_j", %{
    body_store: body_store
  } do
    state = spawn_player(body_store, 6102, [], {8.0, 1.91, 8.0}, 1)

    # 先预置一个来自玩家 901 的既有推落归因，验证 150 N·s（抗推扣减 148.74 N·s 后余 0.017 m/s < 3 m/s）
    # 与等大反向外推（+500 / -500 N·s）均不得覆写已有 901 归因。
    state = %{
      state
      | push_attribution: %{
          actor_cid: 901,
          actor_identity: identity(),
          expires_tick: 600,
          grounded_since_tick: nil
        }
    }

    ref_weak = make_ref()

    weak_effect = %{
      key: {:burst_shockwave, 1, {51, 0}, 6102},
      actor: %{cid: 902, identity: identity(), position: {7.0, 1.9, 8.0}},
      target: %{id: 6102, identity: identity(), life_generation: state.life_generation},
      impulse_ns: {150.0, 0.0, 0.0},
      source_kind: 0
    }

    log =
      capture_log(fn ->
        assert {:noreply, state} =
                 Player.handle_call({:receive_effect, weak_effect}, {self(), ref_weak}, state)

        state = step_player(state, 1..1)
        assert_received {^ref_weak, {:ok, weak_receipt}}
        assert weak_receipt.step_impulse_count == 1

        # 150 N·s 经抗推余量仅 ~0.017 m/s < 3 m/s 失控门槛（effective_pusher_slot == 0）：既有 901 归因不被 902 覆写！
        assert state.push_attribution.actor_cid == 901

        # 第 2 拍同拍注入两笔冲量（903 施加 300 N·s，904 施加 900 N·s）：
        # 1) 不得把整步 impulse_dk 复制进每笔 delta_k_j；
        # 2) 主导有效推力源 904 成为 F2 归因。
        ref_a = make_ref()
        ref_b = make_ref()

        eff_a = %{
          key: {:burst_shockwave, 1, {52, 0}, 6102},
          actor: %{cid: 903, identity: identity(), position: {7.0, 1.9, 8.0}},
          target: %{id: 6102, identity: identity(), life_generation: state.life_generation},
          impulse_ns: {300.0, 0.0, 0.0},
          source_kind: 0
        }

        eff_b = %{
          key: {:burst_shockwave, 1, {53, 0}, 6102},
          actor: %{cid: 904, identity: identity(), position: {7.0, 1.9, 8.0}},
          target: %{id: 6102, identity: identity(), life_generation: state.life_generation},
          impulse_ns: {900.0, 200.0, 0.0},
          source_kind: 0
        }

        assert {:noreply, state} =
                 Player.handle_call({:receive_effect, eff_a}, {self(), ref_a}, state)

        assert {:noreply, state} =
                 Player.handle_call({:receive_effect, eff_b}, {self(), ref_b}, state)

        state = step_player(state, 2..2)
        assert_received {^ref_a, {:ok, ra}}
        assert_received {^ref_b, {:ok, rb}}

        assert ra.delta_k_j == nil
        assert rb.delta_k_j == nil
        assert ra.step_impulse_count == 2
        assert rb.step_impulse_count == 2
        assert ra.step_delta_k_j > 0.0
        assert ra.step_delta_k_j == rb.step_delta_k_j
        assert state.push_attribution.actor_cid == 904

        # 第 3 拍在空中注入两笔等大反向冲量（+500 与 -500 N·s，净 Δv = 0）：不得覆写既有 904 归因！
        ref_c1 = make_ref()
        ref_c2 = make_ref()

        eff_c1 = %{
          key: {:burst_shockwave, 1, {54, 0}, 6102},
          actor: %{cid: 905, identity: identity(), position: {7.0, 1.9, 8.0}},
          target: %{id: 6102, identity: identity(), life_generation: state.life_generation},
          impulse_ns: {500.0, 0.0, 0.0},
          source_kind: 0
        }

        eff_c2 = %{
          key: {:burst_shockwave, 1, {55, 0}, 6102},
          actor: %{cid: 906, identity: identity(), position: {9.0, 1.9, 8.0}},
          target: %{id: 6102, identity: identity(), life_generation: state.life_generation},
          impulse_ns: {-500.0, 0.0, 0.0},
          source_kind: 0
        }

        assert {:noreply, state} =
                 Player.handle_call({:receive_effect, eff_c1}, {self(), ref_c1}, state)

        assert {:noreply, state} =
                 Player.handle_call({:receive_effect, eff_c2}, {self(), ref_c2}, state)

        state = step_player(state, 3..3)
        assert_received {^ref_c1, {:ok, _}}
        assert_received {^ref_c2, {:ok, _}}
        assert state.push_attribution.actor_cid == 904
      end)

    assert log =~ ~s("effective_pusher":false)
    assert log =~ ~s("effective_pusher":true)
  end

  test "K3c: 其他玩家施放的旋转推门经 solid_casters 写入 F2 归因并标注外伤日志，且 SolidCollider/SolidOp 保持纯线协议不变",
       %{body_store: body_store} do
    door = %SolidCollider{
      seq: 503,
      n: 0,
      center_m: {6.0, 2.2, 8.0},
      half_m: {1.2, 1.2, 0.12},
      motion_kind: :revolute,
      arm_m: {1.2, 0.0, 0.0},
      axis: {0.0, 1.0, 0.0},
      angle0_rad: 0.0,
      omega_rad_s: -9.0,
      t0_us: @timeline_origin_us,
      t1_us: @timeline_origin_us + 400_000
    }

    applied =
      PlayerWire.collision_applied(identity(), 1, 1, 2, [], [
        %SolidOp{
          op: :set,
          seq: 503,
          n: 0,
          center_m: door.center_m,
          half_m: door.half_m,
          motion_kind: :revolute,
          arm_m: door.arm_m,
          axis: door.axis,
          angle0_rad: door.angle0_rad,
          omega_rad_s: door.omega_rad_s,
          t0_us: door.t0_us,
          t1_us: door.t1_us
        }
      ])

    assert {:ok, applied_bin} = Voxel.Codec.encode_m1(applied)
    assert {:ok, ^applied} = Voxel.Codec.decode_m1(applied_bin)

    # 旋转门扫掠击中玩家 6104：通过 CanonicalSnapshot.solid_casters 写入 F2 归因 actor_cid=888 并在外伤日志标注。
    state =
      spawn_player(body_store, 6104, [door], {8.0, 1.91, 8.75}, 1,
        solid_casters: %{{503, 0} => 888}
      )

    log =
      capture_log(fn ->
        after_push = step_player(state, 1..20)
        assert Body.life(after_push.body) < 100
        assert after_push.push_attribution != nil
        assert after_push.push_attribution.actor_cid == 888
      end)

    assert log =~ ~s("attributed_actor_cid":888)
  end

  test "K3a/K3c 补充反例: 5 块同拍滑板逐 sid 全量记账不丢第 5 块；迎面推飞(ΔK<0)仍写 F2，走下上升平台不怪平台",
       %{body_store: body_store} do
    # 1. 五块不同 sid 滑板同拍以 2/4/6/8/10 m/s 推角色：NIF 返回全部 5 条 structure_works，第 5 块 ~1339.2 J 不丢账。
    slabs =
      for {speed, idx} <- Enum.with_index([2.0, 4.0, 6.0, 8.0, 10.0]) do
        %SolidCollider{
          seq: 701 + idx,
          n: 0,
          center_m: {7.53, 4.0, 8.0},
          half_m: {0.10, 1.5, 1.5},
          motion_kind: :linear,
          vel_mps: {speed, 0.0, 0.0},
          t0_us: @timeline_origin_us,
          t1_us: @timeline_origin_us + 2_000_000
        }
      end

    state5 = spawn_player(body_store, 6105, slabs, {8.0, 4.0, 8.0}, 0)
    _after5 = step_player(state5, 1..1)
    msgs5 = drain_contact_loads()

    works_by_seq =
      for {6105, _, loads} <- msgs5,
          {{seq, 0}, entry} <- loads,
          reduce: %{} do
        acc -> Map.update(acc, seq, entry.work_mj, &(&1 + entry.work_mj))
      end

    assert Enum.all?(701..705, fn seq -> Map.get(works_by_seq, seq, 0) > 0 end),
           "五块板都必须收到各自正 work_mj，实际: #{inspect(works_by_seq)}"

    expected_fifth_mj = round(0.5 * 74.4 * (100.0 - 64.0) * 1000.0)
    assert_in_delta Map.fetch!(works_by_seq, 705), expected_fifth_mj, 2_000

    # 2. 迎面推飞：角色 vx=-8 m/s 撞向 vx=+6 m/s 的主动推板（施法者 777），ΔK<0（无正功）仍必须写 F2=777。
    head_slab = %SolidCollider{
      seq: 710,
      n: 0,
      center_m: {7.53, 4.0, 8.0},
      half_m: {0.10, 1.5, 1.5},
      motion_kind: :linear,
      vel_mps: {6.0, 0.0, 0.0},
      t0_us: @timeline_origin_us,
      t1_us: @timeline_origin_us + 2_000_000
    }

    state_head =
      spawn_player(body_store, 6106, [head_slab], {8.0, 4.0, 8.0}, 0,
        solid_casters: %{{710, 0} => 777}
      )

    state_head = %{state_head | state: %{state_head.state | velocity: {-8.0, 0.0, 0.0}}}
    after_head = step_player(state_head, 1..1)
    assert after_head.push_attribution != nil
    assert after_head.push_attribution.actor_cid == 777

    # 3. 乘客主动走下上升平台（施法者 778）：平台记正功，但绝不能写 F2 推落归因！
    lift = %SolidCollider{
      seq: 711,
      n: 0,
      center_m: {8.0, 5.0, 8.0},
      half_m: {0.5, 0.15, 2.0},
      motion_kind: :linear,
      vel_mps: {0.0, 3.0, 0.0},
      t0_us: @timeline_origin_us,
      t1_us: @timeline_origin_us + 2_000_000
    }

    state_walk =
      spawn_player(body_store, 6107, [lift], {8.49, 5.15 + 0.9 + 0.01, 8.0}, 1,
        solid_casters: %{{711, 0} => 778}
      )

    state_walk = %{state_walk | state: %{state_walk.state | velocity: {24.0, 3.0, 0.0}}}
    after_walk = step_player(state_walk, 1..1)
    assert after_walk.state.grounded == 0
    assert after_walk.push_attribution == nil

    # 确认平台 711 确实收到了抬升机械功（不是因为没站上平台才空归因）。
    assert get_in(after_walk.pending_structure_loads, [{711, 0}, :work_mj]) > 0
  end
end
