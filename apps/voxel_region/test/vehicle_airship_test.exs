defmodule VoxelRegion.VehicleAirshipTest do
  use ExUnit.Case, async: true

  alias MmoContracts.Vehicle.{ControlInput, Spec}
  alias VoxelRegion.Vehicle.{DemoServer, Grid, Propulsion, Repulsor, Simulator}

  test "载人双桨飞空艇本地网格编译出双侧推进器力臂、封闭气囊空腔与可步行甲板" do
    assert {:ok, %Spec{} = spec} = Grid.qinglan_airship()
    assert spec.id == "qinglan_airship_v2"
    assert spec.fuel_cell_count == 1
    assert spec.battery_cell_count == 6
    assert spec.envelope_volume_m3 > 200.0
    assert length(spec.thrusters) == 2

    port = Enum.find(spec.thrusters, &(&1.id == :port))
    stbd = Enum.find(spec.thrusters, &(&1.id == :starboard))
    assert elem(port.lever_arm, 2) < -2.0
    assert elem(stbd.lever_arm, 2) > 2.0
  end

  test "双支路并行 DCNetwork 差动推进：单侧开关 41 断开时严格 0 A，并由真实力臂涌现偏航力矩" do
    {:ok, spec} = Grid.qinglan_airship()
    prop0 = Propulsion.new(spec, 293.15)

    # 双侧闭合且直行：左右电流对称、偏航力矩近似为 0
    {prop1, env_straight} =
      Propulsion.step(
        prop0,
        %ControlInput{
          port_switch_closed: true,
          starboard_switch_closed: true,
          throttle: 0.8,
          yaw_input: 0.0
        },
        %{ambient_temp_k: 293.15}
      )

    assert env_straight.battery_capacity_j == 3_000_000

    assert_in_delta (36.0 - env_straight.circuit_voltage_v) / env_straight.circuit_current_a,
                    6 * 0.25 + 0.02,
                    1.0e-6

    assert 0 < env_straight.electric_power_w and env_straight.electric_power_w <= 216.0
    assert_in_delta env_straight.port_current_a, env_straight.starboard_current_a, 0.01
    assert_in_delta env_straight.yaw_torque_nm, 0.0, 50.0

    # 断开右舷开关 41（单侧断电故障）：右舷严格 0 A / 0 N，左舷正常供电 → 涌现正向右偏航力矩！
    {prop2, env_asym} =
      Propulsion.step(
        prop1,
        %ControlInput{
          port_switch_closed: true,
          starboard_switch_closed: false,
          throttle: 0.8,
          yaw_input: 0.0
        },
        %{ambient_temp_k: 293.15}
      )

    assert env_asym.starboard_current_a == 0.0
    assert env_asym.starboard_thrust_n == 0.0
    assert 0 < env_asym.port_current_a and env_asym.port_current_a < 24.0
    assert env_asym.yaw_torque_nm > 0.0

    assert prop2.ledger.battery_spent_mj ==
             prop2.ledger.propulsion_work_mj + prop2.ledger.electrical_loss_mj
  end

  test "载人飞行完整周期：双人登船起飞 → 差动转向 → 空中甲板行走引起质心偏移 → 跳船继承速度" do
    {:ok, spec} = Grid.qinglan_airship()
    sim = Simulator.new(spec, origin: {0.0, 2.0, 0.0}, ground_y_m: 2.0, ambient_temp_k: 293.15)
    env = %{ambient_temp_k: 293.15, wind_vec_mps: {2.5, 0.0, 1.5}, wind_gust_mps: 1.0}

    assert length(sim.state.passengers) == 2
    assert_in_delta sim.state.envelope.passenger_mass_kg, 145.0, 0.1

    # 1. 点火加热 8 秒带两名乘员离地升空
    sim = Simulator.step_many(sim, 480, %ControlInput{burner_lit: true, burner_open: 1.0}, env)
    assert sim.state.grounded == false
    assert elem(sim.state.pos, 1) > 6.0

    # 2. 双侧差动右转 5 秒：靠左/右推进器真实力矩偏航 + 向心压坡度侧倾
    sim =
      Simulator.step_many(
        sim,
        300,
        %ControlInput{
          burner_lit: true,
          burner_open: 0.48,
          port_switch_closed: true,
          starboard_switch_closed: true,
          throttle: 0.85,
          yaw_input: 0.85
        },
        env
      )

    assert sim.state.yaw_rad > 0.02
    assert 0 < elem(sim.state.vel, 0) and elem(sim.state.vel, 0) < 3.0

    # 3. 船长离开舵位在空中倾斜甲板上向船尾+右舷走动 2 秒：本地坐标位移且真实拉动质心偏移
    captain_before = Enum.find(sim.state.passengers, &(&1.id == "captain"))

    sim =
      Simulator.step_many(
        sim,
        120,
        %ControlInput{
          burner_lit: true,
          burner_open: 0.45,
          port_switch_closed: true,
          starboard_switch_closed: true,
          throttle: 0.7,
          captain_mode: :walking_deck,
          walk_forward: -1.0,
          walk_right: 0.8
        },
        env
      )

    captain_after = Enum.find(sim.state.passengers, &(&1.id == "captain"))
    assert captain_after.mode == :walking_deck
    assert elem(captain_after.local_pos, 0) < elem(captain_before.local_pos, 0) - 1.5
    assert elem(captain_after.local_pos, 2) > elem(captain_before.local_pos, 2) + 0.5

    # 4. 船长高空跳船：离船后不再计入船载乘员质量，且继承飞空艇水平速度
    # 起跳前站稳，避免向船尾的步行速度超过低速前行的艇速。
    sim =
      Simulator.step_many(
        sim,
        60,
        %ControlInput{
          captain_mode: :walking_deck,
          bracing: true,
          burner_lit: true,
          burner_open: 0.45,
          switch_closed: true,
          throttle: 0.7
        },
        env
      )

    {ship_vx, _ship_vy, ship_vz} = sim.state.vel

    sim =
      Simulator.step_many(
        sim,
        35,
        %ControlInput{
          burner_lit: true,
          burner_open: 0.45,
          port_switch_closed: true,
          starboard_switch_closed: true,
          throttle: 0.7,
          captain_mode: :free_world
        },
        env
      )

    captain_free = Enum.find(sim.state.passengers, &(&1.id == "captain"))
    assert captain_free.mode == :free_world
    assert_in_delta sim.state.envelope.passenger_mass_kg, 70.0, 0.1
    {pvx, _pvy, pvz} = captain_free.world_vel
    assert :math.sqrt(pvx * pvx + pvz * pvz) > 0.1
    assert pvx * ship_vx + pvz * ship_vz > 0.0

    # 5. 整数 mJ 闭账全程零误差
    l = sim.state.ledger

    assert l.fuel_spent_mj ==
             l.bag_heat_gain_mj + l.cooling_loss_mj + l.furnace_loss_mj + l.rounding_mj

    assert l.battery_spent_mj == l.propulsion_work_mj + l.electrical_loss_mj
  end

  test "4 级表观重力反馈：干木甲板反倾直立不滑移且上坡慢于下坡；冰面甲板未稳姿立刻打滑撞栏杆，稳姿 brace 可抗滑" do
    {:ok, spec} = Grid.qinglan_airship()
    sim = Simulator.new(spec, origin: {0.0, 2.0, 0.0}, ground_y_m: 2.0, ambient_temp_k: 293.15)
    env = %{ambient_temp_k: 293.15, wind_vec_mps: {0.0, 0.0, 0.0}, wind_gust_mps: 0.0}

    # 先点火加速建立明显抬头爬升姿态（Pitch > +15°）
    sim =
      Simulator.step_many(
        sim,
        480,
        %ControlInput{
          burner_lit: true,
          burner_open: 1.0,
          port_switch_closed: true,
          starboard_switch_closed: true,
          throttle: 0.9,
          captain_mode: :piloting,
          deck_material_id: 49
        },
        env
      )

    assert sim.state.pitch_rad > 0.20

    # 1. 干木甲板（μ=0.60）：松手站立不打滑，且反倾直立角与船体 Pitch 方向相反
    sim_wood =
      Simulator.step_many(
        sim,
        45,
        %ControlInput{
          burner_lit: true,
          burner_open: 0.85,
          port_switch_closed: true,
          starboard_switch_closed: true,
          throttle: 0.85,
          captain_mode: :walking_deck,
          deck_material_id: 49
        },
        env
      )

    cap_wood = Enum.find(sim_wood.state.passengers, &(&1.id == "captain"))
    assert cap_wood.deck_mu == 0.6

    assert cap_wood.sliding == false,
           "expected wood steady, got sliding=#{cap_wood.sliding} tilt=#{cap_wood.apparent_tilt_deg} pitch=#{sim_wood.state.pitch_rad} roll=#{sim_wood.state.roll_rad} vel=#{inspect(cap_wood.local_vel)} pos=#{inspect(cap_wood.local_pos)}"

    assert cap_wood.upright_pitch_rad < -0.15

    # 1b. 级别 2 坡度行走阻力：船头抬头时，向船尾下坡走（walk_forward=-1）快于向船头上坡走（walk_forward=+1）
    sim_down =
      Simulator.step_many(
        sim_wood,
        25,
        %ControlInput{
          burner_lit: true,
          burner_open: 0.85,
          port_switch_closed: true,
          starboard_switch_closed: true,
          throttle: 0.85,
          captain_mode: :walking_deck,
          walk_forward: -1.0,
          walk_right: 0.6,
          deck_material_id: 49
        },
        env
      )

    sim_up =
      Simulator.step_many(
        sim_down,
        25,
        %ControlInput{
          burner_lit: true,
          burner_open: 0.85,
          port_switch_closed: true,
          starboard_switch_closed: true,
          throttle: 0.85,
          captain_mode: :walking_deck,
          walk_forward: 1.0,
          deck_material_id: 49
        },
        env
      )

    cap_down = Enum.find(sim_down.state.passengers, &(&1.id == "captain"))
    cap_up = Enum.find(sim_up.state.passengers, &(&1.id == "captain"))
    assert cap_down.walk_speed_mps > cap_up.walk_speed_mps + 0.3

    # 2. 结冰甲板（ice 20, μ=0.05）+ 船长稳姿 brace=true：船长稳住不打滑；未稳姿司炉员越过 0.28s 缓冲后接地滑行并自动扶栏稳住！
    sim_ice_mid =
      Simulator.step_many(
        sim_wood,
        35,
        %ControlInput{
          burner_lit: true,
          burner_open: 0.85,
          port_switch_closed: true,
          starboard_switch_closed: true,
          throttle: 0.85,
          captain_mode: :walking_deck,
          bracing: true,
          deck_material_id: 20
        },
        env
      )

    cap_braced = Enum.find(sim_ice_mid.state.passengers, &(&1.id == "captain"))
    stoker_mid = Enum.find(sim_ice_mid.state.passengers, &(&1.id == "stoker"))
    assert cap_braced.deck_mu == 0.05
    assert cap_braced.sliding == false
    assert stoker_mid.sliding == true
    assert stoker_mid.grounded == true

    # 3. 接地可控滑行验证：松开稳姿后，横向输入可明显侧切，且顺坡借力 > 逆坡刹车，撞栏杆后自动扶栏退出打滑！
    cap_x_before = elem(cap_braced.local_pos, 0)

    # 3a. 先给 0.15s（9 ticks）未稳姿：尚在 0.28s 失衡缓冲期内，还未进入全面打滑
    sim_grace =
      Simulator.step_many(
        sim_ice_mid,
        9,
        %ControlInput{
          burner_lit: true,
          burner_open: 0.85,
          port_switch_closed: true,
          starboard_switch_closed: true,
          throttle: 0.85,
          captain_mode: :walking_deck,
          bracing: false,
          deck_material_id: 20
        },
        env
      )

    cap_grace = Enum.find(sim_grace.state.passengers, &(&1.id == "captain"))
    assert cap_grace.sliding == false
    assert cap_grace.slip_timer_s > 0.10

    # 3b. 越过缓冲后进入接地可控滑行：推左侧切（walk_right=-1）产生真实横向可控速度，且始终 grounded=true
    sim_carve =
      Simulator.step_many(
        sim_grace,
        20,
        %ControlInput{
          burner_lit: true,
          burner_open: 0.85,
          port_switch_closed: true,
          starboard_switch_closed: true,
          throttle: 0.85,
          captain_mode: :walking_deck,
          walk_right: -1.0,
          bracing: false,
          deck_material_id: 20
        },
        env
      )

    cap_carve = Enum.find(sim_carve.state.passengers, &(&1.id == "captain"))
    assert cap_carve.sliding == true
    assert cap_carve.grounded == true
    assert elem(cap_carve.local_vel, 1) < -0.8

    # 3c. 从同一起点松手不侧切：沿坡向船尾滑行至栏杆，自动触发扶栏（railing_grab=true）并退出打滑（sliding=false），不再卡死！
    sim_ice_rail =
      Simulator.step_many(
        sim_grace,
        150,
        %ControlInput{
          burner_lit: true,
          burner_open: 0.85,
          port_switch_closed: true,
          starboard_switch_closed: true,
          throttle: 0.85,
          captain_mode: :walking_deck,
          bracing: false,
          deck_material_id: 20
        },
        env
      )

    cap_rail = Enum.find(sim_ice_rail.state.passengers, &(&1.id == "captain"))
    assert elem(cap_rail.local_pos, 0) < cap_x_before - 1.0
    assert cap_rail.railing_grab == true
    assert cap_rail.railing_arrested == true
    assert cap_rail.sliding == false
    assert cap_rail.grounded == true

    # 3d. 弱电推进下先碰到左舷，在冰面扶栏向船首走。
    {rail_x, _, rail_z} = cap_rail.local_pos
    assert_in_delta rail_z, -0.65, 0.01

    sim_rail_walk =
      Simulator.step_many(
        sim_ice_rail,
        40,
        %ControlInput{
          burner_lit: true,
          burner_open: 0.85,
          port_switch_closed: true,
          starboard_switch_closed: true,
          throttle: 0.85,
          captain_mode: :walking_deck,
          walk_forward: 1.0,
          bracing: false,
          deck_material_id: 20
        },
        env
      )

    cap_rail_walk = Enum.find(sim_rail_walk.state.passengers, &(&1.id == "captain"))
    assert cap_rail_walk.railing_grab == true
    assert cap_rail_walk.sliding == false
    assert elem(cap_rail_walk.local_pos, 0) - rail_x > 0.35
  end

  test "两段式失重：紧急放气急坠触发负G，稳姿船长紧贴甲板而未稳姿司炉员离地失重漂浮，松开稳姿后双人漂浮，拉平后自然落回甲板" do
    {:ok, spec} = Grid.qinglan_airship()
    sim = Simulator.new(spec, origin: {0.0, 2.0, 0.0}, ground_y_m: 2.0, ambient_temp_k: 293.15)
    env = %{ambient_temp_k: 293.15, wind_vec_mps: {0.0, 0.0, 0.0}, wind_gust_mps: 0.0}

    # 1. 先爬升至高空（AGL > 50m），确保急坠空间充足
    sim_high =
      Simulator.step_many(
        sim,
        900,
        %ControlInput{
          burner_lit: true,
          burner_open: 0.90,
          port_switch_closed: true,
          starboard_switch_closed: true,
          throttle: 0.5,
          captain_mode: :piloting
        },
        env
      )

    assert elem(sim_high.state.pos, 1) > 50.0

    # 2. 触发紧急放气急坠（emergency_vent=true）且船长稳姿 bracing=true：
    #    船长贴在甲板（local_y == 1.0, zero_g_floating == false），未稳姿司炉员双脚离地飘浮（local_y > 1.35, zero_g_floating == true）！
    sim_dive_1 =
      Simulator.step_many(
        sim_high,
        60,
        %ControlInput{
          burner_lit: true,
          burner_open: 0.6,
          port_switch_closed: true,
          starboard_switch_closed: true,
          throttle: 0.5,
          captain_mode: :walking_deck,
          bracing: true,
          emergency_vent: true
        },
        env
      )

    cap_braced = Enum.find(sim_dive_1.state.passengers, &(&1.id == "captain"))
    stk_float = Enum.find(sim_dive_1.state.passengers, &(&1.id == "stoker"))
    assert cap_braced.apparent_g_perp < 0.05
    assert cap_braced.zero_g_floating == false
    assert_in_delta elem(cap_braced.local_pos, 1), 1.0, 0.01
    assert stk_float.zero_g_floating == true
    assert elem(stk_float.local_pos, 1) > 1.35

    # 3. 急坠中船长松开稳姿 bracing=false：船长也在舱内真实离地漂浮（且留在船内不瞬死抛飞）！
    sim_dive_2 =
      Simulator.step_many(
        sim_dive_1,
        55,
        %ControlInput{
          burner_lit: true,
          burner_open: 0.6,
          port_switch_closed: true,
          starboard_switch_closed: true,
          throttle: 0.5,
          captain_mode: :walking_deck,
          bracing: false,
          emergency_vent: true
        },
        env
      )

    cap_float = Enum.find(sim_dive_2.state.passengers, &(&1.id == "captain"))
    assert cap_float.mode == :walking_deck
    assert cap_float.zero_g_floating == true
    assert elem(cap_float.local_pos, 1) > 1.35

    # 4. 关闭放气阀拉平（emergency_vent=false）：恢复正重力，飘浮的船长与司炉员自然落回甲板站稳！
    sim_recover =
      Simulator.step_many(
        sim_dive_2,
        150,
        %ControlInput{
          burner_lit: true,
          burner_open: 0.95,
          port_switch_closed: true,
          starboard_switch_closed: true,
          throttle: 0.6,
          captain_mode: :walking_deck,
          bracing: false,
          emergency_vent: false
        },
        env
      )

    cap_landed = Enum.find(sim_recover.state.passengers, &(&1.id == "captain"))
    stk_landed = Enum.find(sim_recover.state.passengers, &(&1.id == "stoker"))
    assert cap_landed.apparent_g_perp > 0.7
    assert cap_landed.zero_g_floating == false
    assert cap_landed.grounded == true
    assert_in_delta elem(cap_landed.local_pos, 1), 1.0, 0.02
    assert stk_landed.zero_g_floating == false
    assert stk_landed.grounded == true
  end

  test "混装魔导艇空转保留独立电池，推进也不借电" do
    for id <- [:quad_rotor, :mass_repulsor] do
      {:ok, spec} = Grid.by_id(id)
      [stone | _] = Enum.filter(spec.cells, &(&1.role == :anima))

      cells =
        List.replace_at(spec.cells, Enum.find_index(spec.cells, &(&1 == stone)), %{
          stone
          | role: :battery,
            material: 42
        })

      {:ok, mixed} = Grid.compile(%{spec | cells: cells})
      state = Propulsion.new(mixed)

      for controls <- [%ControlInput{}, %ControlInput{throttle: 1.0, switch_closed: true}] do
        {next, e} = Propulsion.step(state, controls, %{})
        assert e.battery_capacity_j == 500_000
        assert e.battery_remaining_j == e.battery_capacity_j
        assert next.ledger.battery_spent_mj == 0
      end
    end
  end

  test "单拍轻推缺少 15 J 后，亚毫焦回补逐拍累计并在目录吸附时回满" do
    {:ok, spec} = Grid.quad_rotor_skiff()
    sim = Simulator.step(Simulator.new(spec), %ControlInput{switch_closed: true, throttle: 0.015})
    assert sim.state.ledger.anima_propulsion_mj == 15_000
    partial = Simulator.step_many(sim, 300, %ControlInput{}, %{})
    assert partial.state.ledger.anima_recovered_mj > 0
    assert partial.state.ledger.anima_recovered_mj < 15_000
    assert_anima(partial)
    full = Simulator.step_many(partial, 7800, %ControlInput{}, %{})
    assert full.state.repulsor.balance_mj == full.state.repulsor.capacity_mj
    assert full.state.ledger.anima_recovered_mj == 15_000
    assert_anima(full)
  end

  test "不足负势解除储备的非法银行不能负扣款" do
    bank = Repulsor.new(1)

    assert_raise ArgumentError, fn ->
      Repulsor.propel(%{bank | reserves_mj: %{corner: bank.capacity_mj + 1}}, 1 / 60, 1)
    end
  end

  test "双机停转即停扣，无聚灵石无升力，低余额时升力与侧推共享降额" do
    c = %ControlInput{burner_lit: true, burner_open: 1.0, switch_closed: true, throttle: 1.0}

    for id <- [:quad_rotor, :interceptor] do
      {:ok, spec} = Grid.by_id(id)
      {powered, e} = Propulsion.step(Propulsion.new(spec), c, %{})
      assert e.buoyancy_n > e.weight_n
      assert powered.ledger.anima_propulsion_mj > 0
      {off, stopped} = Propulsion.step(powered, %ControlInput{}, %{})
      assert stopped.buoyancy_n == 0 and stopped.anima_propulsion_w == 0
      assert off.ledger.anima_propulsion_mj == powered.ledger.anima_propulsion_mj

      cells = Enum.reject(spec.cells, &(&1.role == :anima))
      {:ok, empty} = Grid.compile(%{spec | cells: cells})
      {dry, idle} = Propulsion.step(Propulsion.new(empty), c, %{})
      assert idle.buoyancy_n == 0 and idle.actual_thrust_n == 0
      assert dry.ledger.anima_propulsion_mj == 0

      stone = Enum.find(spec.cells, &(&1.role == :anima))
      {:ok, small} = Grid.compile(%{spec | cells: [stone | cells]})
      {spent, low} = Propulsion.step(Propulsion.new(small), c, %{dt_s: 4.0})
      assert spent.ledger.anima_propulsion_mj == 1_000_000_000
      assert low.anima_remaining_j == 0
      assert_in_delta low.actual_thrust_n / e.actual_thrust_n, 250 / 510, 1.0e-8
      assert_in_delta low.buoyancy_n / e.buoyancy_n, (250 / 510) ** (2 / 3), 1.0e-8
    end
  end

  test "三款魔导艇只用聚灵石，双侧推进可独立切断且回补、推进和托举同账" do
    for id <- [:quad_rotor, :interceptor, :mass_repulsor] do
      {:ok, spec} = Grid.by_id(id)
      assert spec.battery_cell_count == 0 and spec.anima_cell_count > 0
      refute Enum.any?(spec.cells, &(&1.material in [41, 42]))
      c = %ControlInput{burner_lit: true, burner_open: 1.0, throttle: 1.0, switch_closed: true}
      sim = Simulator.step_many(Simulator.new(spec), 240, c, %{})
      assert elem(sim.state.vel, 0) > 15.0
      assert elem(sim.state.pos, 1) > 2.0
      assert sim.state.ledger.battery_spent_mj == 0
      assert sim.state.ledger.anima_propulsion_mj > 0 and sim.state.ledger.anima_recovered_mj > 0
      assert sim.state.envelope.electric_power_w == 0
      assert sim.state.envelope.circuit_current_a == 0
      assert_anima(sim)

      for port <- [true, false] do
        turn =
          Simulator.step(sim, %{c | port_switch_closed: port, starboard_switch_closed: not port})

        e = turn.state.envelope
        assert e.port_thrust_n > 0 == port
        assert e.starboard_thrust_n == 0 == port
        assert e.yaw_torque_nm * if(port, do: 1, else: -1) > 0
        assert_anima(turn)
      end
    end
  end

  test "星穹涵道四旋翼艇：零煤无气囊，魔导旋翼瞬时起飞、0 mJ 灵炁账误差、支持急坠失重" do
    {:ok, spec} = Grid.arcane_skiff()
    assert spec.kind == :quad_rotor
    assert spec.id == "quad_rotor_skiff_v1"
    assert length(spec.rotors) == 4
    assert_in_delta spec.rotor_swept_area_m2, 9 * :math.pi(), 1.0e-10
    missing = Enum.reject(spec.cells, &(&1.pos == {5, 0, -5}))
    assert {:error, :invalid_ducts} = Grid.compile(%{spec | cells: missing})

    assert Grid.catalog() == [
             "qinglan_airship_v2",
             "quad_rotor_skiff_v1",
             "ironclad_rover_v1",
             "mass_repulsor_barge_v1"
           ]

    assert spec.fuel_cell_count == 0
    assert spec.envelope_volume_m3 == 0.0
    assert spec.battery_cell_count == 0
    assert length(spec.thrusters) == 2

    sim = Simulator.new(spec, origin: {0.0, 2.0, 0.0}, ground_y_m: 2.0, ambient_temp_k: 293.15)
    env = %{ambient_temp_k: 293.15, wind_vec_mps: {0.0, 0.0, 0.0}, wind_gust_mps: 0.0}

    # 1. 打开涵道旋翼（burner_lit=true, burner_open=0.9）+ 双侧推进器：零预热直接起飞，且由灵炁供能
    sim_air =
      Simulator.step_many(
        sim,
        240,
        %ControlInput{
          burner_lit: true,
          burner_open: 0.92,
          port_switch_closed: true,
          starboard_switch_closed: true,
          throttle: 0.85,
          yaw_input: 0.75,
          captain_mode: :piloting
        },
        env
      )

    assert sim_air.state.grounded == false
    assert elem(sim_air.state.pos, 1) > 22.0
    assert sim_air.state.envelope.anima_propulsion_w > 100_000.0
    assert sim_air.state.ledger.fuel_spent_mj == 0
    assert sim_air.state.ledger.battery_spent_mj == 0
    assert_anima(sim_air)

    assert sim_air.state.ledger.battery_spent_mj ==
             sim_air.state.ledger.propulsion_work_mj + sim_air.state.ledger.electrical_loss_mj

    # 2. 关闭涵道旋翼：升力电流严格归零，浮力归零
    sim_cut =
      Simulator.step_many(
        sim_air,
        35,
        %ControlInput{
          burner_lit: false,
          burner_open: 0.0,
          port_switch_closed: false,
          starboard_switch_closed: false
        },
        env
      )

    assert sim_cut.state.envelope.lift_current_a == 0.0
    assert sim_cut.state.envelope.buoyancy_n == 0.0
  end

  test "赤铁蒸汽履带战车（ironclad_rover）：燃煤蒸汽发电机实时充能电容（0 mJ 误差）+ 零半径原地坦克掉头 + 起伏丘陵冲坡飞跃" do
    {:ok, spec} = Grid.ironclad_rover()
    assert spec.kind == :ground_vehicle
    assert spec.fuel_cell_count == 2
    assert spec.battery_cell_count == 4
    assert length(spec.thrusters) == 2

    sim = Simulator.new(spec, origin: {0.0, 2.0, 0.0}, ground_y_m: 2.0, ambient_temp_k: 293.15)
    env = %{ambient_temp_k: 293.15, wind_vec_mps: {0.0, 0.0, 0.0}, wind_gust_mps: 0.0}

    # 1. 点燃燃煤锅炉 + 原地零半径坦克掉头（throttle=0.0, yaw_input=1.0 → 左履带正转、右履带反转！）
    sim_spin =
      Simulator.step_many(
        sim,
        180,
        %ControlInput{
          burner_lit: true,
          burner_open: 1.0,
          port_switch_closed: true,
          starboard_switch_closed: true,
          throttle: 0.0,
          yaw_input: 1.0,
          captain_mode: :piloting
        },
        env
      )

    assert sim_spin.state.grounded == true
    assert elem(sim_spin.state.pos, 0) == 0.0
    assert sim_spin.state.envelope.electric_power_w <= 144
    assert sim_spin.state.envelope.battery_capacity_j == 2_000_000
    assert sim_spin.state.ledger.steam_work_mj > 0
    assert sim_spin.state.envelope.port_rpm > 10.0
    assert sim_spin.state.envelope.starboard_rpm < -10.0
    assert abs(sim_spin.state.yaw_rate) > 0.35

    # 锅炉升温后，蒸汽发电机必须真实向蓄能电容充能，且热/电双账本 0 mJ 闭合！
    assert 0 < sim_spin.state.envelope.generator_power_w and
             sim_spin.state.envelope.generator_power_w <= 3000.0

    assert sim_spin.state.ledger.generator_recharge_mj > 0

    {_, single} =
      Propulsion.step(
        sim_spin.propulsion,
        %ControlInput{
          burner_lit: true,
          burner_open: 1.0,
          throttle: 1.0,
          port_switch_closed: true
        },
        %{}
      )

    assert single.port_current_a > 0 and single.starboard_current_a == 0.0
    assert single.port_thrust_n > 0 and single.starboard_thrust_n == 0.0

    l = sim_spin.state.ledger

    assert l.fuel_spent_mj ==
             l.bag_heat_gain_mj + l.cooling_loss_mj + l.furnace_loss_mj + l.generator_recharge_mj +
               l.steam_work_mj +
               l.rounding_mj

    assert l.battery_spent_mj == l.propulsion_work_mj + l.electrical_loss_mj

    # 2. 全速驶过起伏丘陵后按 [V] 冲坡飞跃弹射：战车短暂腾空离地，货厢未稳姿乘员进入短暂失重！
    sim_drive =
      Simulator.step_many(
        sim_spin,
        120,
        %ControlInput{
          burner_lit: true,
          burner_open: 0.9,
          port_switch_closed: true,
          starboard_switch_closed: true,
          throttle: 0.95,
          yaw_input: 0.0,
          captain_mode: :walking_deck
        },
        env
      )

    assert 0 < elem(sim_drive.state.pos, 0) ** 2 + elem(sim_drive.state.pos, 2) ** 2
    {vx, _, vz} = sim_drive.state.vel
    assert :math.sqrt(vx ** 2 + vz ** 2) <= 3.3

    assert round(sim_spin.state.envelope.battery_remaining_j * 1000) ==
             2_000_000_000 + l.generator_recharge_mj - l.battery_spent_mj

    sim_jump =
      Simulator.step_many(
        sim_drive,
        15,
        %ControlInput{
          burner_lit: true,
          burner_open: 0.9,
          port_switch_closed: true,
          starboard_switch_closed: true,
          throttle: 0.95,
          captain_mode: :walking_deck,
          emergency_vent: true
        },
        env
      )

    assert sim_jump.state.grounded == false
    assert elem(sim_jump.state.pos, 1) > sim_drive.state.pos |> elem(1)
  end

  test "DemoServer 暴露双侧推进器、左右开关与全体乘员状态" do
    {:ok, pid} = DemoServer.start_link(name: nil, port: 0, auto_demo: false)
    spec = DemoServer.get_spec(pid)
    assert length(spec.thrusters) == 2

    st = DemoServer.get_state(pid)
    assert length(st.passengers) == 2

    updated =
      DemoServer.update_control(pid, %{
        "port_switch_closed" => true,
        "starboard_switch_closed" => false,
        "throttle" => 0.9
      })

    assert updated.throttle == 0.9
    GenServer.stop(pid)
  end

  test "四个盘面等载，升力取自实际轴功率，地效和密度随离地高度衰减" do
    {:ok, spec} = Grid.quad_rotor_skiff()

    for id <- ["arcane_skiff_v1", "arcane_skiff", :magic_flyer],
        do: assert(Grid.by_id(id) == {:ok, spec})

    assert Enum.sort(Enum.map(spec.rotors, & &1.id)) == [
             :rotor_fl,
             :rotor_fr,
             :rotor_rl,
             :rotor_rr
           ]

    controls = %ControlInput{burner_lit: true, burner_open: 0.65}

    [low, mid, high] =
      for h <- [0.0, 20.0, 480.0] do
        sim = Simulator.new(spec, origin: {0.0, 2.0 + h, 0.0}, ground_y_m: 2.0)
        e = Simulator.step(sim, controls).state.envelope
        assert e.anima_capacity_j == 12_000_000
        assert e.anima_propulsion_w > 0
        assert_in_delta e.air_density_kg_m3, 1.204 * :math.exp(-h / 240), 1.0e-9
        assert_in_delta e.ground_effect_factor, 1 + 0.18 * :math.exp(-h / 4), 1.0e-9

        expected =
          :math.pow(
            2 * e.air_density_kg_m3 * spec.rotor_swept_area_m2 *
              (e.anima_propulsion_w * 0.78) ** 2,
            1 / 3
          )

        assert_in_delta e.buoyancy_n, expected * e.ground_effect_factor, 1.0e-6
        e
      end

    assert low.buoyancy_n > low.weight_n
    assert low.buoyancy_n > mid.buoyancy_n and mid.buoyancy_n > high.buoyancy_n
    assert mid.buoyancy_n < mid.weight_n
    hover = Simulator.step_many(Simulator.new(spec), 1200, controls, %{})
    assert_in_delta elem(hover.state.pos, 1) - 2, 6.0, 0.5
    assert abs(elem(hover.state.vel, 1)) < 0.1

    # 同一大开度在地面有余力，超出密度升限后仍有轴功率但已托不住船。
    climb = %{controls | burner_open: 0.92}

    ceiling =
      Simulator.new(spec, origin: {0.0, 502.0, 0.0}, ground_y_m: 2.0) |> Simulator.step(climb)

    assert ceiling.state.envelope.anima_propulsion_w > 0
    assert elem(ceiling.state.vel, 1) < 0
  end

  test "有限半空间在边界外为零，势能负梯度给出带符号的力" do
    for q <- [-0.003, 0.005], h <- [0.1, 9.0, 24.0] do
      delta = 1.0e-4
      eval = fn y -> Repulsor.half_space(y, 26.0, 2700.0, q) end
      {force, _} = eval.(h)
      assert_in_delta force, :math.pi() * 2700 * q * 676 / 3 * (1 - h * h / 676) ** 3, 1.0e-8

      assert_in_delta force,
                      (elem(eval.(h - delta), 1) - elem(eval.(h + delta), 1)) / (2 * delta),
                      1.0e-5

      assert eval.(26.0) == {0.0, 0.0}
      assert eval.(27.0) == {0.0, 0.0}
    end
  end

  @hover %ControlInput{burner_lit: true, burner_open: 1.0}
  test "浮舟四角托举，岩层稳悬、水面降低、深谷下沉，关阻尼持续振荡" do
    {:ok, spec} = Grid.mass_repulsor_barge()
    assert length(spec.cells) in 90..120
    assert length(spec.repulsor_units) == 4
    assert spec.anima_cell_count == 12 and Enum.count(spec.cells, &(&1.material == 91)) == 12
    assert spec.battery_cell_count == 0 and spec.fuel_cell_count == 0
    assert spec.envelope_volume_m3 == 0.0
    start = Simulator.new(spec)
    rising = Simulator.step_many(start, 30, @hover, %{})
    assert rising.state.envelope.damping_heat_w > 0
    steady = Simulator.step_many(rising, 1170, @hover, %{})
    assert 9.0 <= elem(steady.state.pos, 1) - 2 and elem(steady.state.pos, 1) - 2 <= 12.0
    assert abs(elem(steady.state.vel, 1)) < 0.05
    assert steady.state.envelope.anima_maintenance_w > 0
    assert steady.state.ledger.anima_recovered_mj > 0
    assert_anima(steady)
    off = %{@hover | repulsor_damping_on: false}
    bouncing = Simulator.step_many(start, 360, off, %{})

    {speeds, _} =
      Enum.map_reduce(1..300, bouncing, fn _, sim ->
        sim = Simulator.step(sim, off)
        assert sim.state.envelope.damping_heat_w == 0.0
        {elem(sim.state.vel, 1), sim}
      end)

    assert Enum.max(speeds) > 1 and Enum.min(speeds) < -1

    water =
      Simulator.new(spec, origin: {40.0, 2.0, 0.0}) |> Simulator.step_many(1200, @hover, %{})

    assert water.state.envelope.substrate_kind == :water
    assert 2.5 <= elem(water.state.pos, 1) - 2 and elem(water.state.pos, 1) - 2 <= 5.0

    canyon =
      Simulator.new(spec, origin: {-40.0, 2.0, 0.0}) |> Simulator.step_many(600, @hover, %{})

    assert canyon.state.envelope.substrate_kind == :chasm
    assert elem(canyon.state.pos, 1) < 0.0
    dive = Simulator.step_many(steady, 24, %{@hover | emergency_vent: true}, %{})
    assert dive.state.envelope.repulsor_potential_j == 0.0
    assert Enum.any?(dive.state.passengers, & &1.zero_g_floating)
  end

  test "零耦合可单独开阻尼，四角的机械损失只计一次" do
    c = ControlInput.normalize(%{repulsor_q_scale: -2, repulsor_radius_m: 50})
    assert {c.repulsor_q_scale, c.repulsor_radius_m, c.repulsor_damping_on} == {-1.0, 45.0, true}
    {:ok, spec} = Grid.by_id("mass_repulsor")

    # 无乘员、水平、只受重力的首拍使四角获得相同下落速度，第二拍仅开阻尼。
    start = Simulator.new(spec, origin: {0.0, 8.0, 0.0}, ground_y_m: 2.0, passengers: [])
    free = Simulator.step(start, %ControlInput{repulsor_damping_on: false})
    damped = Simulator.step(free, %ControlInput{})
    e = damped.state.envelope
    vy = elem(free.state.vel, 1)
    assert_in_delta vy, -9.81 / 60, 1.0e-9
    assert e.repulsor_q == 0.0 and e.repulsor_potential_j == 0.0
    assert e.buoyancy_n > 0.0
    assert_in_delta e.damping_heat_w, -e.buoyancy_n * vy, 1.0e-8
    assert damped.state.ledger.damping_heat_mj == round(e.damping_heat_w * 1000 / 60)
    assert_anima(damped)
  end

  test "负势能在接近、换号、调半径与解除时足额，缩小储能阵列限幅" do
    {:ok, spec} = Grid.mass_repulsor_barge()
    anchor = %{@hover | repulsor_q_scale: -0.6}
    start = Simulator.new(spec) |> Simulator.step_many(600, @hover, %{})

    held =
      Enum.reduce(1..240, start, fn _, sim ->
        sim = Simulator.step(sim, anchor)
        e = sim.state.envelope
        assert e.repulsor_potential_j < 0
        assert e.attraction_reserve_j >= -e.repulsor_potential_j
        assert e.anima_remaining_j >= e.attraction_reserve_j
        assert_anima(sim)
        sim
      end)

    assert held.state.grounded
    resized = Simulator.step(held, %{anchor | repulsor_radius_m: 45.0})
    assert resized.state.envelope.repulsor_potential_j < held.state.envelope.repulsor_potential_j
    # 已锚定，改半径时没有位移功，参数功必须等于势能差。
    assert resized.state.ledger.repulsor_motion_work_mj ==
             held.state.ledger.repulsor_motion_work_mj

    assert resized.state.ledger.repulsor_parameter_work_mj -
             held.state.ledger.repulsor_parameter_work_mj ==
             round(resized.state.envelope.repulsor_potential_j * 1000) -
               round(held.state.envelope.repulsor_potential_j * 1000)

    assert_anima(resized)
    released = Simulator.step(resized, %ControlInput{})
    assert released.state.envelope.attraction_reserve_j == 0
    assert_anima(released)
    [stone | _] = Enum.filter(spec.cells, &(&1.material == 91))
    cells = [stone | Enum.reject(spec.cells, &(&1.material == 91))]
    {:ok, small} = Grid.compile(%{spec | cells: cells})
    demand = %{anchor | repulsor_radius_m: 45.0, repulsor_q_scale: -1.0}
    scarce = Simulator.step(Simulator.new(small), demand)
    full = Simulator.step(Simulator.new(spec), demand)
    e = scarce.state.envelope
    assert -full.state.envelope.repulsor_potential_j > e.anima_capacity_j
    assert e.repulsor_q < 0 and e.repulsor_q > full.state.envelope.repulsor_q
    assert e.attraction_reserve_j >= -e.repulsor_potential_j
    assert e.attraction_reserve_j <= e.anima_remaining_j
    assert_anima(scarce)
    thrust = Simulator.step(scarce, %{demand | switch_closed: true, throttle: 1.0})
    assert thrust.state.envelope.anima_remaining_j >= thrust.state.envelope.attraction_reserve_j
    assert_anima(thrust)
  end

  test "演示通过驾驶输入完成跨区、四角配平、降落和锚定释放，旋翼急坠后恢复" do
    {:ok, spec} = Grid.mass_repulsor_barge()
    frames = replay(spec, 36)
    assert frames[2].envelope.damping_heat_w == 0.0
    assert elem(frames[2].pos, 1) > elem(frames[5].pos, 1) + 5
    assert abs(elem(frames[10].vel, 1)) < 0.2
    assert frames[18].envelope.substrate_kind == :water
    assert elem(frames[18].pos, 1) < elem(frames[10].pos, 1) - 5
    assert frames[24].envelope.substrate_kind == :chasm
    assert abs(frames[24].pitch_rad) > 0.05
    assert elem(frames[25].pos, 1) < elem(frames[22].pos, 1) - 3
    assert frames[27].envelope.substrate_kind == :bedrock
    assert elem(frames[27].pos, 1) > elem(frames[25].pos, 1) + 2
    assert frames[30].grounded and frames[30].envelope.repulsor_q < 0
    assert frames[35].envelope.repulsor_q > 0
    assert frames[35].envelope.attraction_reserve_j == 0
    assert frames[35].ledger.anima_propulsion_mj > 0
    assert frames[35].ledger.battery_spent_mj == 0

    assert frames[35].ledger.battery_spent_mj ==
             frames[35].ledger.propulsion_work_mj + frames[35].ledger.electrical_loss_mj

    {:ok, quad} = Grid.quad_rotor_skiff()
    flight = replay(quad, 12)
    assert abs(flight[6].roll_rad) > 0.15
    assert flight[10].envelope.lift_current_a == 0
    assert Enum.any?(flight[10].passengers, & &1.zero_g_floating)
    assert Enum.all?(flight[12].passengers, &(not &1.zero_g_floating))
  end

  defp replay(spec, seconds) do
    {_, frames} =
      Enum.reduce(1..(seconds * 60), {Simulator.new(spec), %{}}, fn i, {sim, frames} ->
        next = Simulator.step(sim, DemoServer.showcase_controls(sim, i / 60))
        frames = if rem(i, 60) == 0, do: Map.put(frames, div(i, 60), next.state), else: frames
        {next, frames}
      end)

    frames
  end

  test "演示桥真实 HTTP 接收吸斥、半径和阻尼，返回两艇挂点与遥测" do
    server = start_supervised!({DemoServer, name: nil, port: 0, vehicle_id: "barge"})
    port = DemoServer.port(server)
    spec = http(port, "GET", "spec", %{})
    assert spec["anima_cell_count"] == 12
    assert length(spec["repulsor_units"]) == 4
    assert %{"id" => "repulsor_fl", "pos" => [5.5, 3.5, -2.5]} = hd(spec["repulsor_units"])

    response =
      http(port, "POST", "control", %{
        repulsor_q_scale: -0.6,
        repulsor_radius_m: 38.0,
        repulsor_damping_on: false
      })

    assert response["repulsor_q_scale"] == -0.6
    assert response["repulsor_radius_m"] == 38.0
    assert response["repulsor_damping_on"] == false
    st = http(port, "GET", "state", %{})
    assert st["substrate_kind"] == "bedrock"
    assert st["substrate_density_kg_m3"] == 2700.0
    assert st["anima_capacity_mj_total"] == 12.0

    for key <-
          ~w(repulsor_potential_j attraction_reserve_j damping_heat_w anima_remaining_mj_total anima_maintenance_kw),
        do: assert(is_number(st[key]))

    quad =
      http(port, "POST", "control", %{
        action: "select_vehicle",
        vehicle_id: "arcane_skiff_v1",
        demo_mode: "manual"
      })

    assert quad["vehicle_kind"] == "quad_rotor"
    assert quad["air_density_kg_m3"] == 1.204
    assert quad["ground_effect_factor"] == 1.18
    spec = http(port, "GET", "spec", %{})
    assert length(spec["rotors"]) == 4
    assert spec["rotor_swept_area_m2"] == quad["rotor_swept_area_m2"]
  end

  defp http(port, method, path, params) do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 2000)

    try do
      body = if method == "GET", do: "", else: Jason.encode!(params)

      :ok =
        :gen_tcp.send(
          socket,
          "#{method} /airship/#{path} HTTP/1.1\r\nHost: localhost\r\nContent-Length: #{byte_size(body)}\r\n\r\n#{body}"
        )

      bytes =
        Stream.repeatedly(fn -> :gen_tcp.recv(socket, 0, 2000) end)
        |> Enum.reduce_while([], fn
          {:ok, data}, acc -> {:cont, [data | acc]}
          {:error, :closed}, acc -> {:halt, IO.iodata_to_binary(Enum.reverse(acc))}
        end)

      ["HTTP/1.1 200 OK" <> _, json] = String.split(bytes, "\r\n\r\n", parts: 2)
      Jason.decode!(json)
    after
      :gen_tcp.close(socket)
    end
  end

  defp assert_anima(sim) do
    l = sim.state.ledger
    e = sim.state.envelope

    assert round(e.anima_capacity_j * 1000) + l.anima_recovered_mj ==
             round(e.anima_remaining_j * 1000) + l.anima_maintenance_mj + l.anima_propulsion_mj +
               l.repulsor_parameter_work_mj + l.repulsor_release_loss_mj

    assert l.repulsor_parameter_work_mj ==
             round(e.repulsor_potential_j * 1000) + l.repulsor_motion_work_mj
  end
end
