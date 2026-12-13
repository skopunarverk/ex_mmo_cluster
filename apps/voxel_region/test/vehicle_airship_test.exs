defmodule VoxelRegion.VehicleAirshipTest do
  use ExUnit.Case, async: true

  alias MmoContracts.Vehicle.{ControlInput, Spec}
  alias VoxelRegion.Vehicle.{DemoServer, Grid, Propulsion, Simulator}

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
        %ControlInput{port_switch_closed: true, starboard_switch_closed: true, throttle: 0.8, yaw_input: 0.0},
        %{ambient_temp_k: 293.15}
      )

    assert env_straight.port_current_a > 50.0
    assert_in_delta env_straight.port_current_a, env_straight.starboard_current_a, 0.01
    assert_in_delta env_straight.yaw_torque_nm, 0.0, 50.0

    # 断开右舷开关 41（单侧断电故障）：右舷严格 0 A / 0 N，左舷正常供电 → 涌现正向右偏航力矩！
    {prop2, env_asym} =
      Propulsion.step(
        prop1,
        %ControlInput{port_switch_closed: true, starboard_switch_closed: false, throttle: 0.8, yaw_input: 0.0},
        %{ambient_temp_k: 293.15}
      )

    assert env_asym.starboard_current_a == 0.0
    assert env_asym.starboard_thrust_n == 0.0
    assert env_asym.port_current_a > 50.0
    assert env_asym.yaw_torque_nm > 3000.0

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

    assert sim.state.yaw_rad > 0.25
    assert abs(sim.state.roll_rad) > 0.03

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
    assert :math.sqrt(pvx * pvx + pvz * pvz) > 2.0
    assert pvx * ship_vx + pvz * ship_vz > 0.0

    # 5. 整数 mJ 闭账全程零误差
    l = sim.state.ledger
    assert l.fuel_spent_mj == l.bag_heat_gain_mj + l.cooling_loss_mj + l.furnace_loss_mj + l.rounding_mj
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

    # 3c. 从同一起点松手不侧切：沿坡向船尾滑行至船尾栏杆，自动触发扶栏（railing_grab=true）并退出打滑（sliding=false），不再卡死！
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

    # 3d. 扶栏后在冰面上仍能沿船尾栏杆向开阔侧可控移动！
    z_at_rail = elem(cap_rail.local_pos, 2)
    rail_dir = if z_at_rail > 0.5, do: -1.0, else: 1.0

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
          walk_right: rail_dir,
          bracing: false,
          deck_material_id: 20
        },
        env
      )

    cap_rail_walk = Enum.find(sim_rail_walk.state.passengers, &(&1.id == "captain"))
    assert cap_rail_walk.railing_grab == true
    assert cap_rail_walk.sliding == false
    assert abs(elem(cap_rail_walk.local_pos, 2) - z_at_rail) > 0.35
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
          burner_open: 1.0,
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
        65,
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

  test "DemoServer 暴露双侧推进器、左右开关与全体乘员状态" do
    {:ok, pid} = DemoServer.start_link(name: nil, port: 0, auto_demo: false)
    spec = DemoServer.get_spec(pid)
    assert length(spec.thrusters) == 2

    st = DemoServer.get_state(pid)
    assert length(st.passengers) == 2

    updated = DemoServer.update_control(pid, %{"port_switch_closed" => true, "starboard_switch_closed" => false, "throttle" => 0.9})
    assert updated.throttle == 0.9
    GenServer.stop(pid)
  end
end
