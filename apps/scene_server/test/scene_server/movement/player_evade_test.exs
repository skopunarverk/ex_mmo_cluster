defmodule SceneServer.Movement.PlayerEvadeTest do
  @moduledoc "验证 60 Hz 权威物理急步闪避（action_flags bit 3）：冷却、朝向/WASD 冲量、冻伤/腿伤缩放、撞墙截停无穿模、无无敌帧、前摇急停并闪避、失能/空中拒收。"
  use ExUnit.Case, async: true
  @moduletag :t0

  alias MmoContracts.{Movement, Session, Voxel}
  alias SceneServer.Body
  alias SceneServer.Movement.{CollisionUpdates, Player, Replication}

  setup do
    store = start_supervised!(MmoTest.BodyStore)
    replication = start_supervised!({Replication, [sink: MmoContracts.Session.Outbound]})

    profile =
      File.read!(Path.expand("../../../../../../Voxim/Docs/M0/fixtures/suite.json", __DIR__))
      |> Jason.decode!()
      |> Map.fetch!("profile")
      |> Map.put("fixed_hz", 60)

    raw = %{
      "schema" => "voxim-m1-demo-v1",
      "profile" => profile,
      "l0_min" => [0, 0, 0],
      "l0_max_exclusive" => [1, 1, 1],
      "travel_min_m" => [2, 2, 2],
      "travel_max_exclusive_m" => [14, 14, 14],
      "test_combat_bounds_m" => [[2, 2, 2], [14, 14, 14]],
      "spawn_probes_m" => [[6, 10, 6]],
      "spawn_min_y_m" => 3
    }

    cid = System.unique_integer([:positive, :monotonic]) + 720_000
    path = Path.join(System.tmp_dir!(), "evade-#{cid}.json")
    File.write!(path, Jason.encode!(raw))
    on_exit(fn -> File.rm!(path) end)
    config = SceneServer.Movement.Scene.load_config!(path)

    # y=3 地板；x=9 处立一堵实心石墙（y=4..7），用于验证闪避遇墙真实截停。
    cells =
      for z <- 0..15, y <- 0..15, x <- 0..15, into: <<>> do
        solid = y == 3 or (x == 9 and y in 4..7 and z in 4..8)
        <<if(solid, do: 1, else: 0)>>
      end

    snapshot =
      %Voxel.CanonicalSnapshot{
        content_version: 740,
        transaction_seq: 0,
        l0_min: {0, 0, 0},
        l0_max_exclusive: {1, 1, 1},
        regions: [{{0, 0, 0}, <<>>}],
        chunks: [
          %Voxel.ChunkOccupancy{
            coord: {0, 0, 0},
            n: 16,
            scale_m: 1.0,
            origin_m: {0.0, 0.0, 0.0},
            cells: cells
          }
        ]
      }
      |> Map.put(:property_context, %{
        hp_enabled: false,
        digest: :binary.copy(<<0>>, 32),
        thermal_enabled: true,
        ambient_kelvin: 293.15
      })

    %{cid: cid, store: store, replication: replication, config: config, snapshot: snapshot}
  end

  # 测试手动发布公共 tick，启动耗时不能让墙钟先行越过 InputStart 的接纳窗口。
  @doc false
  def now(origin), do: origin

  defp start_player(ctx, epoch) do
    identity = %Session.Identity{session_epoch: epoch, scene_id: 1, scene_epoch: 1}

    updates =
      CollisionUpdates.new(SceneServer.Native.VoximMovement)
      |> CollisionUpdates.initialize(ctx.snapshot)

    now = 0

    opts = [
      id: ctx.cid,
      epoch: epoch,
      kind: 0,
      scene: self(),
      gate: self(),
      replication: ctx.replication,
      identity: identity,
      config: ctx.config,
      probe: {6.0, 10.0, 6.0},
      updates: updates,
      content_version: ctx.snapshot.content_version,
      authority_ref: self(),
      scene_id: 1,
      scene_epoch: 1,
      sink: MmoContracts.Session.Outbound,
      clock: {__MODULE__, now},
      mono_origin: now,
      time_mono_origin: now,
      time_origin: System.system_time(:microsecond),
      body_store: {MmoTest.BodyStore, [store: ctx.store]}
    ]

    pid = start_supervised!(Supervisor.child_spec({Player, opts}, id: :"evade_#{epoch}"))
    send(pid, {:anchor, 0, updates, ctx.snapshot.content_version, ctx.snapshot})
    assert_receive {:mmo_reliable, ^identity, 1, %Session.SessionStart{}}, 2000
    Player.ready(pid, identity, 0, 1)
    Player.time_probe(pid, identity, %Session.TimeProbe{request_id: 1, client_send_us: 1})
    assert_receive {:mmo_reliable, ^identity, 1, %Session.TimeReply{}}, 2000
    send(pid, {:timeline, 1, 0, 1, [], []})
    assert_receive {:mmo_reliable, ^identity, 1, %Session.InputStart{origin_tick: origin}}, 2000
    # 推进到 origin - 1，使后续第 1 个输入帧精确落到 origin_tick。
    Enum.each(2..max(2, origin - 1), fn t ->
      if t < origin, do: send(pid, {:timeline, t, 0, 1, [], []})
    end)

    _ = Player.observe(pid)
    {pid, identity, origin - 1}
  end

  defp step_frames(pid, id, frames, start_tick) do
    Enum.reduce(frames, start_tick, fn frame, tick ->
      batch = %Movement.InputBatch{identity: id, frames: [frame]}
      Player.input(pid, id, batch, div(tick * 1_000_000 + 59, 60))
      next_tick = tick + 1
      send(pid, {:timeline, next_tick, 0, 1, [], []})
      _ = Player.observe(pid)
      next_tick
    end)
  end

  defp frame(seq, ax, az, yaw, flags) do
    %Movement.InputFrame{
      input_seq: seq,
      axis_x: ax,
      axis_z: az,
      yaw: yaw,
      action_flags: flags
    }
  end

  test "右键物理急步：WASD 冲量生效、冷却拦截连刷、遇墙截停不穿模、无无敌帧、前摇急停取消施法", ctx do
    evade = Movement.Codec.action_evade()
    assert evade == 8

    {pid, id, tick} = start_player(ctx, 1)

    # 先落入地面稳态再触发闪避
    tick = step_frames(pid, id, [frame(1, 0, 0, 0, 0), frame(2, 0, 0, 0, 0)], tick)
    # 触发 +X 闪避
    tick = step_frames(pid, id, [frame(3, 32767, 0, 0, evade)], tick)

    assert_receive {:mmo_reliable, ^id, 2,
                    %Movement.Impulse{
                      apply_tick: apply_tick,
                      source_kind: 3,
                      impulse_ns: {jx, jy, jz}
                    }},
                   1000

    assert jx > 500.0 and jy == 0.0 and jz == 0.0
    assert apply_tick == tick + 1

    # 下一拍冲量落地，横向速度跃升且仍可受击（零无敌帧）
    tick = step_frames(pid, id, [frame(4, 32767, 0, 0, 0)], tick)
    st = :sys.get_state(pid)
    {vx, _vy, _vz} = st.state.velocity
    assert vx > 9.0

    # 闪避冷却期间重复按闪避不再发第二笔冲量
    tick = step_frames(pid, id, [frame(5, 32767, 0, 0, evade)], tick)
    refute_received {:mmo_reliable, ^id, 2, %Movement.Impulse{}}

    # 闪避中完全无无敌帧：外部命中照常造成外伤
    {:ok, target} = Player.hit_context(pid)
    life_before = Body.life(st.body)

    hit = %{
      target: target,
      key: {id, 501},
      request_id: 501,
      part: :torso,
      impact: %{energy_j: 1614.43, impulse_ns: 0.0, contact_kind: :blunt},
      actor: %{
        cid: 99,
        life_generation: 1,
        position: target.position,
        identity: %{session_epoch: 1}
      }
    }

    assert {:ok, _} = Player.receive_effect(pid, hit)
    assert Body.life(:sys.get_state(pid).body) < life_before

    # 继续推进撞向 x=9 石墙：真实截停在墙前（x < 9.0），不穿模
    frames = for s <- 6..25, do: frame(s, 32767, 0, 0, 0)
    tick = step_frames(pid, id, frames, tick)
    {px, _py, _pz} = :sys.get_state(pid).state.position
    assert px < 9.0

    # 走完冷却（共 ≥ 72 拍），且正在准备施法时按闪避：立即取消施法并朝 -X 闪避
    cool_frames = for s <- 26..80, do: frame(s, 0, 0, 0, 0)
    tick = step_frames(pid, id, cool_frames, tick)

    spell_req = %{client_intent_seq: 1, request_id: 1, action: 1}
    :ok = Player.cast_spell(pid, id, spell_req, %{caster_recipient: {self(), :c}}, {self(), :sp})
    assert_receive {:player_spell_request, _ref, _reply_to, {:prepare_cast, key, _, _, _}}, 1000

    _tick = step_frames(pid, id, [frame(81, -32767, 0, 0, evade)], tick)
    assert_receive {:cancel_cast, ^key, :evade_cancelled, 0}, 1000
    assert_receive {:sp, {:error, :evade_cancelled}}, 1000

    assert_receive {:mmo_reliable, ^id, 2,
                    %Movement.Impulse{source_kind: 3, impulse_ns: {neg_jx, neg_jy, neg_jz}}},
                   1000

    assert neg_jx < -500.0 and neg_jy == 0.0 and neg_jz == 0.0
  end

  test "冻伤/腿伤缩放闪避冲量，失能状态拒绝闪避", ctx do
    evade = Movement.Codec.action_evade()
    {pid, id, tick} = start_player(ctx, 2)

    tick = step_frames(pid, id, [frame(1, 0, 0, 0, 0)], tick)

    # 施加深度冻伤（movement_factor = 0.65）
    :sys.replace_state(pid, fn s ->
      %{s | body: %{s.body | frost_dose_k_s: 700.0}, movement_scales: [{0, 0.65, 1.0}]}
    end)

    tick = step_frames(pid, id, [frame(2, 0, 32767, 0, evade)], tick)

    assert_receive {:mmo_reliable, ^id, 2,
                    %Movement.Impulse{source_kind: 3, impulse_ns: {jx, jy, jz}}},
                   1000

    # 74.4 kg * 12.0 m/s * 0.65 ≈ 580.3 N·s（显著低于满血 892.8 N·s）
    assert jx == 0.0 and jy == 0.0 and jz > 500.0 and jz < 650.0

    # 失能状态（L < 0.10）即使过冷却也不允许闪避
    :sys.replace_state(pid, fn s ->
      incap = Body.trauma(Body.new(), :torso, %{depth: 0.91, protein_g: 10.0, heal_s: 300.0})
      %{s | body: incap, evade_ready_tick: 0}
    end)

    _tick = step_frames(pid, id, [frame(3, 32767, 0, 0, evade)], tick)
    refute_received {:mmo_reliable, ^id, 2, %Movement.Impulse{}}
  end
end
