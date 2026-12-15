defmodule SceneServer.Movement.BodyCase do
  @moduledoc "只测试，使用真实 Player 初始化、身体存储替身和固定输入时间线。"
  use ExUnit.CaseTemplate

  using do
    quote do
      import SceneServer.Movement.BodyCase
      alias SceneServer.Movement.Player
      alias SceneServer.Body
    end
  end

  alias SceneServer.Body
  alias SceneServer.Movement.{Player, CollisionUpdates, InputSlots}
  alias SceneServer.Native.VoximMovement, as: Physics
  alias MmoContracts.{Session, Voxel}

  defmodule Clock do
    def now(_), do: 200_000
  end

  defmodule Sink do
    def reliable(pid, identity, purpose, event),
      do: send(pid, {:reliable, identity, purpose, event})

    def datagram(pid, identity, event), do: send(pid, {:datagram, identity, event})
  end

  defmodule Native do
    defdelegate new_world(), to: Physics
    defdelegate set_chunks(world, operations), to: Physics
    defdelegate kinematic_dv_bound(world), to: Physics
    defdelegate query_bounds(profile, state, impulse_dv_bound), to: Physics
    defdelegate query_bounds(profile, state, impulse_dv_bound, kinematic_dv_bound), to: Physics
    defdelegate constrain_travel(previous, next, travel), to: Physics
    defdelegate recover_geometry(world, profile, state, travel), to: Physics
    defdelegate recover_geometry(world, profile, state, travel, step_time_us), to: Physics

    def step_characters(world, profile, inputs) do
      send(self(), {:stepped, profile, inputs})
      Physics.step_characters(world, profile, inputs)
    end
  end

  def identity, do: %Session.Identity{session_epoch: 1, scene_id: 1, scene_epoch: 1}

  setup do
    store = start_supervised!({MmoTest.BodyStore, []})
    %{body_store: {MmoTest.BodyStore, store: store}}
  end

  def opts(body_store) do
    cells =
      for _z <- 0..15, y <- 0..15, _x <- 0..15, into: <<>>, do: <<if(y == 0, do: 1, else: 0)>>

    chunk = %Voxel.ChunkOccupancy{
      coord: {0, 0, 0},
      n: 16,
      scale_m: 1.0,
      origin_m: {0.0, 0.0, 0.0},
      cells: cells
    }

    snapshot = %Voxel.CanonicalSnapshot{
      content_version: 1,
      transaction_seq: 0,
      l0_min: {0, 0, 0},
      l0_max_exclusive: {1, 1, 1},
      chunks: [chunk],
      regions: []
    }

    updates = CollisionUpdates.new(Native) |> CollisionUpdates.initialize(snapshot)
    domain = {{-100.0, -100.0, -100.0}, {100.0, 100.0, 100.0}}

    config = %{
      streaming_radius: 0,
      bounds: domain,
      travel: domain,
      authority: domain,
      neighbours: [],
      profile: %{half_height: 0.9, radius: 0.35},
      profile_tuple:
        {0.35, 0.9, 8.0, 20.48, 20.0, 15.0, 8.0, 2.0, 0.35, 9.8, 7.0, 1.0, 0.2, 0.01,
         0.7812980937412168, 74.4, 0.6, 0.0058, 60.0}
    }

    [
      id: 20,
      body_store: body_store,
      epoch: 1,
      kind: 1,
      identity: identity(),
      scene: self(),
      gate: self(),
      replication: self(),
      scene_id: 1,
      scene_epoch: 1,
      sink: Sink,
      clock: {Clock, nil},
      time_origin: 0,
      time_mono_origin: 0,
      mono_origin: 0,
      updates: updates,
      config: config,
      content_version: 1,
      probe: {3.0, 4.0, 3.0}
    ]
  end

  def healthy_player(body_store) do
    {:ok, state} = Player.init(opts(body_store))

    %{
      state
      | state: %Session.State{
          position: {3.0, 1.91, 3.0},
          velocity: {8.0, 0.0, 0.0},
          grounded: 1,
          yaw: 0
        },
        origin: 1,
        tick: 10,
        simulation_tick: 8,
        simulation_revision: 1,
        baseline: {0, 1},
        ready: true,
        clock_ready: true,
        slots: %{InputSlots.new(identity(), 1) | processed_input_seq: 8},
        climate: %{"ambient_kelvin" => 293.15, "climate_zones" => []},
        body: Body.new()
    }
  end
end
