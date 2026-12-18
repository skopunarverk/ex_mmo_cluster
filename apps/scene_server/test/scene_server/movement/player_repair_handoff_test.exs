defmodule SceneServer.Movement.PlayerRepairHandoffTest do
  @moduledoc "只测试：真实 Player 在 1 Hz 身体步之前收到半拍促愈（:body_repair），经跨 Scene 移交与快照重登均不丢失，且消费后落盘不重复计账。"
  use ExUnit.Case, async: true
  @moduletag :t0

  alias MmoContracts.{Session, Voxel}
  alias SceneServer.Body.Snapshot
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
      "spawn_probes_m" => [[4, 10, 4]],
      "spawn_min_y_m" => 3
    }

    cid = System.unique_integer([:positive, :monotonic]) + 700_000
    path = Path.join(System.tmp_dir!(), "repair-handoff-#{cid}.json")
    File.write!(path, Jason.encode!(raw))
    on_exit(fn -> File.rm!(path) end)
    config = SceneServer.Movement.Scene.load_config!(path)

    cells =
      for _z <- 0..15, y <- 0..15, _x <- 0..15, into: <<>>, do: <<if(y == 3, do: 1, else: 0)>>

    snapshot =
      %Voxel.CanonicalSnapshot{
        content_version: 731,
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

  defp base_opts(ctx, epoch, extra) do
    identity = %Session.Identity{session_epoch: epoch, scene_id: 1, scene_epoch: 1}

    updates =
      CollisionUpdates.new(SceneServer.Native.VoximMovement)
      |> CollisionUpdates.initialize(ctx.snapshot)

    now = System.monotonic_time(:microsecond)

    opts =
      [
        id: ctx.cid,
        epoch: epoch,
        kind: 0,
        scene: self(),
        gate: self(),
        replication: ctx.replication,
        identity: identity,
        config: ctx.config,
        probe: {4.0, 10.0, 4.0},
        updates: updates,
        content_version: ctx.snapshot.content_version,
        authority_ref: self(),
        scene_id: 1,
        scene_epoch: 1,
        sink: MmoContracts.Session.Outbound,
        clock: {SceneServer.Movement.Clock, nil},
        mono_origin: now,
        time_mono_origin: now,
        time_origin: System.system_time(:microsecond),
        body_store: {MmoTest.BodyStore, [store: ctx.store]}
      ] ++ extra

    {opts, identity, updates}
  end

  test "跨 Scene 移交保留未消费的半拍促愈，且 :body_tick 消费后存档立即归零不重复计账", ctx do
    {opts1, id1, updates1} = base_opts(ctx, 1, [])
    source = start_supervised!(Supervisor.child_spec({Player, opts1}, id: :repair_source))
    send(source, {:anchor, 0, updates1, ctx.snapshot.content_version, ctx.snapshot})
    assert_receive {:mmo_reliable, ^id1, 1, %Session.SessionStart{}}, 2000
    Player.ready(source, id1, 0, 1)
    Player.observe(source)

    {:ok, target} = Player.hit_context(source)

    # 先造成可修复外伤，再送入半拍 2.5 倍促愈（extra_s = (2.5 - 1.0) * 0.5 = 0.75）。
    hit = %{
      target: target,
      key: {id1, 1},
      request_id: 1,
      part: :legs,
      impact: %{energy_j: 1614.43, impulse_ns: 0.0, contact_kind: :blunt},
      actor: %{position: target.position, cid: 999, life_generation: 1, identity: id1}
    }

    assert {:ok, _} = Player.receive_effect(source, hit)
    send(source, {:body_repair, self(), target.life_generation, 2.5, 0.5})
    assert Player.body_snapshot(source).body_repair == {0.5, 0.75}

    # 模拟跨 Scene 移交封口（在 1 Hz :body_tick 之前）。
    :sys.replace_state(source, fn s ->
      %{s | transfer: :requested, origin: 0, slots: SceneServer.Movement.InputSlots.new(id1, 0)}
    end)

    sealing = Task.async(fn -> Player.seal(source, id1) end)
    cid = ctx.cid
    assert_receive {:body_detach, ^cid, ^source, fence}, 2000
    send(source, {:body_detached, fence})
    assert {:ok, cut} = Task.await(sealing)
    assert cut.body_repair == {0.5, 0.75}

    # 导入目标 Player 并激活，确认未消费促愈完整保留。
    {opts2, id2, _} = base_opts(ctx, 2, import: cut, tick: 0, tail: [])
    dest = start_supervised!(Supervisor.child_spec({Player, opts2}, id: :repair_dest))
    assert Player.body_snapshot(dest).body_repair == {0.5, 0.75}
    assert :ok = Player.activate(dest, id2)

    # 强制在目标 Player 执行一次 :body_tick：应按 1.75 倍推进愈合，且落盘快照中的 body_repair 归零。
    before_heal = Player.body_snapshot(dest).body.traumas.legs.heal
    send(dest, :body_tick)
    after_snap = Player.body_snapshot(dest)
    assert after_snap.body_repair == {0.0, 0.0}
    assert after_snap.body.traumas.legs.heal > before_heal

    # 验证持久化存储里的最新快照也已归零（不会在下次重登时重复加速）。
    stopping = Task.async(fn -> Player.stop(dest) end)
    assert_receive {:body_detach, ^cid, ^dest, fence2}, 2000
    send(dest, {:body_detached, fence2})
    assert :ok = Task.await(stopping)

    {:ok, persisted_bytes} = MmoTest.BodyStore.claim(cid, 3, store: ctx.store)
    assert Snapshot.decode!(persisted_bytes).body_repair == {0.0, 0.0}
    assert :ok = Player.stop(source)
  end
end
