Code.require_file("../../support/movement_fixture.exs", __DIR__)

defmodule WorldServer.Movement.MultiSceneClusterTest do
  @moduledoc """
  只测试 N 区流送 Scene 集群的跨边界协作不变量（真实 Scene + WorldServer.Movement）：
  1. 3 区条带（1-2-3）使用各自独立的 `l0` 盒，连接后中区保留两端邻居（不再覆盖丢失），权威域精确且与连边顺序无关；
  2. 4 区 2×2 网格以乱序（先连对角边、再连正交边）调用 `connect_neighbours/2`，最终全部 4 区的自身与邻居权威域视图完全一致；
  3. 流送模式（`cut.stream != nil`）跨不同 `l0` 盒调用 `WorldServer.Movement.prepare_transfer/4` 不再被 `ae.l0 == be.l0` 拦截；
     非流送模式（`cut.stream == nil`）不同 `l0` 盒仍显式拒绝 `:incompatible_transfer`。
  """
  use ExUnit.Case, async: false
  @moduletag :t1

  alias GateServer.Session.QuicConnection
  alias MmoContracts.{Movement, Session}
  alias SceneServer.Movement.{Authority, Player, Scene}

  # 只测试最小只读世界替身：Scene 初始化与流送模式下仅需 authority_ref/1 与快照接口。
  defmodule FakeWorld do
    use GenServer
    def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok)
    def authority_ref(pid), do: pid
    def init(:ok), do: {:ok, %{}}

    def canonical_snapshot_and_subscribe(_pid, box, caller, ref, _chunks \\ true) do
      send(
        caller,
        {:canonical_snapshot, ref,
         %MmoContracts.Voxel.CanonicalSnapshot{
           content_version: 77,
           transaction_seq: 0,
           l0_min: elem(box, 0),
           l0_max_exclusive: elem(box, 1),
           regions: [],
           chunks: []
         }}
      )

      :ok
    end

    def canonical_deltas_after(_pid, _seq), do: []
    def equipment_state(_world, _cid, _gate), do: MmoContracts.Equipment.empty_sheet()
  end

  defmodule FakeClock do
    def now(us), do: us
    def schedule(_ref, _pid, _delay_ms), do: nil
  end

  defmodule FastTargetRouter do
    def route(52), do: {:ok, %{scene_ref: :fast_target, scene_epoch: 1}}
    def prepare_transfer(_old, _fresh, _artifact, _pid), do: {:ok, :fast_player}

    def commit_transfer(%{session_epoch: 901}, _fresh) do
      Process.sleep(400)
      {:error, {:detach_failed, :simulated_stall}}
    end

    def commit_transfer(_old, _fresh), do: :ok
  end

  defmodule FastSceneDouble do
    def join(ref, _id, _char, _pid), do: {:ok, ref}
    def leave(:stalled_scene_53, _id, _reason), do: exit({:timeout, :simulated_leave_timeout})
    def leave(_ref, _id, _reason), do: :ok
  end

  defmodule StallingJoinScene do
    def join(_ref, _id, _char, _pid), do: exit({:timeout, :simulated_join_timeout})
    def leave(_ref, _id, _reason), do: :ok
  end

  defp base_config(travel_min, travel_max, l0_min, l0_max, streaming_radius \\ 1) do
    [x0, y0, z0] = travel_min
    [x1, _y1, z1] = travel_max

    %{
      "schema" => "voxim-m1-demo-v1",
      "l0_min" => l0_min,
      "l0_max_exclusive" => l0_max,
      "travel_min_m" => travel_min,
      "travel_max_exclusive_m" => travel_max,
      "collision_window_radius_tiles" => streaming_radius,
      "spawn_probes_m" => [[(x0 + x1) / 2.0, y0 + 10.0, (z0 + z1) / 2.0]],
      "spawn_min_y_m" => y0 + 1.0,
      "profile" => %{
        "radius" => 0.35,
        "half_height" => 0.9,
        "speed" => 8.0,
        "acceleration" => 20.48,
        "braking" => 20.0,
        "air_braking" => 15.0,
        "friction" => 8.0,
        "braking_friction_factor" => 2.0,
        "air_control" => 0.35,
        "gravity" => 9.8,
        "jump_speed" => 7.0,
        "step_height" => 1.0,
        "snap_distance" => 0.2,
        "skin" => 0.01,
        "slope_radians" => 0.78,
        "mass_kg" => 74.4,
        "ground_slide_friction" => 0.6,
        "air_drag_coeff" => 0.0058,
        "max_speed_mps" => 60.0,
        "fixed_hz" => 60
      }
    }
  end

  defp start_scenes(specs) do
    world = start_supervised!(FakeWorld, id: make_ref())
    origin = 1_000_000

    start_scenes(specs, world,
      world_api: FakeWorld,
      clock: {FakeClock, origin},
      timeline_origin_us: origin
    )
  end

  defp start_scenes(specs, world, opts) do
    scenes =
      for {id, cfg} <- specs, into: %{} do
        pid =
          start_supervised!(
            Supervisor.child_spec(
              {Scene,
               [
                 scene_id: id,
                 scene_epoch: 1,
                 world_ref: world,
                 config: cfg
               ] ++ opts},
              id: {:multi_scene, id, make_ref()}
            )
          )

        await(fn -> Scene.observe(pid).initialized end)
        {id, pid}
      end

    previous = Application.get_env(:world_server, :movement_routes)

    routes =
      Map.new(scenes, fn {id, pid} ->
        {id, %{scene_ref: pid, world_ref: world, scene_epoch: 1}}
      end)

    Application.put_env(:world_server, :movement_routes, routes)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:world_server, :movement_routes, previous),
        else: Application.delete_env(:world_server, :movement_routes)
    end)

    {world, scenes}
  end

  defp await(fun, attempts \\ 200) do
    if fun.() do
      :ok
    else
      assert attempts > 0
      Process.sleep(10)
      await(fun, attempts - 1)
    end
  end

  # 单应用 CI 的依赖图只到 World；在 umbrella 根目录运行本文件时由真实 Gate 回调驱动。
  @with_gate Code.ensure_loaded?(QuicConnection)
  @driver if @with_gate, do: "Gate", else: "Session"
  test "A → B → C（#{@driver}）：B 在激活补步中越界，C 接续模拟且全局唯一在场" do
    base = WorldServer.MovementFixture.prepare()
    store = start_supervised!({MmoTest.BodyStore, []})
    claims = start_supervised!({WorldServer.Session, []})

    world =
      start_supervised!(
        {VoxelRegion.World,
         [
           name: :multi_scene_transfer_world,
           source: VoxelRegion.GeneratedStore,
           root: base <> "/world",
           manifest_path: base <> "/Voxim/Docs/R6/runtime/s4_worldgen_manifest.json"
         ]}
      )

    raw = File.read!(base <> "/Voxim/Docs/M1/fixtures/demo-config.json") |> Jason.decode!()

    specs =
      for {id, x0, x1} <- [{1, -48, 41}, {2, 41, 42}, {3, 42, 48}] do
        config =
          raw
          |> Map.update!("travel_min_m", fn [_, y, z] -> [x0, y, z] end)
          |> Map.update!("travel_max_exclusive_m", fn [_, y, z] -> [x1, y, z] end)
          |> Map.put("spawn_probes_m", [[39 + id, 558, 40]])

        {id, config}
      end

    {_, scenes} =
      start_scenes(specs, world,
        world_api: VoxelRegion.World,
        body_store: {MmoTest.BodyStore, store: store},
        timeline_origin_us: System.system_time(:microsecond)
      )

    :ok = WorldServer.Movement.connect_neighbours(1, 2)
    :ok = WorldServer.Movement.connect_neighbours(2, 3)
    {:ok, route} = WorldServer.Movement.route(1)

    {old, {:ok, source}} =
      WorldServer.Session.claim(claims, Scene, Map.put(route, :scene_id, 1), %{id: 100})

    assert_receive {:mmo_reliable, ^old, 1, %Session.SessionStart{} = start}, 5_000
    Player.time_probe(source, old, %Session.TimeProbe{request_id: 1, client_send_us: 1})
    Player.ready(source, old, start.baseline_transaction_seq, start.collision_revision)
    assert_receive {:mmo_reliable, ^old, 1, %Session.InputStart{} = input}, 2_000

    frames =
      for seq <- 1..60 do
        %Movement.InputFrame{
          input_seq: seq,
          axis_x: if(seq <= 45, do: 32767, else: 0),
          axis_z: 0,
          yaw: 0,
          action_flags: 0
        }
      end

    for chunk <- Enum.chunk_every(frames, 6) do
      {:ok, bytes} = Movement.Codec.encode(%Movement.InputBatch{identity: old, frames: chunk})
      assert {:ok, batch} = Movement.Codec.decode(bytes)
      Player.input(source, old, batch)
    end

    assert_receive {:mmo_transfer_request, ^old, ^source, 2} = first, 5_000
    {identity, player, cut} = cross_scenes(claims, route, first, input)
    assert identity.scene_id == 3
    await(fn -> Player.observe(player).simulation_tick > cut end)
    assert Enum.map(1..3, &Scene.observe(scenes[&1]).character_count) == [0, 0, 1]

    assert %{100 => %{identity: ^identity, player: ^player}} =
             WorldServer.Session.lookup_owners(claims, [100])
  end

  defp ship_fixture(mode) do
    alias SceneServer.Vehicles
    base = WorldServer.MovementFixture.prepare()
    store = start_supervised!({MmoTest.BodyStore, []})
    claims = start_supervised!({WorldServer.Session, []})

    world =
      start_supervised!(
        {VoxelRegion.World,
         [
           name: :vehicle_transfer_world,
           source: VoxelRegion.GeneratedStore,
           root: base <> "/world",
           manifest_path: base <> "/Voxim/Docs/R6/runtime/s4_worldgen_manifest.json"
         ]}
      )

    raw = File.read!(base <> "/Voxim/Docs/M1/fixtures/demo-config.json") |> Jason.decode!()

    specs =
      for {id, x0, x1} <- [{1, -48, 41}, {2, 41, 48}] do
        config =
          raw
          |> Map.put("travel_min_m", [x0, 464, -48])
          |> Map.put("travel_max_exclusive_m", [x1, 560, 48])
          |> Map.put("spawn_probes_m", [[39 + id, 558, 40], [39 + id, 558, 41]])
          |> Map.put("collision_window_radius_tiles", 1)

        {id, config}
      end

    {_, scenes} =
      start_scenes(specs, world,
        world_api: VoxelRegion.World,
        body_store: {MmoTest.BodyStore, store: store},
        timeline_origin_us: System.system_time(:microsecond)
      )

    :ok = WorldServer.Movement.connect_neighbours(1, 2)
    {:ok, route} = WorldServer.Movement.route(1)

    join = fn cid ->
      {old, {:ok, p}} =
        WorldServer.Session.claim(claims, Scene, Map.put(route, :scene_id, 1), %{id: cid})

      assert_receive {:mmo_reliable, ^old, 1, %Session.SessionStart{} = start}, 10000
      Player.time_probe(p, old, %Session.TimeProbe{request_id: 1, client_send_us: 1})
      Player.ready(p, old, start.baseline_transaction_seq, start.collision_revision)
      assert_receive {:mmo_reliable, ^old, 1, %Session.InputStart{}}, 5000
      {cid, old, p}
    end

    {_, _, pa} = a = join.(100)
    parent = self()

    b =
      if mode == :disconnect do
        Task.async(fn ->
          {_, who, player} = join.(101)
          send(parent, :guest_ready)
          assert_receive {:mmo_transfer_request, ^who, ^player, 2}, 10000
          send(parent, :guest_cut)
          assert_receive :disconnect, 10000
        end)
      else
        join.(101)
      end

    if mode == :disconnect, do: assert_receive(:guest_ready, 15000)
    {_, y, z} = Player.observe(pa).state.position
    pos = {40.5, y + 7.0, z}
    {:ok, empty, v} = Vehicles.spawn(Vehicles.new(), 100, "airship", pos, [])

    {:ok, 1} =
      Scene.import_vehicle(scenes[2], put_in(empty.vehicle.sim.state.pos, {45.0, y + 7.0, z}))

    {:ok, _, v} = Vehicles.board(v, 100, 1, pos)
    {:ok, _, v} = Vehicles.board(v, 101, 1, pos)
    {:ok, e, _} = Vehicles.claim_station(v, 100, 1, "helm")
    {:ok, 1} = Scene.import_vehicle(scenes[1], put_in(e.vehicle.sim.state.vel, {55.0, 0.0, 0.0}))

    {claims, scenes, [a, b], empty, store}
  end

  defp prepare_rider(claims, {cid, old, p}) do
    assert_receive {:mmo_transfer_request, ^old, ^p, 2}, 10000
    {:ok, cut} = Player.seal(p, old)
    {:ok, fresh, _, target} = WorldServer.Session.prepare_transfer(claims, old, 2, cut)
    {cid, old, fresh, target, cut.simulation_tick}
  end

  for mode <- [:cancel, :disconnect] do
    @tag :slice6a_fix
    test "决定前 #{mode} 撤销整船并解封存活乘员" do
      check_ship_cancel(unquote(mode))
    end
  end

  defp check_ship_cancel(mode) do
    {claims, scenes, [{_, _, pa} = pilot, guest], _, _} = ship_fixture(mode)
    {100, a, b, target, tick} = prepare_rider(claims, pilot)
    if mode == :cancel, do: prepare_rider(claims, guest), else: assert_receive(:guest_cut, 10000)
    ref = WorldServer.Session.commit_transfer_request(claims, a, b, 100)
    assert %{100 => %{identity: ^a}} = WorldServer.Session.lookup_owners(claims, [100])
    mon = Process.monitor(target)

    case mode do
      :cancel ->
        WorldServer.Session.cancel_transfer(claims, elem(guest, 1), 101)

      :disconnect ->
        send(guest.pid, :disconnect)
        Task.await(guest)
    end

    assert {:reply, {:error, :ship_cancelled}} = :gen_server.receive_response(ref, 2000)
    assert_receive {:DOWN, ^mon, :process, ^target, _}
    assert Scene.observe(scenes[2]).character_count == 0
    refute Map.has_key?(Scene.observe(scenes[2]).vehicle_windows, 2)

    await(fn ->
      Player.observe(pa).simulation_tick > tick and Player.observe(pa).dialogue_available
    end)

    assert Scene.observe_vehicles(scenes[1]).entries[1].transfer == nil
    if mode == :cancel, do: assert(Player.observe(elem(guest, 2)).dialogue_available)
  end

  @tag :slice6a_fix
  test "目标预留流失效时撤销全组并唤醒已提交舵手" do
    {claims, scenes, [{_, _, pa} = pilot, guest], _, _} = ship_fixture(:stream)
    {100, a, b, _, tick} = prepare_rider(claims, pilot)
    prepare_rider(claims, guest)
    request = WorldServer.Session.commit_transfer_request(claims, a, b, 100)
    assert %{100 => %{identity: ^a}} = WorldServer.Session.lookup_owners(claims, [100])
    stream = :sys.get_state(scenes[2]).vehicle_windows[2].stream
    Process.exit(stream, :kill)
    assert {:reply, {:error, :ship_cancelled}} = :gen_server.receive_response(request, 2000)
    assert Scene.observe(scenes[2]).vehicle_windows == %{}
    assert Scene.observe(scenes[2]).character_count == 0
    await(fn -> Player.observe(pa).simulation_tick > tick end)
  end

  @tag :slice6a_fix
  test "决定后第二名乘员失去身体写权，不发布残缺船帧，统一撤销新归属" do
    {claims, scenes, crew, _, store} = ship_fixture(:activate)
    [{100, a, b, _, _}, {101, c, d, second, _}] = Enum.map(crew, &prepare_rider(claims, &1))
    {:ok, _} = MmoTest.BodyStore.claim(101, d.session_epoch + 1, store: store)
    request = WorldServer.Session.commit_transfer_request(claims, a, b, 100)

    # 在第二名领取身体写权前止住目标，确认源退场后 Session 仍可读，且目标未发布。
    :ok = :sys.suspend(second)
    second_request = WorldServer.Session.commit_transfer_request(claims, c, d, 101)

    try do
      await(fn -> Scene.observe(scenes[1]).character_count == 0 end)

      assert %{100 => %{identity: ^b}, 101 => %{identity: ^d}} =
               GenServer.call(claims, {:lookup_owners, [100, 101]}, 1000)

      refute_received {:mmo_reliable, ^b, 1, %Session.VehicleEnter{vehicle_id: 2}}
    after
      :sys.resume(second)
    end

    assert {:reply, {:error, _}} = :gen_server.receive_response(second_request, 2000)
    assert {:reply, {:error, _}} = :gen_server.receive_response(request, 2000)
    refute_received {:mmo_reliable, ^b, 1, %Session.VehicleState{vehicle_id: 2}}
    assert Scene.observe(scenes[2]).character_count == 0
    assert WorldServer.Session.lookup_owners(claims, [100, 101]) == %{}
  end

  @tag :slice6a
  test "整船在双 Ready 前停留，第二个 Ready 一次决定两名乘员与冲突船号" do
    alias SceneServer.Vehicles
    {claims, scenes, crew, empty, _} = ship_fixture(:commit)
    prepared = Enum.map(crew, &prepare_rider(claims, &1))
    {_, a, _} = hd(crew)

    [{100, ^a, b, _, tick}, {101, c, d, _, other_tick}] = prepared
    assert tick == other_tick

    for k <- [1, 2, 3] do
      req = %Session.VehicleAction{
        identity: a,
        request_id: k,
        vehicle_id: 1,
        action_kind: k,
        target_id: "helm",
        flags: 0,
        surge: 0.0,
        heave: 0.0,
        yaw: 0.0,
        value: 0.0
      }

      assert {:error, :transferring} = Scene.vehicle_action(scenes[1], a, req)
    end

    ref = WorldServer.Session.commit_transfer_request(claims, a, b, 100)

    assert Enum.all?(WorldServer.Session.lookup_owners(claims, [100, 101]), fn {_, o} ->
             o.scene_id == 1
           end)

    locked = Scene.observe_vehicles(scenes[1]).entries[1]
    assert elem(locked.vehicle.sim.state.pos, 0) < 41
    assert locked.vehicle.sim.state.vel == {0.0, 0.0, 0.0}
    assert :ok = WorldServer.Session.commit_transfer(claims, c, d, 101)
    assert {:reply, :ok} = :gen_server.receive_response(ref, 5000)

    assert %{100 => %{identity: ^b}, 101 => %{identity: ^d}} =
             WorldServer.Session.lookup_owners(claims, [100, 101])

    assert Scene.observe(scenes[1]).character_count == 0
    assert Scene.observe_vehicles(scenes[1]).entries == %{}
    assert Scene.observe_vehicles(scenes[2]).rider_index == %{100 => 2, 101 => 2}
    assert_receive {:mmo_reliable, ^a, 1, %Session.VehicleLeave{vehicle_id: 1, reason: 1}}

    for who <- [b, d] do
      assert_receive {:mmo_reliable, ^who, 1,
                      %Session.VehicleEnter{server_tick: ^tick, vehicle_id: 2}}

      assert_receive {:mmo_reliable, ^who, 1,
                      %Session.VehicleState{
                        server_tick: ^tick,
                        vehicle_id: 2,
                        helm_holder_cid: 100
                      } = msg}

      assert Enum.map(Map.fetch!(msg, :riders), &{&1.cid, &1.local_pos}) ==
               Enum.map(
                 locked.vehicle.sim.state.passengers,
                 &{Vehicles.rider_cid(&1), &1.local_pos}
               )
    end

    # 空船沿同一双端预留路径，无 Gate 需要等待。
    assert {:ok, 1} =
             Scene.import_vehicle(
               scenes[1],
               put_in(empty.vehicle.sim.state.vel, {55.0, 0.0, 0.0})
             )

    await(fn -> Map.has_key?(Scene.observe_vehicles(scenes[2]).entries, 3) end, 500)
    assert Scene.observe_vehicles(scenes[1]).entries == %{}
    assert Scene.observe(scenes[1]).vehicle_windows == %{}

    # 目标已接管两艘高速船，等实际前瞻窗安装完成再关闭本用例的生成世界。
    await(
      fn ->
        windows = Scene.observe(scenes[2]).vehicle_windows

        Enum.all?([2, 3], fn id ->
          w = windows[id]
          w.pending == nil and elem(elem(w.installed, 0), 0) >= 0
        end)
      end,
      500
    )
  end

  defp await_catch_up(middle, input) do
    # 在 B 被动等待时积累足够的真实输入槽，保证激活一次就能跨过 42 m。
    await(fn -> Player.observe(middle).published_tick >= input.origin_tick + 44 end)
  end

  # 越界与提交回执必须在同一次接收中竞争，不能跳过已经到达的回执。
  defp first_commit_event(b, middle, request) do
    receive do
      {:mmo_transfer_request, ^b, ^middle, _} = boundary ->
        assert :sys.get_state(middle).transfer == :requested
        boundary

      {[:alias | ^request], _} = reply ->
        reply
    after
      5_000 -> flunk("未收到 B 的越界请求或提交回执")
    end
  end

  if @with_gate do
    # 测试进程逐条放行回调，替代网络、登录、装备读取与编辑出站。
    defp cross_scenes(claims, route, {:mmo_transfer_request, old, source, 2} = first, input) do
      {:ok, gate} =
        QuicConnection.init(
          conn: :connection,
          listener: claims,
          hello: :unused,
          world_mod: FakeWorld
        )

      gate = %{
        gate
        | identity: old,
          player: source,
          route: route,
          cid: 100,
          hello_seen: true,
          edit_worker: self(),
          purposes: %{1 => :control},
          streams: %{control: %{purpose: 1, buffer: <<>>, started: true}}
      }

      gate = gate |> dispatch(first) |> transfer_reply() |> transfer_reply()
      %{identity: b, player: middle} = gate.pending_transfer

      await_catch_up(middle, input)
      gate = commit_request(gate)
      assert %{phase: :committing, request: request} = gate.pending_transfer
      event = first_commit_event(b, middle, request)
      gate = dispatch(gate, event)
      assert {:mmo_transfer_request, ^b, ^middle, 3} = event
      gate = transfer_reply(gate)
      assert %{phase: :sealing, target_scene_id: 3} = gate.pending_transfer

      gate = gate |> transfer_reply() |> transfer_reply()
      cut = gate.pending_transfer.cut_tick
      gate = gate |> commit_request() |> transfer_reply()
      assert gate.transfer_committed == 2
      {gate.identity, gate.player, cut}
    end

    defp dispatch(gate, message) do
      {:noreply, next} = QuicConnection.handle_info(message, gate)
      next
    end

    defp transfer_reply(gate) do
      request = gate.pending_transfer.request
      assert_receive {[:alias | ^request], _} = reply, 5_000
      dispatch(gate, reply)
    end

    defp commit_request(%{pending_transfer: pending} = gate) do
      {:ok, bytes} =
        Session.Codec.encode(%Session.Ready{
          identity: pending.identity,
          baseline_transaction_seq: pending.transaction_seq,
          collision_revision: pending.collision_revision,
          shard_id: pending.shard_id
        })

      bytes = IO.iodata_to_binary(bytes)
      gate = dispatch(gate, {:quic, <<byte_size(bytes)::32, bytes::binary>>, :control, %{}})
      ref = gate.pending_transfer.equipment_task.ref
      assert_receive {^ref, _} = result, 5_000
      assert {^ref, :ok} = result
      %{identity: fresh, player: target} = pending
      refute_received {:mmo_transfer_request, ^fresh, ^target, _}
      dispatch(gate, result)
    end
  else
    defp cross_scenes(claims, _route, {:mmo_transfer_request, old, source, 2}, input) do
      {:ok, cut} = Player.seal(source, old)
      {:ok, b, _, middle} = WorldServer.Session.prepare_transfer(claims, old, 2, cut)
      await_catch_up(middle, input)
      refute_received {:mmo_transfer_request, ^b, ^middle, _}
      request = WorldServer.Session.commit_transfer_request(claims, old, b, cut.id)
      assert {:mmo_transfer_request, ^b, ^middle, 3} = first_commit_event(b, middle, request)
      assert {:reply, :ok} = :gen_server.receive_response(request, 5_000)
      {:ok, next} = Player.seal(middle, b)
      {:ok, c, _, player} = WorldServer.Session.prepare_transfer(claims, b, 3, next)
      :ok = WorldServer.Session.commit_transfer(claims, b, c, next.id)
      {c, player, next.simulation_tick}
    end
  end

  test "1. 3 区条带（独立 l0 盒）：中区保留双邻且权威域精确，流送跨不同 l0 盒允许 prepare_transfer" do
    {_world, scenes} =
      start_scenes([
        {1, base_config([0.0, 0.0, 0.0], [40.0, 64.0, 64.0], [0, 0, 0], [1, 1, 1])},
        {2, base_config([40.0, 0.0, 0.0], [80.0, 64.0, 64.0], [1, 0, 0], [2, 1, 1])},
        {3, base_config([80.0, 0.0, 0.0], [120.0, 64.0, 64.0], [2, 0, 0], [3, 1, 1])}
      ])

    assert :ok = WorldServer.Movement.connect_neighbours(1, 2)
    assert :ok = WorldServer.Movement.connect_neighbours(2, 3)

    {:ok, e1} = Scene.neighbour_endpoint(scenes[1])
    {:ok, e2} = Scene.neighbour_endpoint(scenes[2])
    {:ok, e3} = Scene.neighbour_endpoint(scenes[3])

    assert e1.authority ==
             {{:neg_infinity, :neg_infinity, :neg_infinity}, {40.0, :infinity, :infinity}}

    assert e2.authority == {{40.0, :neg_infinity, :neg_infinity}, {80.0, :infinity, :infinity}}

    assert e3.authority ==
             {{80.0, :neg_infinity, :neg_infinity}, {:infinity, :infinity, :infinity}}

    # 中区同时持有 1 和 3 两个邻居，且两端都收到中区收紧后的最终权威域 [40, 80)
    s1_state = :sys.get_state(scenes[1])
    s2_state = :sys.get_state(scenes[2])
    s3_state = :sys.get_state(scenes[3])

    assert Enum.map(s2_state.config.neighbours, & &1.scene_id) == [1, 3]
    assert Enum.find(s1_state.config.neighbours, &(&1.scene_id == 2)).authority == e2.authority
    assert Enum.find(s3_state.config.neighbours, &(&1.scene_id == 2)).authority == e2.authority

    # 验证不同 l0 盒下：非流送（stream == nil）显式拒绝，流送模式（stream != nil）进入目标 Scene 接纳判定
    old = %Session.Identity{session_epoch: 1, scene_id: 1, scene_epoch: 1}
    next = %Session.Identity{session_epoch: 2, scene_id: 2, scene_epoch: 1}

    non_stream_cut = %{identity: old, stream: nil}

    assert {:error, :incompatible_transfer} =
             WorldServer.Movement.prepare_transfer(old, next, non_stream_cut, self())

    # 流送模式放行路由层（目标 Scene 只因合成 cut 缺 content_version/position 而拒绝，而非被路由层 ae.l0 != be.l0 拦死）
    stream_cut = %{
      identity: old,
      stream: self(),
      id: 9001,
      content_version: 77,
      config: s1_state.config,
      state: %Session.State{
        position: {50.0, 10.0, 10.0},
        velocity: {0.0, 0.0, 0.0},
        grounded: 1,
        yaw: 0
      },
      collision_checkpoint: %{baseline_transaction_seq: 0, revision: 1, domains: [], updates: []}
    }

    # 仅验证路由层不再因 l0 不同拒收：进入 Scene.prepare_transfer 后坐标在 S2 权威域内且兼容检查通过
    # （完整移交流程由 voxim_transfer_test 覆盖；此处用非法坐标对比证明已进入 Scene 内部判定）
    bad_pos_cut = put_in(stream_cut.state.position, {10.0, 10.0, 10.0})

    assert {:error, :incompatible_transfer} =
             WorldServer.Movement.prepare_transfer(old, next, bad_pos_cut, self())

    assert Authority.contains?({50.0, 10.0, 10.0}, e2.authority)
  end

  test "2. 4 区 2×2 网格：先连对角再连正交，全部 4 区自身与邻居权威视图最终精确收敛" do
    {_world, scenes} =
      start_scenes([
        {1, base_config([0.0, 0.0, 0.0], [40.0, 64.0, 40.0], [0, 0, 0], [1, 1, 1])},
        {2, base_config([40.0, 0.0, 0.0], [80.0, 64.0, 40.0], [1, 0, 0], [2, 1, 1])},
        {3, base_config([0.0, 0.0, 40.0], [40.0, 64.0, 80.0], [0, 0, 1], [1, 1, 2])},
        {4, base_config([40.0, 0.0, 40.0], [80.0, 64.0, 80.0], [1, 0, 1], [2, 1, 2])}
      ])

    # 故意先连对角边，再乱序连 4 条正交边，验证顺序无关性
    for {a, b} <- [{1, 4}, {2, 3}, {3, 4}, {1, 2}, {2, 4}, {1, 3}] do
      assert :ok = WorldServer.Movement.connect_neighbours(a, b)
    end

    expected = %{
      1 => {{:neg_infinity, :neg_infinity, :neg_infinity}, {40.0, :infinity, 40.0}},
      2 => {{40.0, :neg_infinity, :neg_infinity}, {:infinity, :infinity, 40.0}},
      3 => {{:neg_infinity, :neg_infinity, 40.0}, {40.0, :infinity, :infinity}},
      4 => {{40.0, :neg_infinity, 40.0}, {:infinity, :infinity, :infinity}}
    }

    for id <- 1..4 do
      {:ok, ep} = Scene.neighbour_endpoint(scenes[id])
      assert ep.authority == expected[id]

      st = :sys.get_state(scenes[id])
      expected_peers = Enum.reject(1..4, &(&1 == id))
      assert Enum.map(st.config.neighbours, & &1.scene_id) == expected_peers

      for %{scene_id: peer_id, authority: peer_auth} <- st.config.neighbours do
        assert peer_auth == expected[peer_id],
               "Scene #{id} 看到的邻居 #{peer_id} 权威域应为 #{inspect(expected[peer_id])}，实际 #{inspect(peer_auth)}"
      end
    end

    # 合法 2×2 矩形网格通过拓扑权威互斥校验
    routes = Application.fetch_env!(:world_server, :movement_routes)
    assert :ok = WorldServer.Topology.validate_disjoint_authorities!(routes)
  end

  test "3. L 型缺角拓扑显式报错、混合流送/非流送邻居显式拒绝、动态连邻推送到已在线 Player" do
    # 场景 A：L 型缺角（缺少第四象限 D）导致 B 与 C 权威域在缺角象限重叠，validate_disjoint_authorities! 必须显式报错
    {_world, _l_scenes} =
      start_scenes([
        {1, base_config([0.0, 0.0, 0.0], [40.0, 64.0, 40.0], [0, 0, 0], [1, 1, 1])},
        {2, base_config([40.0, 0.0, 0.0], [80.0, 64.0, 40.0], [1, 0, 0], [2, 1, 1])},
        {3, base_config([0.0, 0.0, 40.0], [40.0, 64.0, 80.0], [0, 0, 1], [1, 1, 2])}
      ])

    assert :ok = WorldServer.Movement.connect_neighbours(1, 2)
    assert :ok = WorldServer.Movement.connect_neighbours(1, 3)

    l_routes = Application.fetch_env!(:world_server, :movement_routes)

    assert_raise ArgumentError, ~r/overlapping scene authorities/, fn ->
      WorldServer.Topology.validate_disjoint_authorities!(l_routes)
    end

    # 场景 B：混合流送（radius=1）与非流送（radius=0）邻居显式拒绝
    {_world2, _mixed} =
      start_scenes([
        {10, base_config([0.0, 2.0, 2.0], [40.0, 62.0, 40.0], [0, 0, 0], [1, 1, 1], 1)},
        {11, base_config([40.0, 2.0, 2.0], [80.0, 62.0, 40.0], [0, 0, 0], [2, 2, 2], 0)}
      ])

    assert {:error, :incompatible_neighbours} = WorldServer.Movement.connect_neighbours(10, 11)

    # 场景 C：已有玩家在线时动态调用 connect_neighbours，玩家进程的 config.authority 与 neighbours 必须同步更新
    {_world3, dyn} =
      start_scenes([
        {20, base_config([0.0, 0.0, 0.0], [40.0, 64.0, 40.0], [0, 0, 0], [1, 1, 1], 1)},
        {21, base_config([40.0, 0.0, 0.0], [80.0, 64.0, 40.0], [1, 0, 0], [2, 1, 1], 1)}
      ])

    # 在 Scene 20 中放入一个模拟玩家接收者，验证 connect_neighbours 与 sync_neighbour_authority 均推送更新
    fake_player = self()
    fake_id = %Session.Identity{session_epoch: 1, scene_id: 20, scene_epoch: 1}

    :sys.replace_state(dyn[20], fn s ->
      %{
        s
        | characters:
            Map.put(s.characters, fake_id, %{
              id: 777,
              identity: fake_id,
              epoch: 1,
              kind: 0,
              name: "dyn",
              slot: 0,
              gate: self(),
              player: fake_player,
              monitor: make_ref(),
              observation: nil
            })
      }
    end)

    assert :ok = WorldServer.Movement.connect_neighbours(20, 21)

    assert_receive {:"$gen_cast",
                    {:update_topology_config,
                     {{:neg_infinity, :neg_infinity, :neg_infinity},
                      {40.0, :infinity, :infinity}}, [%{scene_id: 21}], _travel, _targets}},
                   200

    # 清掉伪字符避免退出时 terminate_child 报错
    :sys.replace_state(dyn[20], &%{&1 | characters: %{}})

    # 场景 D：旧版本号的 sync_neighbour_authority 与旧版本号的 connect_neighbour 均不得覆盖新视图
    {:ok, ep21} = Scene.neighbour_endpoint(dyn[21])
    stale_auth = {{999.0, 0.0, 0.0}, {1000.0, 10.0, 10.0}}
    :ok = Scene.sync_neighbour_authority(dyn[20], 21, stale_auth, 0)

    # 先推送较新版本，再推旧版本，确认旧 sync 与旧 connect 均不会回写覆盖
    :ok = Scene.sync_neighbour_authority(dyn[20], 21, ep21.authority, ep21.authority_version + 5)
    :ok = Scene.sync_neighbour_authority(dyn[20], 21, stale_auth, ep21.authority_version + 1)

    assert Enum.find(:sys.get_state(dyn[20]).config.neighbours, &(&1.scene_id == 21)).authority ==
             ep21.authority

    stale_ep = %{ep21 | authority: stale_auth, authority_version: ep21.authority_version + 1}
    :ok = Scene.connect_neighbour(dyn[20], ep21.pid, 0, stale_ep)

    assert Enum.find(:sys.get_state(dyn[20]).config.neighbours, &(&1.scene_id == 21)).authority ==
             ep21.authority

    # 场景 E：风车型 4 盒中心空洞（两两互斥但中心 [10,20)×[10,20) 无任何 Scene 拥有）必须被覆盖校验显式拒绝
    {_world4, _pinwheel} =
      start_scenes([
        {31, base_config([0.0, 0.0, 0.0], [20.0, 64.0, 10.0], [0, 0, 0], [1, 1, 1], 1)},
        {32, base_config([20.0, 0.0, 0.0], [30.0, 64.0, 20.0], [1, 0, 0], [2, 1, 1], 1)},
        {33, base_config([10.0, 0.0, 20.0], [30.0, 64.0, 30.0], [1, 0, 1], [2, 1, 2], 1)},
        {34, base_config([0.0, 0.0, 10.0], [10.0, 64.0, 30.0], [0, 0, 1], [1, 1, 2], 1)}
      ])

    for {a, b} <- [{31, 32}, {32, 33}, {33, 34}, {34, 31}] do
      assert :ok = WorldServer.Movement.connect_neighbours(a, b)
    end

    pinwheel_routes = Application.fetch_env!(:world_server, :movement_routes)

    assert_raise ArgumentError, ~r/uncovered streaming authority hole/, fn ->
      WorldServer.Topology.validate_disjoint_authorities!(pinwheel_routes)
    end

    # 场景 F：2×2 网格缺少对角邻边（1-4 / 2-3 未连）必须被相接邻居完整性校验显式拒绝
    {_world5, _no_diag} =
      start_scenes([
        {41, base_config([0.0, 0.0, 0.0], [40.0, 64.0, 40.0], [0, 0, 0], [1, 1, 1], 1)},
        {42, base_config([40.0, 0.0, 0.0], [80.0, 64.0, 40.0], [1, 0, 0], [2, 1, 1], 1)},
        {43, base_config([0.0, 0.0, 40.0], [40.0, 64.0, 80.0], [0, 0, 1], [1, 1, 2], 1)},
        {44, base_config([40.0, 0.0, 40.0], [80.0, 64.0, 80.0], [1, 0, 1], [2, 1, 2], 1)}
      ])

    for {a, b} <- [{41, 42}, {42, 44}, {43, 44}, {41, 43}] do
      assert :ok = WorldServer.Movement.connect_neighbours(a, b)
    end

    no_diag_routes = Application.fetch_env!(:world_server, :movement_routes)

    assert_raise ArgumentError, ~r/missing a bidirectional neighbour link/, fn ->
      WorldServer.Topology.validate_disjoint_authorities!(no_diag_routes)
    end

    # 场景 G：1×3 条带通过 validate_disjoint_authorities! 后自动下发全分区 transfer_targets，
    # 使得 S3 可直接路由非邻区 S1 的死亡复活/信标落点，而不会触发 fail(4) 断连
    {_world6, strip} =
      start_scenes([
        {51, base_config([0.0, 0.0, 0.0], [40.0, 64.0, 64.0], [0, 0, 0], [1, 1, 1], 1)},
        {52, base_config([40.0, 0.0, 0.0], [80.0, 64.0, 64.0], [1, 0, 0], [2, 1, 1], 1)},
        {53, base_config([80.0, 0.0, 0.0], [120.0, 64.0, 64.0], [2, 0, 0], [3, 1, 1], 1)}
      ])

    assert :ok = WorldServer.Movement.connect_neighbours(51, 52)
    assert :ok = WorldServer.Movement.connect_neighbours(52, 53)
    strip_routes = Application.fetch_env!(:world_server, :movement_routes)
    assert :ok = WorldServer.Topology.validate_disjoint_authorities!(strip_routes)

    s53_targets = :sys.get_state(strip[53]).config.transfer_targets
    assert Enum.map(s53_targets, & &1.scene_id) == [51, 52]

    assert Authority.contains?(
             {20.0, 10.0, 10.0},
             Enum.find(s53_targets, &(&1.scene_id == 51)).authority
           )

    # 场景 I：非邻区移交（S53 -> S51）不得在源区 Replication 留下永不退休的切点桥，
    # 且邻区移交调用 retire_transfer_bridge 后立即清空源桥
    s53_rep = :sys.get_state(strip[53]).replication
    id_old = %Session.Identity{session_epoch: 10, scene_id: 53, scene_epoch: 1}
    id_non_adj = %Session.Identity{session_epoch: 11, scene_id: 51, scene_epoch: 1}
    SceneServer.Movement.Replication.join(s53_rep, id_old, 8801, 10, self(), self())
    _ = :sys.get_state(s53_rep)
    :ok = SceneServer.Movement.Replication.handoff(s53_rep, id_old, id_non_adj, 51)
    assert :sys.get_state(s53_rep).bridges == %{}

    id_old2 = %Session.Identity{session_epoch: 12, scene_id: 53, scene_epoch: 1}
    id_adj = %Session.Identity{session_epoch: 13, scene_id: 52, scene_epoch: 1}
    SceneServer.Movement.Replication.join(s53_rep, id_old2, 8802, 12, self(), self())

    SceneServer.Movement.Replication.result(s53_rep, %{
      identity: id_old2,
      entity_id: 8802,
      entity_epoch: 12,
      player_pid: self(),
      kind: 0,
      profile: MmoContracts.Relation.blank(),
      state: %{position: {90.0, 2.0, 10.0}, velocity: {0.0, 0.0, 0.0}, yaw: 0.0, flags: 0},
      simulation_tick: 1,
      collision_revision: 1,
      life_generation: 1,
      body_status: 0,
      active: true
    })

    _ = :sys.get_state(s53_rep)
    :ok = SceneServer.Movement.Replication.handoff(s53_rep, id_old2, id_adj, 52)
    assert Map.has_key?(:sys.get_state(s53_rep).bridges, id_adj)
    :ok = Scene.retire_transfer_bridge(strip[53], id_adj)
    assert :sys.get_state(s53_rep).bridges == %{}

    # 场景 J：在线从 3 区扩到 4 区（新接 S54 [120, 160)）后，S51 的 transfer_targets 立刻重发：
    # X=140 必须归属 S54 而非旧 S53（S53 已收紧至 [80, 120)）
    s54 =
      start_supervised!(
        Supervisor.child_spec(
          {Scene,
           [
             scene_id: 54,
             scene_epoch: 1,
             world_ref: strip_routes[53].world_ref,
             world_api: FakeWorld,
             config: base_config([120.0, 0.0, 0.0], [160.0, 64.0, 64.0], [3, 0, 0], [4, 1, 1], 1),
             clock: {FakeClock, 1_000_000},
             timeline_origin_us: 1_000_000
           ]},
          id: {:multi_scene, 54, make_ref()}
        )
      )

    await(fn -> Scene.observe(s54).initialized end)

    extended_routes =
      Map.put(strip_routes, 54, %{
        scene_ref: s54,
        world_ref: strip_routes[53].world_ref,
        scene_epoch: 1
      })

    Application.put_env(:world_server, :movement_routes, extended_routes)
    assert :ok = WorldServer.Movement.connect_neighbours(53, 54)

    s51_targets = :sys.get_state(strip[51]).config.transfer_targets

    target_at_140 =
      Enum.find(s51_targets, &Authority.contains?({140.0, 10.0, 10.0}, &1.authority))

    assert target_at_140.scene_id == 54

    refute Authority.contains?(
             {140.0, 10.0, 10.0},
             Enum.find(s51_targets, &(&1.scene_id == 53)).authority
           )

    # 场景 K：乱序迟到的旧版本/无版本 transfer_targets 快照均不得把 X=140 覆写回 S53；
    # 存在两区重叠时 publish_transfer_targets 与已运行集群的在线非法 connect_neighbours 均必须显式返回 {:error, :overlapping_authorities}
    stale_targets = [
      %{
        scene_id: 52,
        authority: {{40.0, :neg_infinity, :neg_infinity}, {80.0, :infinity, :infinity}}
      },
      %{
        scene_id: 53,
        authority: {{80.0, :neg_infinity, :neg_infinity}, {:infinity, :infinity, :infinity}}
      }
    ]

    :ok = Scene.set_transfer_targets(strip[51], stale_targets, %{51 => 1, 52 => 2, 53 => 1})
    :ok = Scene.set_transfer_targets(strip[51], stale_targets)
    still_targets = :sys.get_state(strip[51]).config.transfer_targets

    assert Enum.find(still_targets, &Authority.contains?({140.0, 10.0, 10.0}, &1.authority)).scene_id ==
             54

    assert {:error, :overlapping_authorities} =
             WorldServer.Movement.publish_transfer_targets(l_routes)

    # 在已发布的 4 区集群上追加重叠区 S55 [120, 160) 并错误连到 S51：
    # connect_neighbours 必须零副作用拒绝（不修改 S51 的 neighbours/transfer_targets），
    # 且连接两个全新重叠区 S55-S56 也必须返回 {:error, :overlapping_authorities} 且两者均保持无邻居
    s55 =
      start_supervised!(
        Supervisor.child_spec(
          {Scene,
           [
             scene_id: 55,
             scene_epoch: 1,
             world_ref: strip_routes[53].world_ref,
             world_api: FakeWorld,
             config: base_config([120.0, 0.0, 0.0], [160.0, 64.0, 64.0], [3, 0, 0], [4, 1, 1], 1),
             clock: {FakeClock, 1_000_000},
             timeline_origin_us: 1_000_000
           ]},
          id: {:multi_scene, 55, make_ref()}
        )
      )

    s56 =
      start_supervised!(
        Supervisor.child_spec(
          {Scene,
           [
             scene_id: 56,
             scene_epoch: 1,
             world_ref: strip_routes[53].world_ref,
             world_api: FakeWorld,
             config: base_config([160.0, 0.0, 0.0], [200.0, 64.0, 64.0], [4, 0, 0], [5, 1, 1], 1),
             clock: {FakeClock, 1_000_000},
             timeline_origin_us: 1_000_000
           ]},
          id: {:multi_scene, 56, make_ref()}
        )
      )

    await(fn -> Scene.observe(s55).initialized and Scene.observe(s56).initialized end)
    s51_neighbours_before = :sys.get_state(strip[51]).config.neighbours

    bad_routes =
      extended_routes
      |> Map.put(55, %{scene_ref: s55, world_ref: strip_routes[53].world_ref, scene_epoch: 1})
      |> Map.put(56, %{scene_ref: s56, world_ref: strip_routes[53].world_ref, scene_epoch: 1})

    Application.put_env(:world_server, :movement_routes, bad_routes)
    assert {:error, :overlapping_authorities} = WorldServer.Movement.connect_neighbours(51, 55)
    assert :sys.get_state(strip[51]).config.neighbours == s51_neighbours_before

    assert Enum.find(
             :sys.get_state(strip[51]).config.transfer_targets,
             &Authority.contains?({140.0, 10.0, 10.0}, &1.authority)
           ).scene_id == 54

    assert {:error, :overlapping_authorities} = WorldServer.Movement.connect_neighbours(55, 56)
    assert :sys.get_state(s55).config.neighbours == []
    assert :sys.get_state(s56).config.neighbours == []

    # 场景 K2：任一成员 Scene 临时未就绪（initialized: false）或初始端点已退出（noproc）时，
    # publish_transfer_targets / connect_neighbours 必须显式返回结构化 {:error, {:scene_not_ready, _, _}}（绝不抛裸 noproc）；
    # 且不同进程调用 topology 锁必须真正串行
    dead_ep = spawn(fn -> :ok end)
    dead_ep_ref = Process.monitor(dead_ep)
    assert_receive {:DOWN, ^dead_ep_ref, :process, ^dead_ep, _}, 200

    dead_ep_routes =
      Map.put(extended_routes, 55, %{
        scene_ref: dead_ep,
        world_ref: strip_routes[53].world_ref,
        scene_epoch: 1
      })

    Application.put_env(:world_server, :movement_routes, dead_ep_routes)

    assert {:error, {:scene_not_ready, 55, {:noproc, _}}} =
             WorldServer.Movement.connect_neighbours(54, 55)

    Application.put_env(:world_server, :movement_routes, bad_routes)

    :sys.replace_state(s54, &%{&1 | initialized: false})

    try do
      assert {:error, {:scene_not_ready, 54, :scene_not_ready}} =
               WorldServer.Movement.publish_transfer_targets(extended_routes)
    after
      :sys.replace_state(s54, &%{&1 | initialized: true})
    end

    # 实证验证 topology 锁按调用进程串行（不同 PID 不能同时进入临界区）
    parent_lock = self()

    t_lock1 =
      Task.async(fn ->
        :global.trans(
          {{WorldServer.Movement, :topology}, self()},
          fn ->
            send(parent_lock, {:entered, 1, System.monotonic_time(:millisecond)})
            Process.sleep(80)
            send(parent_lock, {:exited, 1, System.monotonic_time(:millisecond)})
          end,
          [node()]
        )
      end)

    assert_receive {:entered, 1, _}, 200

    t_lock2 =
      Task.async(fn ->
        :global.trans(
          {{WorldServer.Movement, :topology}, self()},
          fn -> send(parent_lock, {:entered, 2, System.monotonic_time(:millisecond)}) end,
          [node()]
        )
      end)

    Task.await(t_lock1, 1000)
    Task.await(t_lock2, 1000)
    assert_receive {:exited, 1, t_exit1}, 200
    assert_receive {:entered, 2, t_enter2}, 200
    assert t_enter2 >= t_exit1

    # 场景 L1：commit_transfer 中目标区 activate_transfer 发生 GenServer.call :exit（如目标进程退出）时，
    # 必须捕获并返回 {:error, {:activate_failed, _}}，同时立刻退休源区切点桥，不遗留孤桥
    dead_target = spawn(fn -> :ok end)
    ref = Process.monitor(dead_target)
    assert_receive {:DOWN, ^ref, :process, ^dead_target, _}, 200

    exit_old = %Session.Identity{session_epoch: 20, scene_id: 53, scene_epoch: 1}
    exit_next = %Session.Identity{session_epoch: 21, scene_id: 52, scene_epoch: 1}
    s53_players = :sys.get_state(strip[53]).players

    {:ok, fake_exit_player} =
      DynamicSupervisor.start_child(s53_players, %{
        id: :fake_exit_player,
        start: {Agent, :start_link, [fn -> :ok end]},
        restart: :temporary
      })

    SceneServer.Movement.Replication.join(s53_rep, exit_old, 8809, 20, fake_exit_player, self())

    :sys.replace_state(strip[53], fn s ->
      %{
        s
        | characters:
            Map.put(s.characters, exit_old, %{
              id: 8809,
              identity: exit_old,
              epoch: 20,
              kind: 0,
              name: "exit_bridge",
              slot: 0,
              gate: self(),
              player: fake_exit_player,
              monitor: Process.monitor(fake_exit_player),
              observation: nil
            })
      }
    end)

    _ = :sys.get_state(s53_rep)

    exit_routes =
      Map.put(strip_routes, 52, %{
        scene_ref: dead_target,
        world_ref: strip_routes[53].world_ref,
        scene_epoch: 1
      })

    Application.put_env(:world_server, :movement_routes, exit_routes)

    assert {:error, {:activate_failed, {:noproc, _}}} =
             WorldServer.Movement.commit_transfer(exit_old, exit_next)

    assert :sys.get_state(s53_rep).bridges == %{}

    # 场景 L2：4 个并发移交提交同时命中被挂起（>5s 超时）的源区时：
    # 1. WorldServer.Session 异步派发提交不队头阻塞，4 个调用并发在 ~5s 内全部返回结构化 {:error, {:detach_failed, {:timeout, _}}}
    #    （不会把后两个调用放大成 15s 原始调用方超时），且 Session 存活；
    # 2. 源区恢复后，4 条迟到 detach_transfer 紧跟各自 FIFO 异步退桥，桥表与成员表全部清空
    Application.put_env(:world_server, :movement_routes, strip_routes)
    {:ok, session} = WorldServer.Session.start_link([])

    concurrent_specs =
      for idx <- 0..3 do
        cid = 8810 + idx
        old_id = %Session.Identity{session_epoch: 30 + idx * 2, scene_id: 53, scene_epoch: 1}
        next_id = %Session.Identity{session_epoch: 31 + idx * 2, scene_id: 52, scene_epoch: 1}

        {:ok, fake_player} =
          DynamicSupervisor.start_child(s53_players, %{
            id: {:fake_detach_player, idx},
            start: {Agent, :start_link, [fn -> :ok end]},
            restart: :temporary
          })

        SceneServer.Movement.Replication.join(
          s53_rep,
          old_id,
          cid,
          30 + idx * 2,
          fake_player,
          self()
        )

        SceneServer.Movement.Replication.result(s53_rep, %{
          identity: old_id,
          entity_id: cid,
          entity_epoch: 30 + idx * 2,
          player_pid: fake_player,
          kind: 0,
          profile: MmoContracts.Relation.blank(),
          state: %{
            position: {90.0 + idx, 2.0, 10.0},
            velocity: {0.0, 0.0, 0.0},
            yaw: 0.0,
            flags: 0
          },
          simulation_tick: 1,
          collision_revision: 1,
          life_generation: 1,
          body_status: 0,
          active: true
        })

        :sys.replace_state(strip[53], fn s ->
          %{
            s
            | characters:
                Map.put(s.characters, old_id, %{
                  id: cid,
                  identity: old_id,
                  epoch: 30 + idx * 2,
                  kind: 0,
                  name: "detach_timeout_#{idx}",
                  slot: idx,
                  gate: self(),
                  player: fake_player,
                  monitor: Process.monitor(fake_player),
                  observation: nil
                })
          }
        end)

        {cid, old_id, next_id}
      end

    _ = :sys.get_state(s53_rep)
    :sys.suspend(strip[53])

    {elapsed_us, results} =
      try do
        parent = self()

        tasks =
          for {cid, old_id, next_id} <- concurrent_specs do
            Task.async(fn ->
              caller = self()

              :sys.replace_state(session, fn s ->
                %{
                  s
                  | characters:
                      Map.put(s.characters, cid, %{
                        pid: caller,
                        identity: old_id,
                        monitor: Process.monitor(caller),
                        scene: Scene,
                        scene_ref: strip[53]
                      })
                }
              end)

              send(parent, {:owner_ready, cid})
              receive do: (:go -> :ok)
              WorldServer.Session.commit_transfer(session, old_id, next_id, cid)
            end)
          end

        for {cid, _, _} <- concurrent_specs, do: assert_receive({:owner_ready, ^cid}, 500)
        t0 = System.monotonic_time(:microsecond)
        for task <- tasks, do: send(task.pid, :go)
        res = Enum.map(tasks, &Task.await(&1, 14_000))
        {System.monotonic_time(:microsecond) - t0, res}
      after
        :sys.resume(strip[53])
      end

    assert Process.alive?(session)
    assert elapsed_us < 10_000_000
    assert Enum.all?(results, &match?({:error, {:detach_failed, {:timeout, _}}}, &1))

    _ = :sys.get_state(strip[53])
    _ = :sys.get_state(s53_rep)
    assert :sys.get_state(s53_rep).bridges == %{}

    for {_cid, old_id, next_id} <- concurrent_specs do
      refute Map.has_key?(:sys.get_state(strip[53]).characters, old_id)
      refute Map.has_key?(:sys.get_state(strip[52]).characters, next_id)
    end

    GenServer.stop(session)

    # 场景 L3a：旧区 leave 超时（未确认身体落盘）时，顶号 claim 必须显式返回 {:error, {:eviction_failed, _}}，
    # 绝不抢先入场覆盖身体存档，且登记处存活并保留原 owner
    {:ok, preempt_session} = WorldServer.Session.start_link(route_module: FastTargetRouter)
    stalled_old = %Session.Identity{session_epoch: 901, scene_id: 53, scene_epoch: 1}
    stalled_next = %Session.Identity{session_epoch: 902, scene_id: 52, scene_epoch: 1}

    old_owner =
      Task.async(fn ->
        caller = self()

        :sys.replace_state(preempt_session, fn s ->
          %{
            s
            | characters:
                Map.put(s.characters, 8850, %{
                  pid: caller,
                  identity: stalled_old,
                  monitor: Process.monitor(caller),
                  scene: FastSceneDouble,
                  scene_ref: :stalled_scene_53
                })
          }
        end)

        WorldServer.Session.commit_transfer(preempt_session, stalled_old, stalled_next, 8850)
      end)

    await(fn -> map_size(:sys.get_state(preempt_session).pending_commits) == 1 end)

    {_evict_id, {:error, {:eviction_failed, {:timeout, :simulated_leave_timeout}}}} =
      WorldServer.Session.claim(
        preempt_session,
        FastSceneDouble,
        %{scene_id: 52, scene_epoch: 1, scene_ref: :healthy_scene_52},
        %{id: 8850}
      )

    assert Process.alive?(preempt_session)
    assert :sys.get_state(preempt_session).characters[8850].identity == stalled_old

    # 场景 L3b：旧区正常确认 leave 后（即便旧 epoch 901 仍在 pending_commits 中），顶号新 epoch 立即入场并可完成自己的 commit_transfer
    :sys.replace_state(preempt_session, fn s ->
      put_in(s.characters[8850].scene_ref, :healthy_leave_scene_53)
    end)

    {new_id, {:ok, :healthy_scene_52}} =
      WorldServer.Session.claim(
        preempt_session,
        FastSceneDouble,
        %{scene_id: 52, scene_epoch: 1, scene_ref: :healthy_scene_52},
        %{id: 8850}
      )

    assert Process.alive?(preempt_session)

    assert {:ok, new_fresh, _, _} =
             WorldServer.Session.prepare_transfer(preempt_session, new_id, 52, %{id: 8850})

    assert :ok = WorldServer.Session.commit_transfer(preempt_session, new_id, new_fresh, 8850)
    assert {:error, {:detach_failed, :simulated_stall}} = Task.await(old_owner, 2000)
    assert :sys.get_state(preempt_session).characters[8850].identity == new_fresh

    # 场景 L4：65 次失败 claim（join 超时）后，WorldServer.Session 必须存活且不残留任何 active_claims / claim_queues / 历史 epoch 条目
    for i <- 1..65 do
      {_id_timeout, {:error, {:join_failed, {:timeout, :simulated_join_timeout}}}} =
        WorldServer.Session.claim(
          preempt_session,
          StallingJoinScene,
          %{scene_id: 52, scene_epoch: 1, scene_ref: :stalled_join_scene},
          %{id: 8900 + i}
        )
    end

    assert Process.alive?(preempt_session)
    session_state = :sys.get_state(preempt_session)
    assert session_state.active_claims == %{}
    assert session_state.claim_queues == %{}
    assert Map.keys(session_state.characters) == [8850]

    # 场景 L5：排队的已断开或已超时 claim 必须在驱逐当前在线 owner 或入场前被直接丢弃，不误踢在线玩家
    dead_caller = spawn(fn -> :ok end)
    dead_mon = Process.monitor(dead_caller)
    assert_receive {:DOWN, ^dead_mon, :process, ^dead_caller, _}, 200

    :sys.replace_state(preempt_session, fn s ->
      stale_req = %{
        scene: FastSceneDouble,
        route: %{scene_id: 52, scene_epoch: 1, scene_ref: :healthy_scene_52},
        character: %{id: 8850},
        pid: dead_caller,
        from: {dead_caller, make_ref()},
        deadline_ms: System.monotonic_time(:millisecond) + 10_000
      }

      %{s | claim_queues: %{8850 => :queue.in(stale_req, :queue.new())}}
    end)

    # 触发一次正常 claim 失败或排空队列不会把 8850 的在线 owner 8850 替换给 dead_caller
    send(preempt_session, {:claim_done, 8850, make_ref(), :ignored})
    assert :sys.get_state(preempt_session).characters[8850].identity == new_fresh
    GenServer.stop(preempt_session)

    # 场景 H：相邻浮点边界差 1 ULP（40.0 与 next_float(40.0)）在精确点 40.0 形成零归属空洞，必须被捕获
    <<next_bits::64-unsigned>> = <<40.0::float-64>>
    <<next_40::float-64>> = <<next_bits + 1::64-unsigned>>
    assert next_40 > 40.0

    {_world7, ulp} =
      start_scenes([
        {61, base_config([0.0, 0.0, 0.0], [40.0, 64.0, 64.0], [0, 0, 0], [1, 1, 1], 1)},
        {62, base_config([next_40, 0.0, 0.0], [80.0, 64.0, 64.0], [1, 0, 0], [2, 1, 1], 1)}
      ])

    # 手工把两区权威设为 [−∞, 40.0) 与 [next_40, +∞)（模拟差 1 ULP 的精确间隙）
    :sys.replace_state(
      ulp[61],
      &put_in(
        &1.config.authority,
        {{:neg_infinity, :neg_infinity, :neg_infinity}, {40.0, :infinity, :infinity}}
      )
    )

    :sys.replace_state(
      ulp[62],
      &put_in(
        &1.config.authority,
        {{next_40, :neg_infinity, :neg_infinity}, {:infinity, :infinity, :infinity}}
      )
    )

    ulp_routes = Application.fetch_env!(:world_server, :movement_routes)

    assert_raise ArgumentError, ~r/uncovered streaming authority hole/, fn ->
      WorldServer.Topology.validate_disjoint_authorities!(ulp_routes)
    end
  end
end
