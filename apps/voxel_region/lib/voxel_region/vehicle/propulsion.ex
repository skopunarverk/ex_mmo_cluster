defmodule VoxelRegion.Vehicle.Propulsion do
  @moduledoc """
  全局系统功能：热机 2 Hz、魔导艇 60 Hz 实时涌现动力、双侧差动推进偏航力矩与整数 mJ 能量闭账 SSOT。

  直接复用本仓既有涌现求解器：
  - 燃烧：`VoxelRegion.Combustion`（煤矿 `800 MJ/m³`、`400 kW/m³`）；
  - 双支路并行直流电路：`VoxelRegion.DCNetwork.solve/1`（热力载具串联蓄能石总线同时并联左舷支路与右舷支路，
    每侧各带独立开关 41，断开的支路无电流）；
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

  alias VoxelRegion.{Circuit, Combustion, DCNetwork}
  alias VoxelRegion.Vehicle.Repulsor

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

  @battery Circuit.weak_battery()
  @battery_emf_v @battery["battery_volts_per_m"] * 1.0
  @battery_internal_r_ohm 1.0 / @battery["electrical_conductivity"]
  @battery_energy_j @battery["battery_energy_per_macro_j"] * 1.0

  @copper_bus_r_ohm 0.04
  @switch_closed_r_ohm 0.01
  @propulsion_efficiency 0.78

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
    :bank,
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
    batt_cap = spec.battery_cell_count * @battery_energy_j

    %__MODULE__{
      spec: spec,
      tick: 0,
      envelope_temp_k: ambient_temp_k * 1.0,
      fuel_row: %{burning: false, remaining_fuel_j: fuel_cap, power_w: 0.0},
      fuel_capacity_j: fuel_cap,
      battery_stored_j: batt_cap,
      battery_capacity_j: batt_cap,
      bank:
        if(spec.kind in [:quad_rotor, :mass_repulsor], do: Repulsor.new(spec.anima_cell_count)),
      ledger: %EnergyLedger{}
    }
  end

  @doc """
  执行一拍实时涌现步进：
  - `:airship`：煤炉燃烧 + 热气囊集总热力学 + 双支路直流差动螺旋桨；
  - 魔导艇：涵道、双侧推进与质量耦合共用聚灵石余额；
  - `:ground_vehicle`：燃煤蒸汽锅炉 → 蒸汽机械主驱动，弱电辅助差动。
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
          step_arcane(state, controls, ambient_k, env)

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
        anima_recovered_mj: state.ledger.anima_recovered_mj + Map.get(res, :recovered_mj, 0),
        anima_propulsion_mj: state.ledger.anima_propulsion_mj + Map.get(res, :anima_spent_mj, 0),
        steam_work_mj: state.ledger.steam_work_mj + Map.get(res, :steam_work_mj, 0),
        rounding_mj: state.ledger.rounding_mj + res.thermal_round_mj
    }

    next_tick = state.tick + 1

    bank = Map.get(res, :bank)

    envelope = %PowerEnvelope{
      tick: next_tick,
      anima_capacity_j: if(bank, do: bank.capacity_mj / 1000, else: 0.0),
      anima_remaining_j: if(bank, do: bank.balance_mj / 1000, else: 0.0),
      anima_propulsion_w: Map.get(res, :anima_power_w, 0.0),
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
      circuit_current_a: res.port_current_a + res.starboard_current_a,
      port_current_a: res.port_current_a,
      starboard_current_a: res.starboard_current_a,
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
        bank: bank,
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

    dc = step_differential_dc_propulsion(state.battery_stored_j, state.spec, controls, 0.0)
    buoyancy_n = compute_buoyancy(state.spec.envelope_volume_m3, ambient_k, next_temp_k)

    Map.merge(dc, %{
      next_fuel_row: next_fuel_row,
      next_temp_k: next_temp_k,
      buoyancy_n: buoyancy_n,
      burner_power_w: burner_power_w,
      burner_lit: Map.get(next_fuel_row, :burning, false),
      generator_power_w: 0.0,
      fuel_spent_mj: fuel_spent_mj,
      bag_heat_gain_mj: bag_heat_gain_mj,
      cooling_loss_mj: cooling_loss_mj,
      furnace_loss_mj: furnace_loss_mj,
      generator_recharge_mj: 0,
      thermal_round_mj: thermal_round_mj
    })
  end

  # 总距控制转速，按风机相似律请求三次方功率。余额不足时所有推进器同比降额。
  defp step_arcane(state, controls, ambient_k, env) do
    dt = Map.get(env, :dt_s, @tick_s)
    rotor? = state.spec.kind == :quad_rotor

    collective =
      if rotor? and controls.burner_lit and not controls.emergency_vent,
        do: controls.burner_open,
        else: 0.0

    {port, stbd} = differential(controls, if(rotor?, do: 0.78, else: 0.65))
    lift_w = 450_000.0 * collective ** 3
    side_w = if rotor?, do: 30_000.0, else: 92_000.0
    demand_w = lift_w + side_w * (abs(port) + abs(stbd))
    {bank, recovered, paid} = Repulsor.propel(state.bank, dt, round(demand_w * dt * 1000))
    power_w = paid / (dt * 1000)
    scale = if demand_w > 0, do: power_w / demand_w, else: 0.0
    shaft_w = lift_w * scale * @propulsion_efficiency

    h = max(0.0, Map.get(env, :altitude_agl_m, 0.0))
    rho = @ref_air_density * :math.exp(-h / 240.0)
    ground = if rotor?, do: 1.0 + 0.18 * :math.exp(-h / 4.0), else: 1.0
    lift = :math.pow(2 * rho * state.spec.rotor_swept_area_m2 * shaft_w * shaft_w, 1 / 3) * ground
    thrust = side_w * scale * @propulsion_efficiency / 1000 * if(rotor?, do: 170.0, else: 110.0)

    %{
      bank: bank,
      recovered_mj: recovered,
      anima_spent_mj: paid,
      anima_power_w: power_w,
      port_thrust_n: port * thrust,
      starboard_thrust_n: stbd * thrust,
      yaw_torque_nm: torque(state.spec, port * thrust, stbd * thrust),
      max_thrust_n: 2 * thrust,
      port_rpm: port * scale * 1250.0,
      starboard_rpm: stbd * scale * 1250.0,
      next_batt_j: state.battery_stored_j,
      bus_v: 0.0,
      port_current_a: 0.0,
      starboard_current_a: 0.0,
      electric_power_w: 0.0,
      batt_spent_mj: 0,
      prop_work_mj: 0,
      elec_loss_mj: 0,
      next_fuel_row: state.fuel_row,
      next_temp_k: ambient_k,
      buoyancy_n: lift,
      air_density_kg_m3: rho,
      ground_effect_factor: ground,
      burner_power_w: 0.0,
      burner_lit: if(rotor?, do: shaft_w > 0, else: controls.burner_lit),
      generator_power_w: 0.0,
      fuel_spent_mj: 0,
      bag_heat_gain_mj: 0,
      cooling_loss_mj: 0,
      furnace_loss_mj: 0,
      generator_recharge_mj: 0,
      thermal_round_mj: 0
    }
  end

  defp step_ground_steam_electric_powertrain(state, controls, ambient_k, airspeed) do
    {next_fuel_row, burner_power_w, fuel_used_j} =
      step_combustion(state.fuel_row, state.spec, controls)

    # 蒸汽轴功与发电共享热机预算。每侧离合器随弱电支路独立启停。
    {port, stbd} = differential(controls, 1.0)
    load = if state.battery_stored_j > 0, do: abs(port) + abs(stbd), else: 0.0

    {next_temp_k, bag_heat_gain_mj, cooling_loss_mj, furnace_loss_mj, fuel_spent_mj,
     thermal_round_mj, gen_w, gen_recharge_mj, batt_after_charge, steam_mj} =
      step_steam_boiler_and_generator(
        state.envelope_temp_k,
        ambient_k,
        fuel_used_j,
        airspeed,
        state.battery_stored_j,
        state.battery_capacity_j,
        load
      )

    shaft_w = if load > 0, do: steam_mj / (1000 * @tick_s * load), else: 0.0
    dc = step_differential_dc_propulsion(batt_after_charge, state.spec, controls, shaft_w)

    Map.merge(dc, %{
      next_fuel_row: next_fuel_row,
      next_temp_k: next_temp_k,
      buoyancy_n: 0.0,
      burner_power_w: burner_power_w,
      burner_lit: Map.get(next_fuel_row, :burning, false),
      generator_power_w: gen_w,
      steam_work_mj: steam_mj,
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
         batt_cap_j,
         load
       ) do
    fuel_spent_mj = round(fuel_used_j * 1000.0)
    captured_j = fuel_used_j * @furnace_capture_efficiency
    furnace_loss_j = max(fuel_used_j - captured_j, 0.0)

    # 锅炉温差超过 20 K 后按卡诺效率折减，主轴优先，发电不超过电池空余容量。
    carnot_eff =
      if temp_k > ambient_k + 20.0, do: min(0.32, 0.65 * (1.0 - ambient_k / temp_k)), else: 0.0

    budget_j = captured_j * carnot_eff
    steam_mj = floor(min(3_200.0 * load * @tick_s, budget_j) * 1000)
    steam_j = steam_mj / 1000
    max_gen_w = 3_000.0 * clamp((temp_k - ambient_k - 20.0) / 160.0, 0.0, 1.0)
    headroom_mj = round((batt_cap_j - batt_j) * 1000)

    gen_recharge_mj =
      min(headroom_mj, floor(min(max_gen_w * @tick_s, budget_j - steam_j) * 1000))

    gen_j = gen_recharge_mj / 1000

    cooling_g = 1_100.0 * (1.0 + 0.03 * airspeed_mps)
    p_net_in_w = (captured_j - steam_j - gen_j) / @tick_s
    c = 12_000.0

    raw_next_k =
      (c * temp_k + @tick_s * (p_net_in_w + cooling_g * ambient_k)) / (c + @tick_s * cooling_g)

    next_k = min(560.0, max(ambient_k - 5.0, raw_next_k))

    boiler_gain_j = c * (next_k - temp_k)
    cooling_loss_j = captured_j - steam_j - gen_j - boiler_gain_j

    bag_heat_gain_mj = round(boiler_gain_j * 1000.0)
    furnace_loss_mj = round(furnace_loss_j * 1000.0)
    cooling_loss_mj = round(cooling_loss_j * 1000.0)

    rounding_mj =
      fuel_spent_mj -
        (bag_heat_gain_mj + cooling_loss_mj + furnace_loss_mj + gen_recharge_mj + steam_mj)

    {next_k, bag_heat_gain_mj, cooling_loss_mj, furnace_loss_mj, fuel_spent_mj, rounding_mj,
     gen_j / @tick_s, gen_recharge_mj, (round(batt_j * 1000) + gen_recharge_mj) / 1000, steam_mj}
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
  # 左右通道的混控与力矩共用一套公式，直流求解只供热力载具使用。
  # ---------------------------------------------------------------------------

  defp differential(c, gain) do
    yaw = c.yaw_input * gain
    port = if c.port_switch_closed, do: clamp(c.throttle + yaw, -1.0, 1.0), else: 0.0
    stbd = if c.starboard_switch_closed, do: clamp(c.throttle - yaw, -1.0, 1.0), else: 0.0
    {port, stbd}
  end

  defp torque(spec, port, stbd) do
    -thruster_lever_z(spec.thrusters, :port, -3.0) * port -
      thruster_lever_z(spec.thrusters, :starboard, 3.0) * stbd
  end

  defp step_differential_dc_propulsion(battery_j, spec, controls, steam_w) do
    ground? = spec.kind == :ground_vehicle
    n = spec.battery_cell_count
    emf = if battery_j > 0, do: n * @battery_emf_v, else: 0.0
    {port, stbd} = differential(controls, if(ground?, do: 1.0, else: 0.65))

    # 双侧并联负载匹配串联内阻。无电源或开路时不构造虚拟电池。
    r = n * @battery_internal_r_ohm
    motor_r = if ground?, do: 2.0, else: 3.0
    bus_r = @copper_bus_r_ohm / 2

    branches =
      for {side, cmd} <- [port: port, starboard: stbd],
          emf > 0 and abs(cmd) > 0.0,
          do: {side, motor_r / abs(cmd)}

    edges =
      for {_, load} <- branches,
          do: %{a: :bus, b: :neg, r: load + @switch_closed_r_ohm + bus_r, emf: 0.0}

    {current, voltage, motors} =
      if edges == [] do
        {0.0, emf, %{}}
      else
        source = %{a: :neg, b: :bus, r: r + bus_r, emf: -emf}
        %{currents: [i | currents], volts: v} = DCNetwork.solve([source | edges])

        motors =
          for {{side, load}, amps} <- Enum.zip(branches, currents),
              into: %{},
              do: {side, {abs(amps), amps * amps * load}}

        {abs(i), abs(v.bus - v.neg), motors}
      end

    want_j = emf * current * @tick_s
    requested = round(want_j * 1000)
    spent = min(requested, round(battery_j * 1000))
    scale = if requested > 0, do: spent / requested, else: 0.0
    {ip, pp} = Map.get(motors, :port, {0.0, 0.0})
    {is, ps} = Map.get(motors, :starboard, {0.0, 0.0})
    electric_w = (pp + ps) * scale
    work = min(spent, round(electric_w * @propulsion_efficiency * @tick_s * 1000))
    thrust_per_kw = if ground?, do: 300.0, else: 550.0

    side = fn cmd, amps, power ->
      sign = if cmd < 0, do: -1.0, else: 1.0

      force =
        (sign * power * scale * @propulsion_efficiency + cmd * steam_w) * thrust_per_kw / 1000

      current = amps * :math.sqrt(scale)
      {force, current, sign * current * 30.0}
    end

    {fp, ip, rp} = side.(port, ip, pp)
    {fs, is, rs} = side.(stbd, is, ps)
    max_w = if emf > 0, do: emf * emf / (4 * r), else: 0.0

    %{
      next_batt_j: (round(battery_j * 1000) - spent) / 1000,
      bus_v: voltage,
      port_current_a: ip,
      starboard_current_a: is,
      electric_power_w: electric_w,
      port_thrust_n: fp,
      starboard_thrust_n: fs,
      yaw_torque_nm: torque(spec, fp, fs),
      max_thrust_n: (max_w * @propulsion_efficiency + 2 * steam_w) * thrust_per_kw / 1000,
      port_rpm: rp,
      starboard_rpm: rs,
      batt_spent_mj: spent,
      prop_work_mj: work,
      elec_loss_mj: spent - work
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
