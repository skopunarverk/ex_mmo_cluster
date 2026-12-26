defmodule VoxelRegion.VehicleWorldBridgeTest do
  @moduledoc "只测试：主线装配、只读世界采样与多乘员载具的公共入口。"
  use ExUnit.Case, async: true

  alias MmoContracts.Vehicle.{Cell, ControlProfile}
  alias VoxelRegion.{Assembly, Damage, Prefab, Vehicle, World}
  alias VoxelRegion.Magic.MassCoupling
  alias VoxelRegion.Prefab.Draft
  alias VoxelRegion.TestSupport.Source
  alias VoxelRegion.Vehicle.{Simulator, WorldBridge}

  @catalog Path.expand(
             "fixtures/combustion/14e17c68527c0b54ef93faaef9a74f23e334a5b6128a48dea1282238d555b937.json",
             __DIR__
           )

  setup_all do
    %{properties: Damage.load(@catalog)}
  end

  test "主线刚体带偏载，挂点仅认实体宏格，双推力臂相对真实质心", %{properties: props} do
    blocks = for x <- -2..2, z <- -1..1, do: {{x, 0, z}, 19}
    draft = %{Draft.new() | macro_cells: blocks}
    {:ok, _, compiled} = Prefab.compile(Prefab.encode(draft), %{})
    {:ok, base} = Assembly.build(compiled, props)
    {:ok, body} = Assembly.attach_loads(base, [%{position_m: {3, 2, 1}, mass_kg: 100}])

    roles = %{
      {1, 0, 0} => :helm,
      {-1, 0, -1} => :thruster_port,
      {-1, 0, 1} => :thruster_starboard,
      {0, 0, -1} => :switch_port,
      {0, 0, 1} => :switch_starboard,
      {2, 0, -1} => :repulsor_fl,
      {2, 0, 1} => :repulsor_fr,
      {-2, 0, -1} => :repulsor_rl,
      {-2, 0, 1} => :repulsor_rr
    }

    attrs = %{id: "raft", name: "木筏", kind: :mass_repulsor, roles: roles}
    assert {:ok, spec} = Vehicle.from_assembly(body, attrs)
    assert spec.total_mass_kg === body.mass_kg
    assert spec.center_of_mass === body.center_m
    assert spec.inertia_kg_m2 === body.inertia_kg_m2
    assert %ControlProfile{stations: [%{axes: axes}]} = spec.control_profile
    assert :yaw in axes and :heave in axes
    assert length(spec.repulsor_units) == 4
    assert elem(hd(spec.thrusters).lever_arm, 1) == 0.5 - elem(body.center_m, 1)

    assert {:error, :empty_mount} =
             Vehicle.from_assembly(body, %{attrs | roles: Map.put(roles, {3, 2, 1}, :battery)})

    assert {:error, :duplicate_control_role} =
             Vehicle.from_assembly(body, %{attrs | roles: Map.put(roles, {0, 0, 0}, :helm)})
  end

  test "两块对角偏置的等重演示格保留自身惯量和惯性积" do
    cells =
      for pos <- [{0, 0, 0}, {1, 1, 0}],
          do: %Cell{pos: pos, role: :hull, material: 11, mass_kg: 6.0}

    assert {:ok, spec} =
             Vehicle.compile_grid(%{id: "pair", name: "双格", kind: :ground_vehicle, cells: cells})

    assert spec.inertia_kg_m2 == {{5, -3, 0}, {-3, 5, 0}, {0, 0, 8}}
  end

  test "World 一次读回半开宏格范围，保留提交序号且不随之后的编辑漂移", %{properties: props} do
    root =
      Path.join(
        System.tmp_dir!(),
        "vehicle_world_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    world =
      start_supervised!(
        {World,
         source: Source, root: root, observer: self(), name: nil, property_catalog_path: @catalog}
      )

    assert {:ok, seq} = World.apply_edits(world, [{{1, 2, 3}, 11}, {{2, 2, 3}, 11}])
    assert {:ok, bridge} = WorldBridge.from_world(world, props, {{1, 1, 3}, {2, 3, 4}})
    assert bridge.seq == seq

    assert {:error, :catalog_mismatch} =
             WorldBridge.from_world(world, %{props | digest: <<0::256>>}, {{1, 1, 3}, {2, 3, 4}})

    assert {:ok, _} = World.apply_edits(world, [{{1, 2, 3}, 0}])

    assert [%{body: :world, mass_kg: mass, position_m: {1.5, 2.5, 3.5}}] =
             WorldBridge.mass_elements_in_sphere(bridge, {1, 2, 3}, 5)

    assert mass == 2650
  end

  test "空格无质量，未知密度拒绝，单角斜向载荷与主线逐项相同", %{properties: props} do
    assert {:error, {:missing_density, 999}} = WorldBridge.from_voxels(%{{0, 0, 0} => 999}, props)

    {:ok, b} =
      WorldBridge.from_voxels(%{{0, 0, 0} => 0, {-1, 0, 0} => 11, {3, 0, 0} => 21}, props)

    unit = %{
      position_m: {0, 2, 0},
      velocity_m_s: {1, 1, 0},
      q_j_kg: -0.5,
      b_per_s: 0.1,
      radius_m: 2
    }

    com = {1, 1, 1}

    element = %{
      body: :world,
      mass_kg: 2650,
      position_m: {-0.5, 0.5, 0.5},
      velocity_m_s: {0, 0, 0}
    }

    expected = MassCoupling.sample(Map.put(unit, :body, :vehicle), [element], com)

    assert WorldBridge.sample_repulsor_corner(b, unit, com) ==
             {expected.loads.vehicle.force_n, expected.loads.vehicle.torque_nm,
              expected.potential_j, expected.heat_w, expected.release_reserve_j}
  end

  test "副手拨闸、拒绝抢席、接管履带车跨过真实石阶", %{properties: props} do
    voxels = for x <- -3..32, z <- -3..3, into: %{}, do: {{x, if(x < 3, do: 0, else: 1), z}, 11}
    {:ok, bridge} = WorldBridge.from_voxels(voxels, props)
    assert {1.0, pitch, roll, :solid, density} = WorldBridge.terrain_at(bridge, 2.5, 0.5, 0)
    assert pitch > 0 and roll == 0 and density == 2650
    assert {_, _, side, _, _} = WorldBridge.terrain_at(bridge, 2.5, 0.5, :math.pi() / 2)
    assert_in_delta side, pitch, 1.0e-10
    id = "ironclad_rover_v1"
    assert id in Vehicle.catalog()
    {:ok, spec} = Vehicle.spec(id)
    [captain, stoker] = Simulator.default_crew(spec)
    crew = [captain, %{stoker | local_pos: {0.0, 1.0, 0.0}}]

    drive = fn bridge ->
      v = Vehicle.new(spec, passengers: crew, world_bridge: bridge, origin: {0, 1, 0})
      v = command(v, {:set_channel, "stoker", :port_switch, true})

      assert {:error, :station_occupied, v} =
               Vehicle.command(v, {:claim_station, "stoker", :helm})

      assert Vehicle.snapshot(v).last_control_event.reason == :station_occupied

      v =
        v
        |> command({:release_station, "captain", :helm})
        |> command({:claim_station, "stoker", :helm})
        |> command({:set_channel, "stoker", :starboard_switch, true})
        |> command({:set_channel, "stoker", :burner_ignite, true})
        |> command({:helm_intent, "stoker", %{surge: 0.7, heave: 1.0}})

      v |> Vehicle.step_many(210, %{}) |> Vehicle.snapshot()
    end

    snapshot = drive.(bridge)
    assert snapshot.station_locks == %{helm: "stoker"}
    assert snapshot.channel_values.throttle == 0.7
    assert snapshot.last_control_event.action == :helm_intent
    assert [%{mode: :walking_deck}, %{mode: :piloting}] = snapshot.passengers
    assert snapshot.substrate_kind == :solid and snapshot.substrate_density_kg_m3 == density
    assert snapshot.grounded and elem(snapshot.pos, 0) >= 3 and elem(snapshot.pos, 1) == 2
    # 相同驱动也会导致抬头，以平地对照区分加速度和坡度的贡献。
    flat = Map.new(voxels, fn {{x, _, z}, id} -> {{x, 0, z}, id} end)
    {:ok, level} = WorldBridge.from_voxels(flat, props)
    assert snapshot.pitch_deg > drive.(level).pitch_deg
    assert snapshot.ledger_mj.battery_spent_mj > 0
    assert snapshot.ledger_mj.fuel_spent_mj > 0
  end

  test "默认半径下四层石地起飞，径向阻尼不会把乘员偏载放大为横向限速振荡", %{properties: props} do
    voxels = for x <- -32..32, z <- -30..30, y <- -4..-1, into: %{}, do: {{x, y, z}, 11}
    {:ok, bridge} = WorldBridge.from_voxels(voxels, props)
    {:ok, spec} = Vehicle.spec(:mass_repulsor)

    s =
      Vehicle.new(spec, world_bridge: bridge, origin: {0, 0, 0})
      |> command({:set_channel, "captain", :repulsor_enable, true})
      |> command({:helm_intent, "captain", %{heave: 1}})
      |> Vehicle.step_many(30)
      |> Vehicle.snapshot()

    {vx, vy, vz} = s.vel
    assert vy > 0 and abs(vx) < 1 and abs(vz) < 1
    assert s.damping_heat_w > 0
  end

  test "真实石层、水层与空谷分别稳悬、低悬、无支撑下落，吸引锚逐拍担保", %{properties: props} do
    cells =
      for {offset, id} <- [{0, 11}, {40, 21}],
          x <- -16..16,
          z <- -14..14,
          into: %{},
          do: {{x + offset, -1, z}, id}

    {:ok, bridge} = WorldBridge.from_voxels(cells, props, min_y: -20)
    {:ok, spec} = Vehicle.spec("mass_repulsor_barge_v1")
    stone = hover(spec, bridge, 0) |> Vehicle.step_many(600)
    water = hover(spec, bridge, 40) |> Vehicle.step_many(600)
    a = Vehicle.snapshot(stone)
    b = Vehicle.snapshot(water)
    assert a.substrate_kind == :solid and b.substrate_kind == :water
    assert elem(a.pos, 1) > elem(b.pos, 1) and elem(b.pos, 1) > 0
    assert abs(elem(a.vel, 1)) < 0.1 and abs(elem(b.vel, 1)) < 0.1
    assert a.ledger_mj.damping_heat_mj > 0
    pit = hover(spec, bridge, -40) |> Vehicle.step_many(60) |> Vehicle.snapshot()
    assert pit.substrate_kind == :chasm and elem(pit.pos, 1) < 0 and pit.repulsor_potential_j == 0
    anchor = command(stone, {:set_channel, "captain", :repulsor_q_scale, -1})

    held =
      Enum.reduce(1..180, anchor, fn _, v ->
        next = Vehicle.step(v)
        assert_anchor(Vehicle.snapshot(next))
        next
      end)

    assert Vehicle.snapshot(held).grounded
    [first | _] = Enum.filter(spec.cells, &(&1.material == 91))

    {:ok, small} =
      Vehicle.compile_grid(%{
        spec
        | cells: [first | Enum.reject(spec.cells, &(&1.material == 91))]
      })

    demand = fn hull ->
      hover(hull, bridge, 0)
      |> command({:set_channel, "captain", :repulsor_radius_m, 45})
      |> command({:set_channel, "captain", :repulsor_q_scale, -1})
      |> Vehicle.step()
      |> Vehicle.snapshot()
    end

    full = demand.(spec)
    limited = demand.(small)
    assert -full.repulsor_potential_j > limited.anima_capacity_j
    assert limited.repulsor_q > full.repulsor_q and limited.repulsor_q < 0
    assert_anchor(limited)
  end

  defp command(v, cmd) do
    assert {:ok, next} = Vehicle.command(v, cmd)
    next
  end

  defp hover(spec, bridge, x) do
    Vehicle.new(spec, world_bridge: bridge, origin: {x, 0, 0})
    |> command({:set_channel, "captain", :repulsor_radius_m, 10})
    |> command({:set_channel, "captain", :repulsor_enable, true})
    |> command({:helm_intent, "captain", %{heave: 1}})
  end

  defp assert_anchor(s) do
    assert s.repulsor_potential_j < 0
    assert s.attraction_reserve_j >= -s.repulsor_potential_j
    assert s.anima_remaining_j >= s.attraction_reserve_j
    l = s.ledger_mj

    assert round(s.anima_capacity_j * 1000) + l.anima_recovered_mj ==
             round(s.anima_remaining_j * 1000) + l.anima_maintenance_mj + l.anima_propulsion_mj +
               l.repulsor_parameter_work_mj + l.repulsor_release_loss_mj

    assert l.repulsor_parameter_work_mj ==
             round(s.repulsor_potential_j * 1000) + l.repulsor_motion_work_mj
  end
end
