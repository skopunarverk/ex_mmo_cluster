defmodule VoxelRegion.Vehicle.Propulsion do
  @moduledoc """
  全局系统功能：热机 2 Hz、电艇 60 Hz 实时涌现动力、双侧差动推进偏航力矩与整数 mJ 能量闭账 SSOT。

  直接复用本仓既有涌现求解器：
  - 燃烧：`VoxelRegion.Combustion`（煤矿 `800 MJ/m³`、`400 kW/m³`）；
  - 双支路并行直流电路：`VoxelRegion.DCNetwork.solve/1`（6 格串联蓄能石总线同时并联左舷支路与右舷支路，
    每侧各带独立开关 41；断开任一侧开关经 Tarjan 桥剪枝返回严格 `0.0 A`，形成真实不对称推力偏航！）；
  - 差动转向涌现：由编译出的推进器力臂 `r_z` 按物理力矩公式 `τ_yaw = Σ(-r_z · F_x)` 直接得出偏航力矩；
  - 载人质量耦合：在船乘员质量计入总重与实时质心偏移 `com_shift_m`（人在甲板上走动真实微调俯仰/侧倾！）。
  """

  alias MmoContracts.Vehicle.{
    ControlInput,
    EnergyLedger,
    Passenger,
    PowerEnvelope,
    Spec,
    Thruster
  }

  alias VoxelRegion.{Combustion, DCNetwork}

  @tick_ms 500
  @tick_s 0.5
  @gravity 9.81

  @ref_temp_k 293.15
  @ref_air_density 1.204
  # 灵热浮囊有效介质倍率（含 2 名乘员 ~150 kg 后总重 ~1450 kg，ΔT ≈ +85 K 时起飞）
  @buoyancy_medium_scale 20.0

  @coal_material %{
    "ignition_kelvin" => 673.15,
    "fuel_energy_per_macro_j" => 800_000_000.0,
    "burn_power_per_macro_w" => 400_000.0
  }

  @battery_emf_v 24.0
  @battery_internal_r_ohm 0.05
  @battery_energy_j 10_000_000.0

  @copper_bus_r_ohm 0.04
  @switch_closed_r_ohm 0.01
  # 双侧并行电机：单台满载等效电阻 0.85 Ω（两台并联 ≈ 0.425 Ω）
  @motor_min_r_ohm 0.85
  @propulsion_efficiency 0.78
  @thrust_n_per_kw 275.0

  @envelope_heat_capacity_j_per_k 15_000.0
  @envelope_base_cooling_w_per_k 1_650.0
  @furnace_capture_efficiency 0.88
  @max_envelope_temp_k 540.0

  defstruct [
    :spec,
    :tick,
    :envelope_temp_k,
    :fuel_row,
    :fuel_capacity_j,
    :battery_stored_j,
    :battery_capacity_j,
    :ledger
  ]

  @type t :: %__MODULE__{}

  def tick_ms, do: @tick_ms
  def gravity, do: @gravity

  @doc "初始化载具涌现动力状态（按载具 `kind` 自适应满煤/零煤、满电初始态）。"
  @spec new(Spec.t(), number()) :: t()
  def new(%Spec{} = spec, ambient_temp_k \\ @ref_temp_k) do
    fuel_vol = spec.fuel_cell_count * 1.0
    fuel_cap = if fuel_vol > 0.0, do: Combustion.capacity_j(@coal_material, fuel_vol), else: 0.0
    batt_cap = max(spec.battery_cell_count, 1) * @battery_energy_j

    %__MODULE__{
      spec: spec,
      tick: 0,
      envelope_temp_k: ambient_temp_k * 1.0,
      fuel_row: %{burning: false, remaining_fuel_j: fuel_cap, power_w: 0.0},
      fuel_capacity_j: fuel_cap,
      battery_stored_j: batt_cap,
      battery_capacity_j: batt_cap,
      ledger: %EnergyLedger{}
    }
  end

  @doc """
  执行一拍实时涌现步进：
  - `:airship`：煤炉燃烧 + 热气囊集总热力学 + 双支路直流差动螺旋桨；
  - 电艇：四旋翼的升力与双侧推进器并联，浮舟仅侧推用电；
  - `:ground_vehicle`：燃煤蒸汽锅炉 → 卡诺热机实时发电充能 → 双侧履带高扭矩直流差动驱动。
  """
  @spec step(t(), ControlInput.t(), map()) :: {t(), PowerEnvelope.t()}
  def step(%__MODULE__{} = state, %ControlInput{} = controls, env) do
    controls = ControlInput.normalize(controls)
    ambient_k = Map.get(env, :ambient_temp_k, @ref_temp_k) * 1.0
    wind_vec = Map.get(env, :wind_vec_mps, {0.0, 0.0, 0.0})
    wind_gust = Map.get(env, :wind_gust_mps, 0.0) * 1.0
    airspeed = max(Map.get(env, :airspeed_mps, 0.0) * 1.0, 0.0)
    passengers = Map.get(env, :passengers, [])

    # 1. 在船乘员总重与实时动态质心偏移（全部载具共用同一份耦合逻辑）
    {total_mass_kg, pax_mass_kg, com_shift} = compute_dynamic_mass_and_com(state.spec, passengers)
    weight_n = total_mass_kg * @gravity

    # 2. 按动力拓扑分派涌现求解（均严格保持整数 mJ 零误差闭账）
    res =
      case state.spec.kind do
        kind when kind in [:quad_rotor, :mass_repulsor] ->
          step_electric(state, controls, ambient_k, env)

        :ground_vehicle ->
          step_ground_steam_electric_powertrain(state, controls, ambient_k, airspeed)

        _ ->
          step_airship_powertrain(state, controls, ambient_k, airspeed)
      end

    next_ledger = %{
      state.ledger
      | fuel_spent_mj: state.ledger.fuel_spent_mj + res.fuel_spent_mj,
        bag_heat_gain_mj: state.ledger.bag_heat_gain_mj + res.bag_heat_gain_mj,
        cooling_loss_mj: state.ledger.cooling_loss_mj + res.cooling_loss_mj,
        furnace_loss_mj: state.ledger.furnace_loss_mj + res.furnace_loss_mj,
        generator_recharge_mj: state.ledger.generator_recharge_mj + res.generator_recharge_mj,
        battery_spent_mj: state.ledger.battery_spent_mj + res.batt_spent_mj,
        propulsion_work_mj: state.ledger.propulsion_work_mj + res.prop_work_mj,
        electrical_loss_mj: state.ledger.electrical_loss_mj + res.elec_loss_mj,
        rounding_mj: state.ledger.rounding_mj + res.thermal_round_mj
    }

    next_tick = state.tick + 1

    envelope = %PowerEnvelope{
      tick: next_tick,
      mass_kg: total_mass_kg,
      passenger_mass_kg: pax_mass_kg,
      com_shift_m: com_shift,
      ambient_temp_k: ambient_k,
      envelope_temp_k: res.next_temp_k,
      buoyancy_n: res.buoyancy_n,
      air_density_kg_m3: Map.get(res, :air_density_kg_m3, @ref_air_density),
      ground_effect_factor: Map.get(res, :ground_effect_factor, 1.0),
      weight_n: weight_n,
      max_thrust_n: res.max_thrust_n,
      actual_thrust_n: res.port_thrust_n + res.starboard_thrust_n,
      port_thrust_n: res.port_thrust_n,
      starboard_thrust_n: res.starboard_thrust_n,
      yaw_torque_nm: res.yaw_torque_nm,
      burner_power_w: res.burner_power_w,
      electric_power_w: res.electric_power_w,
      circuit_current_a: res.port_current_a + res.starboard_current_a + res.lift_current_a,
      port_current_a: res.port_current_a,
      starboard_current_a: res.starboard_current_a,
      lift_current_a: res.lift_current_a,
      generator_power_w: res.generator_power_w,
      circuit_voltage_v: res.bus_v,
      fuel_remaining_j: Map.get(res.next_fuel_row, :remaining_fuel_j, 0.0),
      fuel_capacity_j: state.fuel_capacity_j,
      battery_remaining_j: res.next_batt_j,
      battery_capacity_j: state.battery_capacity_j,
      wind_vec_mps: wind_vec,
      wind_gust_mps: wind_gust,
      burner_lit: res.burner_lit,
      switch_closed: controls.port_switch_closed or controls.starboard_switch_closed,
      port_switch_closed: controls.port_switch_closed,
      starboard_switch_closed: controls.starboard_switch_closed,
      propeller_rpm: (res.port_rpm + res.starboard_rpm) * 0.5,
      port_rpm: res.port_rpm,
      starboard_rpm: res.starboard_rpm
    }

    next_state = %{
      state
      | tick: next_tick,
        envelope_temp_k: res.next_temp_k,
        fuel_row: res.next_fuel_row,
        battery_stored_j: res.next_batt_j,
        ledger: next_ledger
    }

    {next_state, envelope}
  end

  defp step_airship_powertrain(state, controls, ambient_k, airspeed) do
    {next_fuel_row, burner_power_w, fuel_used_j} =
      step_combustion(state.fuel_row, state.spec, controls)

    {next_temp_k, bag_heat_gain_mj, cooling_loss_mj, furnace_loss_mj, fuel_spent_mj,
     thermal_round_mj} =
      step_envelope_thermal(state.envelope_temp_k, ambient_k, fuel_used_j, airspeed)

    dc = step_differential_dc_propulsion(state.battery_stored_j, state.spec, controls, %{})
    buoyancy_n = compute_buoyancy(state.spec.envelope_volume_m3, ambient_k, next_temp_k)

    Map.merge(dc, %{
      next_fuel_row: next_fuel_row,
      next_temp_k: next_temp_k,
      buoyancy_n: buoyancy_n,
      burner_power_w: burner_power_w,
      burner_lit: Map.get(next_fuel_row, :burning, false),
      lift_current_a: 0.0,
      generator_power_w: 0.0,
      fuel_spent_mj: fuel_spent_mj,
      bag_heat_gain_mj: bag_heat_gain_mj,
      cooling_loss_mj: cooling_loss_mj,
      furnace_loss_mj: furnace_loss_mj,
      generator_recharge_mj: 0,
      thermal_round_mj: thermal_round_mj
    })
  end

  # 电艇按运动拍独立供电。高倍率电池每格内阻 1 mΩ，十路铜母线并联。
  defp step_electric(state, controls, ambient_k, env) do
    opts =
      case state.spec.kind do
        :quad_rotor ->
          # 开度控制目标转速，按风机相似律将三次方功率需求映射为支路电导。
          speed =
            if controls.burner_lit and not controls.emergency_vent,
              do: controls.burner_open,
              else: 0.0

          %{
            lift_duty: speed ** 3,
            lift_min_r_ohm: 0.155,
            motor_min_r_ohm: 2.8,
            thrust_n_per_kw: 170.0,
            yaw_mix_gain: 0.78
          }

        :mass_repulsor ->
          %{motor_min_r_ohm: 0.045, thrust_n_per_kw: 110.0}
      end

    dc =
      step_differential_dc_propulsion(
        state.battery_stored_j,
        state.spec,
        controls,
        Map.merge(opts, %{
          cell_r: 0.001,
          bus_r: @copper_bus_r_ohm / 10,
          dt_s: Map.get(env, :dt_s, @tick_s)
        })
      )

    h = max(0.0, Map.get(env, :altitude_agl_m, 0.0))
    rho = @ref_air_density * :math.exp(-h / 240.0)
    ground = if state.spec.kind == :quad_rotor, do: 1.0 + 0.18 * :math.exp(-h / 4.0), else: 1.0
    shaft_w = dc.lift_power_w * @propulsion_efficiency
    lift = :math.pow(2 * rho * state.spec.rotor_swept_area_m2 * shaft_w * shaft_w, 1 / 3) * ground

    Map.merge(dc, %{
      next_fuel_row: state.fuel_row,
      next_temp_k: ambient_k,
      buoyancy_n: lift,
      air_density_kg_m3: rho,
      ground_effect_factor: ground,
      burner_power_w: dc.lift_power_w,
      burner_lit:
        if(state.spec.kind == :quad_rotor, do: dc.lift_current_a > 0.0, else: controls.burner_lit),
      generator_power_w: 0.0,
      fuel_spent_mj: 0,
      bag_heat_gain_mj: 0,
      cooling_loss_mj: 0,
      furnace_loss_mj: 0,
      generator_recharge_mj: 0,
      thermal_round_mj: 0
    })
  end

  # 赤铁蒸汽履带战车：燃煤蒸汽锅炉 → 卡诺热机实时发电充入蓄能石缓冲电容 → 双侧高扭矩履带差动驱动！
  defp step_ground_steam_electric_powertrain(state, controls, ambient_k, airspeed) do
    {next_fuel_row, burner_power_w, fuel_used_j} =
      step_combustion(state.fuel_row, state.spec, controls)

    # 先按蒸汽锅炉热力学演化，并按卡诺效率上限实时抽取部分热功发电充入电容
    {next_temp_k, bag_heat_gain_mj, cooling_loss_mj, furnace_loss_mj, fuel_spent_mj,
     thermal_round_mj, gen_w, gen_recharge_mj, batt_after_charge} =
      step_steam_boiler_and_generator(
        state.envelope_temp_k,
        ambient_k,
        fuel_used_j,
        airspeed,
        state.battery_stored_j,
        state.battery_capacity_j
      )

    # 双侧高扭矩履带直流差动驱动（yaw_mix = 1.0 支持原地零半径坦克掉头！）
    dc =
      step_differential_dc_propulsion(batt_after_charge, state.spec, controls, %{
        motor_min_r_ohm: 0.55,
        thrust_n_per_kw: 720.0,
        yaw_mix_gain: 1.0,
        rpm_per_amp: 3.2
      })

    Map.merge(dc, %{
      next_fuel_row: next_fuel_row,
      next_temp_k: next_temp_k,
      buoyancy_n: 0.0,
      burner_power_w: burner_power_w,
      burner_lit: Map.get(next_fuel_row, :burning, false),
      lift_current_a: 0.0,
      generator_power_w: gen_w,
      fuel_spent_mj: fuel_spent_mj,
      bag_heat_gain_mj: bag_heat_gain_mj,
      cooling_loss_mj: cooling_loss_mj,
      furnace_loss_mj: furnace_loss_mj,
      generator_recharge_mj: gen_recharge_mj,
      thermal_round_mj: thermal_round_mj
    })
  end

  defp step_steam_boiler_and_generator(
         temp_k,
         ambient_k,
         fuel_used_j,
         airspeed_mps,
         batt_j,
         batt_cap_j
       ) do
    fuel_spent_mj = round(fuel_used_j * 1000.0)
    captured_j = fuel_used_j * @furnace_capture_efficiency
    furnace_loss_j = max(fuel_used_j - captured_j, 0.0)

    # 当锅炉温差 > 20 K 时，蒸汽发电机按卡诺上限 0.6 * (1 - T_amb/T_boiler) 抽取热能发电充入蓄能电容
    carnot_eff =
      if temp_k > ambient_k + 20.0, do: min(0.32, 0.65 * (1.0 - ambient_k / temp_k)), else: 0.0

    max_gen_w = 55_000.0 * clamp((temp_k - ambient_k - 20.0) / 160.0, 0.0, 1.0)

    want_gen_j =
      min(
        max_gen_w * @tick_s,
        captured_j * max(carnot_eff, 0.25) +
          max(0.0, (temp_k - ambient_k - 20.0) * 900.0 * carnot_eff)
      )

    headroom_j = max(batt_cap_j - batt_j, 0.0)
    gen_j = min(want_gen_j, headroom_j)

    cooling_g = 1_100.0 * (1.0 + 0.03 * airspeed_mps)
    p_net_in_w = (captured_j - gen_j) / @tick_s
    c = 12_000.0

    raw_next_k =
      (c * temp_k + @tick_s * (p_net_in_w + cooling_g * ambient_k)) / (c + @tick_s * cooling_g)

    next_k = min(560.0, max(ambient_k - 5.0, raw_next_k))

    boiler_gain_j = c * (next_k - temp_k)
    cooling_loss_j = captured_j - gen_j - boiler_gain_j

    bag_heat_gain_mj = round(boiler_gain_j * 1000.0)
    furnace_loss_mj = round(furnace_loss_j * 1000.0)
    cooling_loss_mj = round(cooling_loss_j * 1000.0)
    gen_recharge_mj = round(gen_j * 1000.0)

    rounding_mj =
      fuel_spent_mj - (bag_heat_gain_mj + cooling_loss_mj + furnace_loss_mj + gen_recharge_mj)

    {next_k, bag_heat_gain_mj, cooling_loss_mj, furnace_loss_mj, fuel_spent_mj, rounding_mj,
     gen_j / @tick_s, gen_recharge_mj, batt_j + gen_j}
  end

  @doc "按空气密度与温差计算气囊热浮力（N）。"
  @spec compute_buoyancy(float(), float(), float()) :: float()
  def compute_buoyancy(volume_m3, ambient_k, bag_k)
      when volume_m3 > 0.0 and ambient_k > 100.0 and bag_k > ambient_k do
    rho_amb = @ref_air_density * (@ref_temp_k / ambient_k)
    delta_ratio = 1.0 - ambient_k / bag_k
    volume_m3 * rho_amb * @buoyancy_medium_scale * @gravity * delta_ratio
  end

  def compute_buoyancy(_volume_m3, _ambient_k, _bag_k), do: 0.0

  # ---------------------------------------------------------------------------
  # 乘员质心耦合
  # ---------------------------------------------------------------------------

  defp compute_dynamic_mass_and_com(
         %Spec{total_mass_kg: base_m, center_of_mass: {cx, cy, cz}},
         passengers
       ) do
    onboard = Enum.filter(passengers, fn %Passenger{mode: m} -> m != :free_world end)

    {pax_m, sx, sy, sz} =
      Enum.reduce(onboard, {0.0, 0.0, 0.0, 0.0}, fn %Passenger{
                                                      mass_kg: m,
                                                      local_pos: {px, py, pz}
                                                    },
                                                    {pm, ax, ay, az} ->
        {pm + m, ax + px * m, ay + py * m, az + pz * m}
      end)

    total = base_m + pax_m
    new_cx = (base_m * cx + sx) / total
    new_cy = (base_m * cy + sy) / total
    new_cz = (base_m * cz + sz) / total
    {total, pax_m, {new_cx - cx, new_cy - cy, new_cz - cz}}
  end

  # ---------------------------------------------------------------------------
  # 燃烧与热力学
  # ---------------------------------------------------------------------------

  defp step_combustion(fuel_row, spec, controls) do
    fuel_vol = max(spec.fuel_cell_count, 1) * 1.0

    row =
      if controls.burner_lit and not Combustion.exhausted?(fuel_row) do
        Combustion.ignite(fuel_row, @coal_material, fuel_vol)
      else
        Combustion.extinguish(fuel_row)
      end

    if Map.get(row, :burning, false) and controls.burner_open > 0.0 do
      want_power_w = row.power_w * controls.burner_open
      want_j = want_power_w * @tick_s
      avail_j = max(Map.get(row, :remaining_fuel_j, 0.0), 0.0)
      used_j = min(want_j, avail_j)
      next_row = Combustion.consume(row, used_j)
      {next_row, used_j / @tick_s, used_j}
    else
      {row, 0.0, 0.0}
    end
  end

  defp step_envelope_thermal(temp_k, ambient_k, fuel_used_j, airspeed_mps) do
    fuel_spent_mj = round(fuel_used_j * 1000.0)
    captured_j = fuel_used_j * @furnace_capture_efficiency
    furnace_loss_j = max(fuel_used_j - captured_j, 0.0)

    cooling_g = @envelope_base_cooling_w_per_k * (1.0 + 0.045 * airspeed_mps)
    p_in_w = captured_j / @tick_s
    c = @envelope_heat_capacity_j_per_k

    raw_next_k =
      (c * temp_k + @tick_s * (p_in_w + cooling_g * ambient_k)) / (c + @tick_s * cooling_g)

    next_k = min(@max_envelope_temp_k, max(ambient_k - 5.0, raw_next_k))

    bag_gain_j = c * (next_k - temp_k)
    cooling_loss_j = captured_j - bag_gain_j

    bag_heat_gain_mj = round(bag_gain_j * 1000.0)
    furnace_loss_mj = round(furnace_loss_j * 1000.0)
    cooling_loss_mj = round(cooling_loss_j * 1000.0)
    rounding_mj = fuel_spent_mj - (bag_heat_gain_mj + cooling_loss_mj + furnace_loss_mj)

    {next_k, bag_heat_gain_mj, cooling_loss_mj, furnace_loss_mj, fuel_spent_mj, rounding_mj}
  end

  # ---------------------------------------------------------------------------
  # 双支路并行直流网络 + 差动推力偏航力矩（纯粹由力臂 r_z 与两侧真实电流涌现）
  # ---------------------------------------------------------------------------

  defp step_differential_dc_propulsion(
         battery_j,
         %Spec{} = spec,
         %ControlInput{} = controls,
         opts
       ) do
    n_batt = max(spec.battery_cell_count, 1)
    emf_total = if battery_j > 1.0, do: n_batt * @battery_emf_v, else: 0.0
    r_batt = n_batt * Map.get(opts, :cell_r, @battery_internal_r_ohm)
    bus_r = Map.get(opts, :bus_r, @copper_bus_r_ohm)
    dt = Map.get(opts, :dt_s, @tick_s)

    motor_min_r = Map.get(opts, :motor_min_r_ohm, @motor_min_r_ohm)
    thrust_per_kw = Map.get(opts, :thrust_n_per_kw, @thrust_n_per_kw)
    yaw_mix_gain = Map.get(opts, :yaw_mix_gain, 0.65)
    rpm_per_amp = Map.get(opts, :rpm_per_amp, 8.5)
    lift_duty = Map.get(opts, :lift_duty, 0.0)
    lift_min_r = Map.get(opts, :lift_min_r_ohm, 1.55)

    # 差动混控：右转 (yaw_input > 0) 增大左支路、减小/反转右支路（履带车支持零半径原地掉头！）
    base_t = controls.throttle
    yaw_mix = controls.yaw_input * yaw_mix_gain
    port_cmd = clamp(base_t + yaw_mix, -1.0, 1.0)
    stbd_cmd = clamp(base_t - yaw_mix, -1.0, 1.0)

    port_duty = if controls.port_switch_closed and emf_total > 0.0, do: abs(port_cmd), else: 0.0

    stbd_duty =
      if controls.starboard_switch_closed and emf_total > 0.0, do: abs(stbd_cmd), else: 0.0

    lift_duty_eff = if emf_total > 0.0, do: lift_duty, else: 0.0

    # 理论双侧满推力
    max_thrust_n =
      if (controls.port_switch_closed or controls.starboard_switch_closed) and emf_total > 0.0 do
        m =
          solve_multi_branch_circuit(
            emf_total,
            r_batt,
            bus_r,
            controls.port_switch_closed,
            1.0,
            controls.starboard_switch_closed,
            1.0,
            lift_duty_eff,
            motor_min_r,
            lift_min_r
          )

        (m.p_port_w + m.p_stbd_w) * @propulsion_efficiency / 1000.0 * thrust_per_kw
      else
        0.0
      end

    solved =
      solve_multi_branch_circuit(
        emf_total,
        r_batt,
        bus_r,
        controls.port_switch_closed,
        port_duty,
        controls.starboard_switch_closed,
        stbd_duty,
        lift_duty_eff,
        motor_min_r,
        lift_min_r
      )

    want_j = solved.p_total_w * dt
    used_j = min(want_j, max(battery_j, 0.0))
    scale = if want_j > 0.0, do: used_j / want_j, else: 0.0
    sqrt_scale = :math.sqrt(scale)

    i_port = solved.i_port * sqrt_scale
    i_stbd = solved.i_stbd * sqrt_scale
    i_lift = solved.i_lift * sqrt_scale
    p_port_w = solved.p_port_w * scale
    p_stbd_w = solved.p_stbd_w * scale
    p_lift_w = solved.p_lift_w * scale

    port_sign = if port_cmd >= 0.0, do: 1.0, else: -1.0
    stbd_sign = if stbd_cmd >= 0.0, do: 1.0, else: -1.0

    port_thrust_n =
      if port_duty > 0.01,
        do: port_sign * (p_port_w * @propulsion_efficiency / 1000.0 * thrust_per_kw),
        else: 0.0

    stbd_thrust_n =
      if stbd_duty > 0.01,
        do: stbd_sign * (p_stbd_w * @propulsion_efficiency / 1000.0 * thrust_per_kw),
        else: 0.0

    port_rz = thruster_lever_z(spec.thrusters, :port, -3.0)
    stbd_rz = thruster_lever_z(spec.thrusters, :starboard, 3.0)
    yaw_torque_nm = -port_rz * port_thrust_n - stbd_rz * stbd_thrust_n

    port_rpm = if i_port > 0.1, do: port_sign * min(1250.0, i_port * rpm_per_amp), else: 0.0
    stbd_rpm = if i_stbd > 0.1, do: stbd_sign * min(1250.0, i_stbd * rpm_per_amp), else: 0.0

    mech_power_w = (p_port_w + p_stbd_w + p_lift_w) * @propulsion_efficiency
    batt_spent_mj = round(used_j * 1000.0)
    prop_work_mj = min(batt_spent_mj, round(mech_power_w * dt * 1000.0))
    elec_loss_mj = batt_spent_mj - prop_work_mj

    %{
      next_batt_j: max(battery_j - used_j, 0.0),
      bus_v: solved.bus_v,
      port_current_a: i_port,
      starboard_current_a: i_stbd,
      lift_current_a: i_lift,
      lift_power_w: p_lift_w,
      electric_power_w: p_port_w + p_stbd_w + p_lift_w,
      port_thrust_n: port_thrust_n,
      starboard_thrust_n: stbd_thrust_n,
      yaw_torque_nm: yaw_torque_nm,
      max_thrust_n: max_thrust_n,
      port_rpm: port_rpm,
      starboard_rpm: stbd_rpm,
      batt_spent_mj: batt_spent_mj,
      prop_work_mj: prop_work_mj,
      elec_loss_mj: elec_loss_mj
    }
  end

  defp solve_multi_branch_circuit(
         emf_total,
         r_batt,
         bus_r,
         port_sw?,
         port_duty,
         stbd_sw?,
         stbd_duty,
         lift_duty,
         motor_min_r,
         lift_min_r
       ) do
    base_edges = [
      %{a: :neg, b: :batt_pos, r: r_batt, emf: -emf_total},
      %{a: :batt_pos, b: :bus_split, r: bus_r * 0.5, emf: 0.0}
    ]

    port_active? = port_sw? and port_duty > 0.01 and emf_total > 0.0
    stbd_active? = stbd_sw? and stbd_duty > 0.01 and emf_total > 0.0
    lift_active? = lift_duty > 0.0 and emf_total > 0.0

    r_port = if port_active?, do: motor_min_r / port_duty, else: nil
    r_stbd = if stbd_active?, do: motor_min_r / stbd_duty, else: nil
    r_lift = if lift_active?, do: lift_min_r / lift_duty, else: nil

    {edges, port_idx, stbd_idx, lift_idx} =
      {base_edges, nil, nil, nil}
      |> then(fn {es, pi, si, li} ->
        if port_active? do
          idx = length(es) + 2

          new_es =
            es ++
              [
                %{a: :bus_split, b: :port_sw_out, r: @switch_closed_r_ohm, emf: 0.0},
                %{a: :port_sw_out, b: :port_motor_in, r: bus_r * 0.5, emf: 0.0},
                %{a: :port_motor_in, b: :neg, r: r_port, emf: 0.0}
              ]

          {new_es, idx, si, li}
        else
          {es, pi, si, li}
        end
      end)
      |> then(fn {es, pi, si, li} ->
        if stbd_active? do
          idx = length(es) + 2

          new_es =
            es ++
              [
                %{a: :bus_split, b: :stbd_sw_out, r: @switch_closed_r_ohm, emf: 0.0},
                %{a: :stbd_sw_out, b: :stbd_motor_in, r: bus_r * 0.5, emf: 0.0},
                %{a: :stbd_motor_in, b: :neg, r: r_stbd, emf: 0.0}
              ]

          {new_es, pi, idx, li}
        else
          {es, pi, si, li}
        end
      end)
      |> then(fn {es, pi, si, li} ->
        if lift_active? do
          idx = length(es) + 1

          new_es =
            es ++
              [
                %{a: :bus_split, b: :rotor_in, r: bus_r * 0.5, emf: 0.0},
                %{a: :rotor_in, b: :neg, r: r_lift, emf: 0.0}
              ]

          {new_es, pi, si, idx}
        else
          {es, pi, si, li}
        end
      end)

    %{volts: volts, currents: currents} = DCNetwork.solve(edges)
    i_batt = abs(Enum.at(currents, 0, 0.0))

    bus_v =
      abs(Map.get(volts, :bus_split, Map.get(volts, :batt_pos, 0.0)) - Map.get(volts, :neg, 0.0))

    i_port = if port_idx, do: abs(Enum.at(currents, port_idx, 0.0)), else: 0.0
    i_stbd = if stbd_idx, do: abs(Enum.at(currents, stbd_idx, 0.0)), else: 0.0
    i_lift = if lift_idx, do: abs(Enum.at(currents, lift_idx, 0.0)), else: 0.0
    p_port = if port_active?, do: i_port * i_port * r_port, else: 0.0
    p_stbd = if stbd_active?, do: i_stbd * i_stbd * r_stbd, else: 0.0
    p_lift = if lift_active?, do: i_lift * i_lift * r_lift, else: 0.0
    p_total = emf_total * i_batt

    %{
      bus_v: bus_v,
      i_port: i_port,
      i_stbd: i_stbd,
      i_lift: i_lift,
      p_port_w: p_port,
      p_stbd_w: p_stbd,
      p_lift_w: p_lift,
      p_total_w: p_total
    }
  end

  defp thruster_lever_z(thrusters, id, fallback) do
    case Enum.find(thrusters, &(&1.id == id)) do
      %Thruster{lever_arm: {_rx, _ry, rz}} -> rz
      nil -> fallback
    end
  end

  defp clamp(v, lo, hi), do: max(lo, min(hi, v))
end
