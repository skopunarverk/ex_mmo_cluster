defmodule MmoTest.SceneFixture do
  @moduledoc "只测试：真实 Scene、Player 与碰撞核，独占时钟、基底和身体存储替身。"
  import ExUnit.Assertions
  import ExUnit.Callbacks
  alias MmoContracts.{Session, Voxel}
  alias SceneServer.Movement.{Scene, Player}

  defmodule Clock do
    def now(ref), do: :atomics.get(ref, 1)
    def schedule(_, _, _), do: :ok
  end

  defmodule Source do
    use GenServer
    def start_link(snapshot), do: GenServer.start_link(__MODULE__, snapshot)
    def init(snapshot), do: {:ok, snapshot}

    def canonical_snapshot_and_subscribe(pid, _, subscriber, ref, _),
      do: GenServer.call(pid, {:snapshot, subscriber, ref})

    def handle_call({:snapshot, subscriber, ref}, _, snapshot) do
      send(subscriber, {:canonical_snapshot, ref, snapshot})
      {:reply, :ok, snapshot}
    end
  end

  def identity(epoch), do: %Session.Identity{session_epoch: epoch, scene_id: 1, scene_epoch: 7}

  def start_scene(tags) do
    profile =
      Path.expand("../../../../../Voxim/Docs/M0/fixtures/suite.json", __DIR__)
      |> File.read!()
      |> Jason.decode!()
      |> Map.fetch!("profile")
      |> Map.put("fixed_hz", 60)

    config = %{
      "schema" => "voxim-m1-demo-v1",
      "l0_min" => [-1, -1, -1],
      "l0_max_exclusive" => [1, 1, 1],
      "travel_min_m" => [-30.0, -30.0, -30.0],
      "travel_max_exclusive_m" => [30.0, 30.0, 30.0],
      "spawn_probes_m" => [[2.0, 10.0, 2.0], [3.0, 10.0, 2.0], [27.0, 10.0, 2.0]],
      "spawn_min_y_m" => -20.0,
      "profile" => profile
    }

    config =
      if tags[:transfer],
        do: %{
          config
          | "travel_max_exclusive_m" => [3.0, 30.0, 30.0],
            "spawn_probes_m" => [[2.0, 10.0, 2.0]]
        },
        else: config

    snapshot = %Voxel.CanonicalSnapshot{
      content_version: 9,
      transaction_seq: 0,
      l0_min: {-1, -1, -1},
      l0_max_exclusive: {1, 1, 1},
      chunks:
        for(
          x <- if(tags[:wide_floor], do: -1..1, else: 0..1),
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
    source = start_supervised!({Source, snapshot})
    store = start_supervised!({MmoTest.BodyStore, []})

    scene =
      start_supervised!(
        {Scene,
         [
           scene_id: 1,
           scene_epoch: 7,
           world_ref: source,
           world_api: Source,
           config: config,
           clock: {Clock, clock},
           body_store: {MmoTest.BodyStore, store: store}
         ]}
      )

    await(fn -> Scene.observe(scene).initialized end)
    %{scene: scene, clock: clock, config: config, source: source, store: store}
  end

  def join(ctx, who, id, name, kind, spawn \\ nil) do
    profile = %{MmoContracts.Relation.blank() | name: name}

    {:ok, player} =
      Scene.join(ctx.scene, who, %{id: id, kind: kind, profile: profile, spawn: spawn}, self())

    await(fn -> Scene.observe(ctx.scene).queue_length > 0 end)
    tick(ctx)
    assert_receive {:mmo_reliable, ^who, 1, %Session.SessionStart{} = start}, 2000
    {player, start}
  end

  def ready(ctx, who, player, start) do
    Player.time_probe(player, who, %Session.TimeProbe{request_id: 1, client_send_us: 0})
    Player.ready(player, who, start.baseline_transaction_seq, start.collision_revision)
    Player.observe(player)
    tick(ctx)

    await(fn ->
      Enum.any?(
        Scene.observe(ctx.scene).characters,
        &(&1.identity == who and Map.get(&1, :dialogue_available, false))
      )
    end)
  end

  def tick(ctx) do
    target = Scene.observe(ctx.scene).tick + 1
    :atomics.put(ctx.clock, 1, div(target * 1_000_000 + 59, 60))
    send(ctx.scene, :tick)
    await(fn -> Scene.observe(ctx.scene).tick == target end)
  end

  def await(predicate, attempts \\ 1000) do
    if predicate.() do
      :ok
    else
      assert attempts > 0
      Process.sleep(1)
      await(predicate, attempts - 1)
    end
  end
end
