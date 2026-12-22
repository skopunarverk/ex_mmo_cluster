defmodule MmoTest.CastPlayer do
  @moduledoc "只测试，真实 World 快照与 Player 入场。静止 Scene 时钟，Sink 替代网络。"
  import ExUnit.Assertions
  import ExUnit.Callbacks
  alias SceneServer.Movement.{Player, Scene, CollisionUpdates, Replication}
  alias MmoContracts.Session
  alias VoxelRegion.World
  @box {{0, 0, 0}, {1, 1, 1}}

  defmodule Clock do
    def now(_), do: 0
    def schedule(_, _, _), do: :ok
  end

  defmodule Sink do
    def reliable(pid, _, _, event), do: send(pid, {:wire, event})
    def datagram(_, _, _), do: :ok
    def close(_, _, _), do: :ok
  end

  def join(world, root, cid \\ 1001, epoch \\ 1, store \\ nil, options \\ %{}) do
    parent = self()

    spawn(fn ->
      ref = make_ref()
      :ok = World.canonical_snapshot_and_subscribe(world, @box, self(), ref)

      receive do
        {:canonical_snapshot, ^ref, snapshot} -> send(parent, {:fixture_snapshot, snapshot})
      end
    end)

    assert_receive {:fixture_snapshot, snapshot}, 10_000

    profile =
      File.read!(Path.expand("../../../../../Voxim/Docs/M0/fixtures/suite.json", __DIR__))
      |> Jason.decode!()
      |> Map.fetch!("profile")
      |> Map.put("fixed_hz", 60)

    config_path = Path.join(root, "movement.json")

    File.write!(
      config_path,
      Jason.encode!(%{
        schema: "voxim-m1-demo-v1",
        l0_min: [0, 0, 0],
        l0_max_exclusive: [1, 1, 1],
        travel_min_m: [1, 1, 1],
        travel_max_exclusive_m: [63, 20, 20],
        spawn_probes_m: [[40.5, 12, 8.5]],
        spawn_min_y_m: 6,
        profile: profile
      })
    )

    config = Scene.load_config!(config_path) |> Map.merge(options)

    updates =
      CollisionUpdates.new(SceneServer.Native.VoximMovement)
      |> CollisionUpdates.initialize(snapshot)

    store = store || start_supervised!({MmoTest.BodyStore, []})
    replication = start_supervised!({Replication, [sink: Sink]}, id: {Replication, epoch})
    identity = %Session.Identity{session_epoch: epoch, scene_id: 1, scene_epoch: 1}

    player =
      start_supervised!(
        {Player,
         [
           scene: self(),
           gate: self(),
           replication: replication,
           identity: identity,
           id: cid,
           epoch: epoch,
           kind: 0,
           slot: 0,
           probe: hd(config.probes),
           config: config,
           updates: updates,
           clock: {Clock, nil},
           time_origin: 0,
           time_mono_origin: 0,
           mono_origin: 0,
           sink: Sink,
           body_store: {MmoTest.BodyStore, store: store},
           scene_id: 1,
           scene_epoch: 1,
           content_version: snapshot.content_version,
           authority_ref: world
         ]},
        restart: :temporary
      )

    send(player, {:anchor, 0, updates, snapshot.content_version, snapshot})
    assert_receive {:wire, %Session.SessionStart{} = session}, 2_000
    Player.ready(player, identity, session.baseline_transaction_seq, session.collision_revision)
    assert {:ok, _} = Player.tool_context(player, identity)

    %{
      updates: updates,
      snapshot: snapshot,
      world: world,
      player: player,
      identity: identity,
      root: root,
      config: config,
      store: store
    }
  end
end
