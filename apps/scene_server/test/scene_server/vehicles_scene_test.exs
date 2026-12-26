Code.require_file("../support/scene_fixture.exs", __DIR__)

defmodule SceneServer.VehiclesSceneTest do
  use ExUnit.Case, async: false
  import MmoTest.SceneFixture
  alias MmoContracts.Session
  alias SceneServer.Movement.{Scene, Player}
  alias SceneServer.Vehicles

  setup tags do
    if tags[:pure], do: :ok, else: start_scene(tags)
  end

  defp request(who, id, kind, target, fields) do
    struct!(
      %Session.VehicleAction{
        identity: who,
        request_id: System.unique_integer([:positive]),
        vehicle_id: id,
        action_kind: kind,
        target_id: target,
        surge: 0.0,
        yaw: 0.0,
        heave: 0.0,
        value: 0.0,
        flags: 0
      },
      fields
    )
  end

  defp act(ctx, who, id, kind, target \\ "", fields \\ []) do
    Scene.vehicle_action(ctx.scene, who, request(who, id, kind, target, fields))
  end

  defp player(ctx, who, cid, spawn \\ nil) do
    {p, start} = join(ctx, who, cid, "玩家#{cid}", "player", spawn)
    ready(ctx, who, p, start)
    p
  end

  test "四种载具由真实成员生成，拒绝未就绪、伪造身份、未知蓝图与超距登船", ctx do
    a = identity(1)
    {pa, start} = join(ctx, a, 10, "甲", "player")
    assert {:error, :not_ready} = act(ctx, a, 0, 0, "airship")
    ready(ctx, a, pa, start)

    assert {:error, :invalid_session} =
             Scene.vehicle_action(ctx.scene, a, request(identity(2), 0, 0, "airship", []))

    assert {:error, :unknown_vehicle} = act(ctx, a, 0, 0, "missing")

    # 截击机按 ID 单独选择，沿用四旋翼的线上枚举。
    for {spec, kind} <-
          Enum.with_index(VoxelRegion.Vehicle.catalog()) ++ [{"aether_interceptor_v1", 1}] do
      assert {:ok, id} = act(ctx, a, 0, 0, spec)

      assert_receive {:mmo_reliable, ^a, 1,
                      %Session.VehicleEnter{
                        identity: ^a,
                        vehicle_id: ^id,
                        vehicle_kind: ^kind,
                        spec_id: ^spec,
                        cells: [_ | _]
                      } = enter}

      if kind in [1, 3] do
        assert Enum.any?(enter.cells, &(&1.material == 91))
        refute Enum.any?(enter.cells, &(&1.material in [41, 42]))
      end

      assert {:ok, bytes} = Session.Codec.encode(enter)
      assert {:ok, ^enter} = Session.Codec.decode(bytes)
    end

    far = identity(2)
    player(ctx, far, 20, {27.0, 10.0, 2.0})
    assert {:error, :out_of_range} = act(ctx, far, 1, 1)
    assert {:error, :not_onboard} = act(ctx, far, 1, 3, "helm")
    assert {:error, :not_owner} = act(ctx, far, 1, 7)
    assert {:ok, 1} = act(ctx, a, 1, 7)
    assert_receive {:mmo_reliable, ^far, 1, %Session.VehicleLeave{vehicle_id: 1, reason: 0}}
  end

  test "迟入甲板、近身拨闸、拒绝抢舵、失联撤舵与接管，三拍复制", ctx do
    a = identity(1)
    b = identity(2)
    player(ctx, a, 10)
    assert {:ok, id} = act(ctx, a, 0, 0, "qinglan_airship_v2")
    assert {:ok, ^id} = act(ctx, a, id, 1)
    assert {:error, :vehicle_occupied} = act(ctx, a, id, 7)
    assert {:ok, ^id} = act(ctx, a, id, 3, "helm")
    assert {:ok, ^id} = act(ctx, a, id, 5, "helm", flags: 6, surge: 0.6, yaw: 0.1)
    pb = player(ctx, b, 20)

    assert_receive {:mmo_reliable, ^b, 1,
                    %Session.VehicleEnter{identity: ^b, vehicle_id: ^id, helm_holder_cid: 10}}

    assert {:ok, ^id} = act(ctx, b, id, 1)
    assert {:ok, ^id} = act(ctx, b, id, 6, "port_switch", flags: 1)
    assert {:error, :station_occupied} = act(ctx, b, id, 3, "helm")
    assert {:error, :station_not_held} = act(ctx, b, id, 5, "helm", flags: 2, surge: 0.5)
    before = Scene.observe(ctx.scene).tick
    for _ <- 1..3, do: tick(ctx)
    due = before + 3

    assert_receive {:mmo_reliable, ^b, 1,
                    %Session.VehicleState{
                      identity: ^b,
                      vehicle_id: ^id,
                      server_tick: ^due,
                      helm_holder_cid: 10,
                      riders: [%{cid: 10}, %{cid: 20}],
                      flags: 2
                    }}

    assert :ok = Scene.leave(ctx.scene, a)

    assert_receive {:mmo_reliable, ^b, 1,
                    %Session.VehicleState{
                      vehicle_id: ^id,
                      helm_holder_cid: 0,
                      riders: [%{cid: 20}],
                      flags: 2
                    }}

    assert {:error, :invalid_session} = act(ctx, a, id, 3, "helm")
    assert {:ok, ^id} = act(ctx, b, id, 3, "helm")
    tick(ctx)
    vehicle = Scene.observe_vehicles(ctx.scene).entries[id].vehicle

    assert [%{id: "cid:20", role: :rider, mode: :piloting, world_pos: pos}] =
             vehicle.sim.state.passengers

    await(fn -> Player.observe(pb).state.position == pos end)
    assert vehicle.control_router.station_locks.helm == "cid:20"
    assert {:ok, ^id} = act(ctx, b, id, 4, "helm")
    assert {:ok, ^id} = act(ctx, b, id, 2)
    assert Scene.observe_vehicles(ctx.scene).rider_index == %{}
    tick(ctx)
    await(fn -> Player.observe(pb).state.position == pos end)
  end

  test "浮舟负势冻结额在离线瞬间保留，整船转移不重复拥有", ctx do
    a = identity(1)
    b = identity(2)
    player(ctx, a, 10)
    player(ctx, b, 20)
    {:ok, id} = act(ctx, a, 0, 0, "mass_repulsor_barge_v1")
    {:ok, ^id} = act(ctx, a, id, 1)
    {:ok, ^id} = act(ctx, b, id, 1)
    {:ok, ^id} = act(ctx, a, id, 3, "helm")
    {:ok, ^id} = act(ctx, a, id, 6, "repulsor_enable", flags: 1)
    {:ok, ^id} = act(ctx, a, id, 6, "repulsor_q_scale", value: -0.6)
    {:ok, ^id} = act(ctx, a, id, 5, "helm", flags: 8, heave: 0.8)
    tick(ctx)
    prior = Scene.observe_vehicles(ctx.scene).entries[id].vehicle.sim.state
    assert prior.envelope.attraction_reserve_j > 0
    assert prior.envelope.battery_capacity_j == 0
    :ok = Scene.leave(ctx.scene, a)

    assert Scene.observe_vehicles(ctx.scene).entries[id].vehicle.sim.state.repulsor ==
             prior.repulsor

    assert {:ok, ^id} = act(ctx, b, id, 3, "helm")
    assert {:ok, snapshot} = Scene.export_vehicle(ctx.scene, id)
    assert_receive {:mmo_reliable, ^b, 1, %Session.VehicleLeave{vehicle_id: ^id, reason: 1}}
    assert Scene.observe_vehicles(ctx.scene).rider_index == %{}
    assert Scene.observe_vehicles(ctx.scene).entries == %{}

    target =
      start_supervised!(
        Supervisor.child_spec(
          {Scene,
           [
             scene_id: 2,
             scene_epoch: 7,
             world_ref: ctx.source,
             world_api: MmoTest.SceneFixture.Source,
             config: ctx.config,
             clock: {MmoTest.SceneFixture.Clock, :atomics.new(1, [])},
             body_store: {MmoTest.BodyStore, store: ctx.store}
           ]},
          id: :target
        )
      )

    await(fn -> Scene.observe(target).initialized end)
    assert {:ok, ^id} = Scene.import_vehicle(target, snapshot)
    assert {:error, :vehicle_exists} = Scene.import_vehicle(target, snapshot)

    assert %{rider_index: %{20 => ^id}, entries: %{^id => %{vehicle: vehicle}}} =
             Scene.observe_vehicles(target)

    assert vehicle == snapshot.vehicle
    assert vehicle.control_router.station_locks.helm == "cid:20"
  end

  @tag :wide_floor
  test "观察者越过三维滞回范围后退订，回到范围才重新接收全量格", ctx do
    a = identity(1)
    b = identity(2)
    player(ctx, a, 10, {-12.0, 10.0, 2.0})
    pb = player(ctx, b, 20)
    {:ok, id} = act(ctx, a, 0, 0, "airship")
    assert_receive {:mmo_reliable, ^b, 1, %Session.VehicleEnter{vehicle_id: ^id}}
    previous = Application.fetch_env(:voxel_region, :gm_tools)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:voxel_region, :gm_tools, value)
        :error -> Application.delete_env(:voxel_region, :gm_tools)
      end
    end)

    Application.put_env(:voxel_region, :gm_tools, true)

    # 仅用正式测试站位接口改变观察者位置，按 Scene 已收到的权威位置判定复制。
    for {x, event} <- [{27.0, :leave}, {3.0, :enter}] do
      assert {:ok, pos} = Player.gm_teleport(pb, {x, 10.0, 2.0})
      for _ <- 1..3, do: tick(ctx)
      await(fn -> Scene.player_position(ctx.scene, b) == {:ok, pos} end)
      for _ <- 1..3, do: tick(ctx)

      case event do
        :leave ->
          assert_receive {:mmo_reliable, ^b, 1, %Session.VehicleLeave{vehicle_id: ^id, reason: 2}}
          for _ <- 1..3, do: tick(ctx)
          refute_received {:mmo_reliable, ^b, 1, %Session.VehicleEnter{vehicle_id: ^id}}

        :enter ->
          assert_receive {:mmo_reliable, ^b, 1,
                          %Session.VehicleEnter{vehicle_id: ^id, cells: [_ | _]}}
      end
    end
  end

  test "拒绝从整船中独立移交舵手", ctx do
    a = identity(1)
    b = identity(2)
    player(ctx, a, 10)
    player(ctx, b, 20)
    {:ok, id} = act(ctx, a, 0, 0, "airship")
    {:ok, ^id} = act(ctx, a, id, 1)
    {:ok, ^id} = act(ctx, a, id, 3, "helm")
    {:ok, ^id} = act(ctx, b, id, 1)

    assert {:error, :vehicle_group_required} =
             Scene.detach_transfer(ctx.scene, a, %{a | scene_id: 2})

    assert Scene.observe_vehicles(ctx.scene).rider_index == %{10 => id, 20 => id}
    assert {:error, :station_occupied} = act(ctx, b, id, 3, "helm")
  end

  @tag :pure
  test "离船带走刚体点速度，距离边界按三维米制计算" do
    {:ok, entry, v} = Vehicles.spawn(Vehicles.new(), 10, "ironclad_rover_v1", {0.0, 2.0, 0.0}, [])
    assert {:error, :out_of_range} = Vehicles.board(v, 10, entry.id, {0.0, 14.01, 0.0})
    {:ok, _, v} = Vehicles.board(v, 10, entry.id, {0.0, 14.0, 0.0})
    # 纯函数解析例，绕世界负 Y 轴转动，舵位偏移 (0.5,1,0.5)。
    v =
      update_in(
        v.entries[entry.id].vehicle.sim.state,
        &%{&1 | vel: {1.0, 2.0, 3.0}, yaw_rate: 2.0}
      )

    assert {:ok, %{position_m: {0.5, 3.0, 0.5}, velocity_m_s: {+0.0, 2.0, 4.0}}, _} =
             Vehicles.disembark(v, 10, entry.id)
  end

  for {axis, direction} <- [{1, :roof}, {0, :wall}] do
    @tag :slice6a
    test "前拍新增 #{direction}，首触即截断且同帧乘员一致", ctx do
      axis = unquote(axis)
      who = identity(1)
      player = player(ctx, who, 10)

      {:ok, entry, _} =
        Vehicles.spawn(Vehicles.new(), 10, "ironclad_rover_v1", {2.0, 4.0, 2.0}, [])

      edge =
        Enum.max(
          for b <- entry.vehicle.spec.collision_spheres, do: elem(b.center, axis) + b.radius_m
        )

      pos = put_elem({5.0, 5.0, 5.0}, axis, 11.6 - edge)

      st = %{
        entry.vehicle.sim.state
        | pos: pos,
          vel: put_elem({0.0, 0.0, 0.0}, axis, 60.0),
          grounded: false
      }

      assert {:ok, id} = Scene.import_vehicle(ctx.scene, put_in(entry.vehicle.sim.state, st))
      assert {:ok, ^id} = act(ctx, who, id, 1)
      assert {:ok, ^id} = act(ctx, who, id, 3, "helm")

      cells =
        for z <- 0..15,
            y <- 0..15,
            x <- 0..15,
            into: <<>>,
            do: <<if(y == 0 or elem({x, y, z}, axis) == 12, do: 1, else: 0)>>

      chunk = %MmoContracts.Voxel.ChunkOccupancy{
        coord: {0, 0, 0},
        n: 16,
        scale_m: 1.0,
        origin_m: {0.0, 0.0, 0.0},
        cells: cells
      }

      send(
        ctx.scene,
        {:canonical_delta,
         %MmoContracts.Voxel.CanonicalDelta{
           transaction_seq: 1,
           chunks: [chunk],
           transaction: %{seq: 1, entries: [], coarse: []}
         }}
      )

      tick(ctx)
      after_hit = Scene.observe_vehicles(ctx.scene).entries[id].vehicle.sim.state
      assert_in_delta elem(after_hit.pos, axis) - elem(pos, axis), 0.4, 0.02
      assert abs(elem(after_hit.vel, axis)) < 0.01
      for _ <- 1..2, do: tick(ctx)
      due = Scene.observe(ctx.scene).tick
      [p] = Scene.observe_vehicles(ctx.scene).entries[id].vehicle.sim.state.passengers
      assert_receive {:mmo_reliable, ^who, 1, %Session.VehicleState{server_tick: ^due} = msg}
      assert [%{cid: 10, local_pos: local, local_yaw_rad: yaw}] = Map.fetch!(msg, :riders)
      assert {local, yaw} == {p.local_pos, p.local_yaw_rad}
      assert Player.observe(player).state.position == p.world_pos
    end
  end

  @tag :pure
  @tag :slice6a_fix
  test "切向剩余行程在二扫前受原 travel 限制" do
    alias VoxelRegion.Vehicle.Hull
    alias VoxelRegion.CollisionStream

    st = %{
      pos: {0.0, 111.49, 0.0},
      vel: {60.0, 0.0, 0.0},
      yaw_rad: 0.0,
      pitch_rad: 0.0,
      roll_rad: 0.0,
      yaw_rate: 0.0,
      pitch_rate: 0.0,
      roll_rate: 0.0,
      grounded: false
    }

    travel = {{-48.0, -48.0, -48.0}, {112.0, 112.0, 112.0}}

    sweep = fn [{from, to, r}] ->
      assert CollisionStream.covers?(to, travel, r)
      if from == st.pos, do: {0.3, {-0.8, 0.6, 0.0}}
    end

    result =
      Hull.resolve(%{collision_spheres: [%{center: {0.0, 0.0, 0.0}, radius_m: 0.5}]}, st, st, %{
        travel: travel,
        sweep: sweep,
        envelope_m: 0.5
      })

    assert CollisionStream.covers?(result.pos, travel, 0.5)
  end

  @tag :pure
  @tag :slice6a_fix
  test "固定域只容得下原点时直接拒绝预留" do
    alias SceneServer.Movement.VehicleTransfer
    {:ok, e, _} = Vehicles.spawn(Vehicles.new(), 100, "airship", {41.2, 500.0, 40.0}, [])
    group = %{ref: make_ref(), id: 1, source: self(), target: self(), cids: [], phase: :reserving}
    box = {{41.0, 464.0, -48.0}, {48.0, 560.0, 48.0}}

    s = %{
      config: %{authority: box, travel: box, streaming_radius: 0},
      failure: nil,
      initialized: true,
      characters: %{},
      vehicles: Vehicles.new(),
      vehicle_windows: %{},
      vehicle_reservations: %{}
    }

    assert VehicleTransfer.reserve(s, group, e) == s
    assert_receive {:abort_ship, ^group}
  end

  @tag :slice4
  test "真实步进发布船体球，瞬移后清空人物轨迹", ctx do
    old = Application.get_env(:voxel_region, :gm_tools, false)
    on_exit(fn -> Application.put_env(:voxel_region, :gm_tools, old) end)
    Application.put_env(:voxel_region, :gm_tools, true)
    who = identity(1)
    p = player(ctx, who, 10)
    assert {:ok, id} = act(ctx, who, 0, 0, "airship")
    tick(ctx)
    assert {:ok, targets} = Scene.projectile_targets(ctx.scene)

    assert Enum.any?(targets, fn
             %{kind: :vehicle, vehicle_id: ^id, trajectory: [{a, b, _, _}]} ->
               (b - a) in 16666..16667

             _ ->
               false
           end)

    assert {:ok, %{trajectory: [_ | _]}} = Player.hit_context(p)
    assert {:ok, _} = Player.gm_teleport(p, {24.0, 10.0, 2.0})
    assert {:ok, %{trajectory: []}} = Player.hit_context(p)
  end
end
