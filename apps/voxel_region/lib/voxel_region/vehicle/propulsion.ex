defmodule VoxelRegion.Vehicle.Propulsion do
  @moduledoc """
  全局系统功能：载具 2 Hz（500 ms）实时涌现动力、双侧差动推进偏航力矩与整数 mJ 能量闭账 SSOT。

  直接复用本仓既有涌现求解器：
  - 燃烧：`VoxelRegion.Combustion`（煤矿 `800 MJ/m³`、`400 kW/m³`）；
  - 双支路并行直流电路：`VoxelRegion.DCNetwork.solve/1`（6 格串联蓄能石总线同时并联左舷支路与右舷支路，
    每侧各带独立开关 41；断开任一侧开关经 Tarjan 桥剪枝返回严格 `0.0 A`，形成真实不对称推力偏航！）；
  - 差动转向涌现：由编译出的推进器力臂 `r_z` 按物理力矩公式 `τ_yaw = Σ(-r_z · F_x)` 直接得出偏航力矩；
  - 载人质量耦合：在船乘员质量计入总重与实时质心偏移 `com_shift_m`（人在甲板上走动真实微调俯仰/侧倾！）。
  """

  alias MmoContracts.Vehicle.{ControlInput, EnergyLedger, Passenger, PowerEnvelope, Spec, Thruster}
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

  @doc "初始化载具涌现动力状态（冷态停地，满煤满电）。"
  @spec new(Spec.t(), number()) :: t()
  def new(%Spec{} = spec, ambient_temp_k \\ @ref_temp_k) do
    fuel_vol = max(spec.fuel_cell_count, 1) * 1.0
    fuel_cap = Combustion.capacity_j(@coal_material, fuel_vol)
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
  执行一拍（500 ms）实时涌现步进：燃烧 + 集总热力学 + 双支路并行 `DCNetwork` 差动推力 + 乘员质心耦合。
  """
  @spec step(t(), ControlInput.t(), map()) :: {t(), PowerEnvelope.t()}
  def step(%__MODULE__{} = state, %ControlInput{} = controls, env) do
    controls = ControlInput.normalize(controls)
    ambient_k = Map.get(env, :ambient_temp_k, @ref_temp_k) * 1.0
    wind_vec = Map.get(env, :wind_vec_mps, {0.0, 0.0, 0.0})
    wind_gust = Map.get(env, :wind_gust_mps, 0.0) * 1.0
    airspeed = max(Map.get(env, :airspeed_mps, 0.0) * 1.0, 0.0)
    passengers = Map.get(env, :passengers, [])

    # 1. 在船乘员总重与实时动态质心偏移（仅计入未跳船的乘员）
    {total_mass_kg, pax_mass_kg, com_shift} = compute_dynamic_mass_and_com(state.spec, passengers)

    # 2. 煤炉燃烧（VoxelRegion.Combustion）
    {next_fuel_row, burner_power_w, fuel_used_j} =
      step_combustion(state.fuel_row, state.spec, controls)

    # 3. 气囊集总热演化 + 整数 mJ 热账
    {next_temp_k, bag_heat_gain_mj, cooling_loss_mj, furnace_loss_mj, fuel_spent_mj, thermal_round_mj} =
      step_envelope_thermal(state.envelope_temp_k, ambient_k, fuel_used_j, airspeed)

    # 4. 双支路并行 DCNetwork 差动推进求解 + 物理偏航力矩 τ_yaw = Σ(-r_z · F_x) + 整数 mJ 电账
    dc = step_differential_dc_propulsion(state.battery_stored_j, state.spec, controls)

    # 5. 气囊热浮力
    buoyancy_n = compute_buoyancy(state.spec.envelope_volume_m3, ambient_k, next_temp_k)
    weight_n = total_mass_kg * @gravity

    next_ledger = %EnergyLedger{
      fuel_spent_mj: state.ledger.fuel_spent_mj + fuel_spent_mj,
      bag_heat_gain_mj: state.ledger.bag_heat_gain_mj + bag_heat_gain_mj,
      cooling_loss_mj: state.ledger.cooling_loss_mj + cooling_loss_mj,
      furnace_loss_mj: state.ledger.furnace_loss_mj + furnace_loss_mj,
      battery_spent_mj: state.ledger.battery_spent_mj + dc.batt_spent_mj,
      propulsion_work_mj: state.ledger.propulsion_work_mj + dc.prop_work_mj,
      electrical_loss_mj: state.ledger.electrical_loss_mj + dc.elec_loss_mj,
      rounding_mj: state.ledger.rounding_mj + thermal_round_mj
    }

    next_tick = state.tick + 1

    envelope = %PowerEnvelope{
      tick: next_tick,
      mass_kg: total_mass_kg,
      passenger_mass_kg: pax_mass_kg,
      com_shift_m: com_shift,
      ambient_temp_k: ambient_k,
      envelope_temp_k: next_temp_k,
      buoyancy_n: buoyancy_n,
      weight_n: weight_n,
      max_thrust_n: dc.max_thrust_n,
      actual_thrust_n: dc.port_thrust_n + dc.starboard_thrust_n,
      port_thrust_n: dc.port_thrust_n,
      starboard_thrust_n: dc.starboard_thrust_n,
      yaw_torque_nm: dc.yaw_torque_nm,
      burner_power_w: burner_power_w,
      electric_power_w: dc.electric_power_w,
      circuit_current_a: dc.port_current_a + dc.starboard_current_a,
      port_current_a: dc.port_current_a,
      starboard_current_a: dc.starboard_current_a,
      circuit_voltage_v: dc.bus_v,
      fuel_remaining_j: Map.get(next_fuel_row, :remaining_fuel_j, 0.0),
      fuel_capacity_j: state.fuel_capacity_j,
      battery_remaining_j: dc.next_batt_j,
      battery_capacity_j: state.battery_capacity_j,
      wind_vec_mps: wind_vec,
      wind_gust_mps: wind_gust,
      burner_lit: Map.get(next_fuel_row, :burning, false),
      switch_closed: controls.port_switch_closed or controls.starboard_switch_closed,
      port_switch_closed: controls.port_switch_closed,
      starboard_switch_closed: controls.starboard_switch_closed,
      propeller_rpm: (dc.port_rpm + dc.starboard_rpm) * 0.5,
      port_rpm: dc.port_rpm,
      starboard_rpm: dc.starboard_rpm
    }

    next_state = %{
      state
      | tick: next_tick,
        envelope_temp_k: next_temp_k,
        fuel_row: next_fuel_row,
        battery_stored_j: dc.next_batt_j,
        ledger: next_ledger
    }

    {next_state, envelope}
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

  defp compute_dynamic_mass_and_com(%Spec{total_mass_kg: base_m, center_of_mass: {cx, cy, cz}}, passengers) do
    onboard = Enum.filter(passengers, fn %Passenger{mode: m} -> m != :free_world end)

    {pax_m, sx, sy, sz} =
      Enum.reduce(onboard, {0.0, 0.0, 0.0, 0.0}, fn %Passenger{mass_kg: m, local_pos: {px, py, pz}},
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

    raw_next_k = (c * temp_k + @tick_s * (p_in_w + cooling_g * ambient_k)) / (c + @tick_s * cooling_g)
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

  defp step_differential_dc_propulsion(battery_j, %Spec{} = spec, %ControlInput{} = controls) do
    n_batt = max(spec.battery_cell_count, 1)
    emf_total = if battery_j > 1.0, do: n_batt * @battery_emf_v, else: 0.0
    r_batt = n_batt * @battery_internal_r_ohm

    # 差动混控：右转 (yaw_input > 0) 增大左桨占空比、减小右桨占空比（悬停转向时甚至可单侧反推差动！）
    base_t = controls.throttle
    yaw_mix = controls.yaw_input * 0.65
    port_cmd = clamp(base_t + yaw_mix, -0.65, 1.0)
    stbd_cmd = clamp(base_t - yaw_mix, -0.65, 1.0)

    port_duty = if controls.port_switch_closed and emf_total > 0.0, do: abs(port_cmd), else: 0.0
    stbd_duty = if controls.starboard_switch_closed and emf_total > 0.0, do: abs(stbd_cmd), else: 0.0

    # 理论双侧满推力
    max_thrust_n =
      if (controls.port_switch_closed or controls.starboard_switch_closed) and emf_total > 0.0 do
        m = solve_dual_circuit(emf_total, r_batt, controls.port_switch_closed, 1.0, controls.starboard_switch_closed, 1.0)
        (m.p_port_w + m.p_stbd_w) * @propulsion_efficiency / 1000.0 * @thrust_n_per_kw
      else
        0.0
      end

    solved =
      solve_dual_circuit(
        emf_total,
        r_batt,
        controls.port_switch_closed,
        port_duty,
        controls.starboard_switch_closed,
        stbd_duty
      )

    want_j = solved.p_total_w * @tick_s
    used_j = min(want_j, max(battery_j, 0.0))
    scale = if want_j > 0.0, do: used_j / want_j, else: 0.0
    sqrt_scale = :math.sqrt(scale)

    i_port = solved.i_port * sqrt_scale
    i_stbd = solved.i_stbd * sqrt_scale
    p_port_w = solved.p_port_w * scale
    p_stbd_w = solved.p_stbd_w * scale

    port_sign = if port_cmd >= 0.0, do: 1.0, else: -1.0
    stbd_sign = if stbd_cmd >= 0.0, do: 1.0, else: -1.0

    port_thrust_n = if port_duty > 0.01, do: port_sign * (p_port_w * @propulsion_efficiency / 1000.0 * @thrust_n_per_kw), else: 0.0
    stbd_thrust_n = if stbd_duty > 0.01, do: stbd_sign * (p_stbd_w * @propulsion_efficiency / 1000.0 * @thrust_n_per_kw), else: 0.0

    # 真实力臂偏航力矩：τ_yaw = Σ(-r_z · F_x)（左舷 r_z < 0 向前推 → +Yaw 右转；右舷 r_z > 0 向前推 → -Yaw 左转）
    port_rz = thruster_lever_z(spec.thrusters, :port, -3.0)
    stbd_rz = thruster_lever_z(spec.thrusters, :starboard, 3.0)
    yaw_torque_nm = -port_rz * port_thrust_n - stbd_rz * stbd_thrust_n

    port_rpm = if i_port > 0.1, do: port_sign * min(1250.0, i_port * 8.5), else: 0.0
    stbd_rpm = if i_stbd > 0.1, do: stbd_sign * min(1250.0, i_stbd * 8.5), else: 0.0

    mech_power_w = (p_port_w + p_stbd_w) * @propulsion_efficiency
    batt_spent_mj = round(used_j * 1000.0)
    prop_work_mj = min(batt_spent_mj, round(mech_power_w * @tick_s * 1000.0))
    elec_loss_mj = batt_spent_mj - prop_work_mj

    %{
      next_batt_j: max(battery_j - used_j, 0.0),
      bus_v: solved.bus_v,
      port_current_a: i_port,
      starboard_current_a: i_stbd,
      electric_power_w: p_port_w + p_stbd_w,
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

  defp solve_dual_circuit(emf_total, r_batt, port_sw?, port_duty, stbd_sw?, stbd_duty) do
    # 主干电池与公共母线
    base_edges = [
      %{a: :neg, b: :batt_pos, r: r_batt, emf: -emf_total},
      %{a: :batt_pos, b: :bus_split, r: @copper_bus_r_ohm * 0.5, emf: 0.0}
    ]

    port_active? = port_sw? and port_duty > 0.01 and emf_total > 0.0
    stbd_active? = stbd_sw? and stbd_duty > 0.01 and emf_total > 0.0

    r_port = if port_active?, do: @motor_min_r_ohm / port_duty, else: nil
    r_stbd = if stbd_active?, do: @motor_min_r_ohm / stbd_duty, else: nil

    {edges, port_idx, stbd_idx} =
      {base_edges, nil, nil}
      |> then(fn {es, pi, si} ->
        if port_active? do
          idx = length(es) + 2
          new_es =
            es ++
              [
                %{a: :bus_split, b: :port_sw_out, r: @switch_closed_r_ohm, emf: 0.0},
                %{a: :port_sw_out, b: :port_motor_in, r: @copper_bus_r_ohm * 0.5, emf: 0.0},
                %{a: :port_motor_in, b: :neg, r: r_port, emf: 0.0}
              ]
          {new_es, idx, si}
        else
          {es, pi, si}
        end
      end)
      |> then(fn {es, pi, si} ->
        if stbd_active? do
          idx = length(es) + 2
          new_es =
            es ++
              [
                %{a: :bus_split, b: :stbd_sw_out, r: @switch_closed_r_ohm, emf: 0.0},
                %{a: :stbd_sw_out, b: :stbd_motor_in, r: @copper_bus_r_ohm * 0.5, emf: 0.0},
                %{a: :stbd_motor_in, b: :neg, r: r_stbd, emf: 0.0}
              ]
          {new_es, pi, idx}
        else
          {es, pi, si}
        end
      end)

    %{volts: volts, currents: currents} = DCNetwork.solve(edges)
    i_batt = abs(Enum.at(currents, 0, 0.0))
    bus_v = abs(Map.get(volts, :bus_split, Map.get(volts, :batt_pos, 0.0)) - Map.get(volts, :neg, 0.0))

    i_port = if port_idx, do: abs(Enum.at(currents, port_idx, 0.0)), else: 0.0
    i_stbd = if stbd_idx, do: abs(Enum.at(currents, stbd_idx, 0.0)), else: 0.0
    p_port = if port_active?, do: i_port * i_port * r_port, else: 0.0
    p_stbd = if stbd_active?, do: i_stbd * i_stbd * r_stbd, else: 0.0
    p_total = emf_total * i_batt

    %{bus_v: bus_v, i_port: i_port, i_stbd: i_stbd, p_port_w: p_port, p_stbd_w: p_stbd, p_total_w: p_total}
  end

  defp thruster_lever_z(thrusters, id, fallback) do
    case Enum.find(thrusters, &(&1.id == id)) do
      %Thruster{lever_arm: {_rx, _ry, rz}} -> rz
      nil -> fallback
    end
  end

  defp clamp(v, lo, hi), do: max(lo, min(hi, v))
end
