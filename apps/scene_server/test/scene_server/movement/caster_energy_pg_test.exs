defmodule SceneServer.Movement.CasterEnergyPgTest do
  use ExUnit.Case, async: false
  @moduletag :tmp_dir
  alias SceneServer.Movement.Player
  alias VoxelRegion.{World, OverlayLog}
  alias CharacterServer.Assets
  Code.require_file("../../support/cast_player.exs", __DIR__)
  Code.require_file("../../../../voxel_region/test/support/world_fixtures.exs", __DIR__)
  @cid 79001
  @catalog VoxelRegion.Magic.Catalog.published_path()
  @fixtures Path.expand("../../../../voxel_region/test/fixtures/combustion", __DIR__)
  @material "b1aca50376c972b4d40b75f19bc6fb36a535e897e0ae73223e8b0e52235aa3ec.json"
  @bolt_hex "020101000700010002000032000000000000010010006401001b06ce01001e7530010001002201002c00"

  test "真实入场按差额补满，目录查询、读条、相干度与重复订阅只认 PG", %{tmp_dir: root} do
    MmoTest.Database.start!()
    {:ok, _} = Assets.ensure_caster_state(@cid, 2_080_322_941)

    world =
      start_supervised!(
        {World,
         name: nil,
         root: root,
         observer: self(),
         source: VoxelRegion.TestSupport.Source,
         log: OverlayLog.Db,
         shard_id: "caster_entry",
         property_catalog_path: Path.join(@fixtures, @material),
         thermal_environment_path: Path.join(@fixtures, "environment-radiation.json"),
         magic_catalog_path: @catalog}
      )

    {:ok, _} = World.apply_edits(world, for(x <- 38..42, z <- 6..10, do: {{x, 8, z}, 11}))

    c = MmoTest.CastPlayer.join(world, root, @cid, 1, nil, combat())
    assert_receive {:mmo_voxel_bytes, _, <<0x83, 0::64, _::64, 5.0e6::float-64, _::binary>>}
    World.send_caster_state(world, @cid, 0, {self(), c.identity})
    assert is_list(World.beacon_directory(world, @cid))
    assert {:ok, %{caster: %{energy_j: 5_000_000.0, fail_step: 0}}} = spell(c, 0)
    assert %{energy_mj: 5_000_000_000, granted_j: 2_919_677.059} = Assets.caster_state(@cid)
    assert :sys.get_state(world).thermal.caster_granted_j == 2_919_677.059
    assert {:ok, %{outcome: nil, caster: %{energy_j: left}}} = spell(c, 1)
    assert left < 5_000_000.0
    assert Assets.caster_state(@cid).energy_mj == round(left * 1000)
    send(world, {:body_coherence, @cid, c.player, 0.8, self(), c.identity})
    assert_receive {:mmo_voxel_bytes, _, <<0x83, 0::64, _::64, ^left::float-64, _::binary>>}

    assert {:ok, %{energy_j: ^left}} =
             World.send_caster_state(world, @cid, 0, {self(), c.identity})

    assert :sys.get_state(world).caster_energy == %{}
    World.caster_map_entry(world, @cid, "map_entry:join:#{@cid}:1", self(), c.identity)
    assert {:ok, %{energy_j: ^left}} = World.caster_state(world, @cid)

    # 真实受击后断线留场，重挂新会话并重新发布基线。
    hit_player(c)
    assert {:ok, :lingering, _} = Player.begin_disconnect_linger(c.player)
    fresh = %{c.identity | session_epoch: 2}
    assert {:ok, _} = Player.reattach_linger(c.player, {fresh, self()})
    send(c.player, {:anchor, 0, c.updates, c.snapshot.content_version, c.snapshot})
    assert_receive {:wire, %MmoContracts.Session.SessionStart{identity: ^fresh}}
    Player.observe(c.player)
    assert {:ok, %{energy_j: ^left}} = World.caster_state(world, @cid)

    monitor = Process.monitor(c.player)
    assert :ok = Player.stop(c.player)
    assert_receive {:DOWN, ^monitor, :process, _, _}
    MmoTest.CastPlayer.join(world, root, @cid, 3, c.store, combat())
    assert {:ok, %{energy_j: 5.0e6}} = World.caster_state(world, @cid)
    assert_in_delta Assets.caster_state(@cid).granted_j, 2_919_677.059 + (5.0e6 - left), 1.0e-6
    assert :sys.get_state(world).thermal.caster_granted_j == Assets.caster_state(@cid).granted_j
  end

  defp combat do
    %{
      combat_scope: {{1.0, 1.0, 1.0}, {63.0, 20.0, 20.0}},
      legality_resolver: fn actor, target ->
        %{
          zone: %{security_tier: :null_sec, sovereign_id: nil},
          attacker: %{kind: actor.controller, cid: actor.cid},
          victim: %{kind: target.kind, id: target.id}
        }
      end
    }
  end

  defp hit_player(c) do
    {:ok, target} = GenServer.call(c.player, {:hit_context, nil})

    hit = %{
      key: {:caster_hit, 1},
      target: target,
      part: :torso,
      request_id: 10,
      actor: %{
        cid: 4001,
        controller: :player,
        identity: %{c.identity | session_epoch: 4001},
        life_generation: 1,
        position: target.position
      },
      impact: %{energy_j: 400.0, impulse_ns: 0.0, contact_kind: :blunt}
    }

    assert {:ok, _} = GenServer.call(c.player, {:receive_effect, hit})
  end

  Code.require_file("../../../../voxel_region/test/support/held_page_log.exs", __DIR__)
  Code.require_file("../../../../voxel_region/test/support/magic_world.exs", __DIR__)
  alias VoxelRegion.TestSupport.{HeldPageLog, MagicWorld}

  defp halo_world(root) do
    opts = [
      name: nil,
      world_profile: VoxelRegion.TestSupport.isolated_profile(),
      root: root,
      observer: self(),
      source: VoxelRegion.TestSupport.Source,
      log: HeldPageLog,
      clock: {MagicWorld.Clock, nil},
      property_catalog_path: Path.join(@fixtures, @material),
      thermal_environment_path: Path.join(@fixtures, "environment-radiation.json"),
      magic_catalog_path: @catalog
    ]

    w = start_supervised!({World, opts})

    {:ok, _} =
      World.apply_edits(w, [{{130, 8, 8}, 11} | for(x <- 38..42, z <- 6..10, do: {{x, 8, z}, 11})])

    :ok = World.compact(w)
    stop_supervised!(World)
    w = start_supervised!({World, opts})
    c = MmoTest.CastPlayer.join(w, root, @cid, 1, nil, combat())
    {:ok, _} = World.send_caster_state(w, @cid, 0, {self(), c.identity})
    hit_player(c)

    program =
      Enum.find(VoxelRegion.Magic.Catalog.load(@catalog).presets, &(&1.id == "halo_barrage")).program

    # x=128 时，首孔 y≈-0.48，第二孔 y≈0.38。只有第二孔穿过含作者样本的冷页。
    dx = 1.0 / :math.sqrt(1 + 0.118 * 0.118)
    shot = %{program: program, direction: {dx, -0.118 * dx, 0.0}}
    {w, c, shot}
  end

  for reconnect <- [:same, :fresh] do
    @tag :registration
    test "首发提交后先重接再登记，不恢复断线前的余发 #{reconnect}", %{tmp_dir: root} do
      {w, c, shot} = halo_world(root)
      gate = {HeldPageLog, HeldPageLog.open(root, World.content_version(w)), :commit}
      :persistent_term.put(gate, self())
      on_exit(fn -> :persistent_term.erase(gate) end)
      first = Task.async(fn -> spell(c, 1, shot) end)
      assert_receive {:committed, ^w, %{@cid => left}}, 5000

      current =
        try do
          assert {:ok, :lingering, _} = Player.begin_disconnect_linger(c.player)
          assert {:error, :cast_cancelled} = Task.await(first)

          if unquote(reconnect) == :fresh do
            fresh = rejoin(c)
            assert :sys.get_state(c.player).ready
            fresh
          else
            assert {:ok, _} = Player.reattach_linger(c.player, self())
            c
          end
        after
          send(w, :continue_commit)
        end

      snapshot = World.simulation_snapshot(w, [@cid], {{0, 0, 0}, {1, 1, 1}})
      assert map_size(snapshot.structures) == 1
      assert snapshot.volleys == %{}

      # 另覆盖撤销到达 World 前已寄出的旧登记。即便同身份已 ready 也不能恢复。
      shape = %{
        pattern: :halo,
        center: Player.eye_position(Player.observe(c.player).state.position),
        radius: 1.0
      }

      send(c.player, {:volley_origin, {c.identity, 2}, {shape, 6}, 0})
      assert :sys.get_state(current.player).volley_origin == nil
      assert {:ok, %{energy_j: energy}} = World.caster_state(w, @cid)
      assert round(energy * 1000) == left
      assert {:ok, %{outcome: nil}} = spell(current, 1, Map.put(shot, :client_intent_seq, 3))
      assert :sys.get_state(w).volleys[@cid].phase == :scheduled
    end
  end

  test "真实 Player 战斗留场撤销冷页中的第二孔，重接后可以再施", %{tmp_dir: root} do
    {w, c, shot} = halo_world(root)
    assert {:ok, %{caster: %{energy_j: left}}} = spell(c, 1, shot)
    box = {{0, 0, 0}, {1, 1, 1}}
    snapshot = fn -> World.simulation_snapshot(w, [@cid], box) end
    first = snapshot.().structures
    assert map_size(first) == 1
    ref = make_ref()
    :ok = World.canonical_snapshot_and_subscribe(w, box, self(), ref)
    assert_receive {:canonical_snapshot, ^ref, _}, 5000
    refute World.Pages.resident?(:sys.get_state(w), {0, {2, 0, 0}})
    gate = {HeldPageLog, HeldPageLog.open(root, World.content_version(w))}
    :persistent_term.put(gate, self())
    on_exit(fn -> :persistent_term.erase(gate) end)
    token = :sys.get_state(w).volleys[@cid].token
    send(w, {:volley_step, @cid, token})
    assert_receive {:holding_read, reader}, 3000

    try do
      assert :sys.get_state(w).volleys[@cid].phase == :ready
      assert {:ok, :lingering, _} = Player.begin_disconnect_linger(c.player)
      assert :sys.get_state(c.player).volley_origin == nil
      assert_receive {:canonical_delta, %{transaction: %{volleys: %{@cid => %{live: 0}}}}}, 2000
    after
      send(reader, :continue_read)
    end

    # 等待读取和准入队列都排空，避免把旧消息尚未执行误判为撤销成功。
    MagicWorld.await(fn ->
      World.stats(w).page_loads == 0 and World.admission_status(w).ready_count == 0
    end)

    assert snapshot.().volleys == %{}
    assert snapshot.().structures == first
    assert {:ok, %{energy_j: ^left}} = World.caster_state(w, @cid)
    assert {:ok, _} = spell(rejoin(c), 1, shot)
  end

  defp rejoin(c) do
    fresh = %{c.identity | session_epoch: 2}
    assert {:ok, _} = Player.reattach_linger(c.player, {fresh, self()})
    send(c.player, {:anchor, 0, c.updates, c.snapshot.content_version, c.snapshot})
    assert_receive {:wire, %MmoContracts.Session.SessionStart{identity: ^fresh} = start}
    Player.ready(c.player, fresh, start.baseline_transaction_seq, start.collision_revision)
    %{c | identity: fresh}
  end

  defp spell(c, action, extra \\ %{}) do
    request = %{
      action: action,
      client_intent_seq: action + 1,
      request_id: action + 1,
      logical_scene_id: 1,
      direction: {0.0, -1.0, 0.0},
      catalog_digest: :crypto.hash(:sha256, File.read!(@catalog)),
      micro: {0, 0, 0},
      granularity: 0,
      incarnation: 0,
      owner: {0, 0},
      material: 0,
      program: Base.decode16!(@bolt_hex, case: :lower)
    }

    ingress = %{
      caster_recipient: {self(), make_ref()},
      received_us: System.monotonic_time(:microsecond),
      clock_node: node()
    }

    tag = make_ref()
    Player.cast_spell(c.player, c.identity, Map.merge(request, extra), ingress, {self(), tag})
    assert_receive {^tag, result}, 10_000
    result
  end
end
