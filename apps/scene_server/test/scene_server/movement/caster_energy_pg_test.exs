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

    combat = %{
      combat_scope: {{1.0, 1.0, 1.0}, {63.0, 20.0, 20.0}},
      legality_resolver: fn actor, target ->
        %{
          zone: %{security_tier: :null_sec, sovereign_id: nil},
          attacker: %{kind: actor.controller, cid: actor.cid},
          victim: %{kind: target.kind, id: target.id}
        }
      end
    }

    c = MmoTest.CastPlayer.join(world, root, @cid, 1, nil, combat)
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
    MmoTest.CastPlayer.join(world, root, @cid, 3, c.store, combat)
    assert {:ok, %{energy_j: 5.0e6}} = World.caster_state(world, @cid)
    assert_in_delta Assets.caster_state(@cid).granted_j, 2_919_677.059 + (5.0e6 - left), 1.0e-6
    assert :sys.get_state(world).thermal.caster_granted_j == Assets.caster_state(@cid).granted_j
  end

  defp spell(c, action) do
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
    Player.cast_spell(c.player, c.identity, request, ingress, {self(), tag})
    assert_receive {^tag, result}, 10_000
    result
  end
end
