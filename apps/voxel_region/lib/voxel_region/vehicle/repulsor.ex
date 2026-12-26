defmodule VoxelRegion.Vehicle.Repulsor do
  @moduledoc """
  浮舟四角的质量耦合与独立阻尼。每拍先在原位结算调参，再按新位姿结算机械交换。
  储能余额包含各单元就地冻结的解除额度，不能用该额度支付维持费。
  """

  alias VoxelRegion.AnimaField
  alias VoxelRegion.Magic.Catalog
  alias VoxelRegion.Vehicle.WorldBridge

  @q_base 0.00517
  @damping 0.52
  @stone_mu 500.0

  # 一米薄层标定，强度单位 J/kg，阻尼和整船平动衰减率上限单位均为每秒。
  @voxel_q 0.24
  @voxel_b 0.12
  @decay_per_s 6.0
  @zero_load %{
    x: 0.0,
    force: 0.0,
    z: 0.0,
    pitch: 0.0,
    roll: 0.0,
    yaw: 0.0,
    heat: 0.0,
    potential: 0.0
  }

  defstruct [
    :params,
    :capacity_mj,
    :balance_mj,
    recovery_fraction_mj: 0.0,
    q: 0.0,
    potential_j: 0.0,
    reserves_mj: %{}
  ]

  @doc "由聚灵石数量与已发布灵炁目录初始化满额阵列。"
  def new(count) do
    params = Catalog.load(Catalog.published_path()).anima
    capacity = round(1000 * count * AnimaField.rest_j(params, @stone_mu))
    %__MODULE__{params: params, capacity_mj: capacity, balance_mj: capacity}
  end

  @doc "平厚半空间的竖直力（牛）与相互作用势能（焦）。"
  def half_space(h, l, _rho, _q) when h >= l, do: {0.0, 0.0}

  def half_space(h, l, rho, q) do
    u = max(h, 0.0) / l
    k = :math.pi() * rho * q * l * l / 3
    # 原函数 16/35 - u + u³ - 3u⁵/5 + u⁷/7 在边界附近用因式分解避免相消。
    potential = k * l * (1 - u) ** 4 * (16 + 29 * u + 20 * u * u + 5 * u ** 3) / 35
    {k * (1 - u * u) ** 3, potential}
  end

  @doc "在旧位姿结算本拍调参和维持费，返回可施加的合力与广义力矩。"
  def engage(bank, ledger, corners, c, dt, source) do
    l = c.repulsor_radius_m

    {q_base, b_base} =
      if is_map(source),
        do: {@voxel_q, @voxel_b},
        else: {@q_base, @damping}

    requested =
      if c.burner_lit and not c.emergency_vent,
        do: q_base * c.burner_open * c.repulsor_q_scale,
        else: 0.0

    damping = if c.repulsor_damping_on and not c.emergency_vent, do: b_base, else: 0.0
    balance = bank.balance_mj
    old = round(bank.potential_j * 1000)

    # 运行与受载修复的演示标定。先扣维持预算，不可挪用上拍已冻结的储备。
    repair_w = if requested == 0.0, do: 0.0, else: 0.003 * abs(bank.potential_j)

    leak =
      round(
        dt * 1000 *
          (abs(requested / q_base) * 2400 + 600 * damping / b_base +
             repair_w)
      )

    {q, loads, paid} =
      if balance - reserve(bank) >= leak do
        current = coupled_mass(source, corners, l, bank)
        count = length(corners)
        peak = count * peak_mass(source, l)

        q =
          limit(
            requested,
            count,
            peak * 1000,
            current * 1000,
            balance - leak,
            old,
            bank.capacity_mj
          )

        b = damping_rate(source, damping, current)
        {q, loads(corners, l, q, b), leak}
      else
        {0.0, @zero_load, 0}
      end

    # 参数释放的能量从本地结构泄放，不用建场释放的负参数功给自己担保。
    work = round(loads.potential * 1000) - old
    loss = max(-work, 0)
    bank = %{bank | balance_mj: balance - paid - work - loss, q: q, potential_j: loads.potential}

    ledger = %{
      ledger
      | anima_maintenance_mj: ledger.anima_maintenance_mj + paid,
        repulsor_parameter_work_mj: ledger.repulsor_parameter_work_mj + work,
        repulsor_release_loss_mj: ledger.repulsor_release_loss_mj + loss,
        damping_heat_mj: ledger.damping_heat_mj + round(loads.heat * dt * 1000)
    }

    {bank, ledger, Map.put(loads, :maintenance_w, paid / 1000 / dt)}
  end

  # 势对强度线性，单位强度的势数值就是参与径向阻尼的加权质量。
  # 同一静态快照、同一半径下，步首与上拍结算位姿相同，可直接使用已结算的势。
  defp coupled_mass(%{previous_radius_m: l}, _, l, %{q: q, potential_j: u}) when q != 0, do: u / q

  defp coupled_mass(_, corners, l, _) do
    Enum.sum_by(corners, fn c -> elem(sample(c, l, 1.0, 0.0), 2) end)
  end

  defp loads(corners, l, q, b) do
    Enum.reduce(corners, @zero_load, fn c, sum ->
      {{fx, fy, fz}, {pitch, roll, yaw}, u, heat, _} = sample(c, l, q, b)

      %{
        x: sum.x + fx,
        force: sum.force + fy,
        z: sum.z + fz,
        pitch: sum.pitch + pitch,
        roll: sum.roll + roll,
        yaw: sum.yaw + yaw,
        heat: sum.heat + heat,
        potential: sum.potential + u
      }
    end)
  end

  defp sample(%{bridge: bridge} = c, l, q, b) do
    unit = Map.merge(c.point, %{radius_m: l, q_j_kg: q, b_per_s: b})

    {force, {_, ty, _} = torque, u, heat, release} =
      WorldBridge.sample_repulsor_corner(bridge, unit, c.com)

    {force, {dot(torque, c.pitch_axis), dot(torque, c.roll_axis), -ty}, u, heat, release}
  end

  defp sample(c, l, q, b) do
    {support, u} = half_space(c.h, l, c.rho, q)
    drag = b * c.rho * max(1 - (c.h / l) ** 2, 0.0) ** 2
    force = support - drag * c.v

    {{0.0, force, 0.0}, {force * c.pitch_arm, force * c.roll_arm, 0.0}, u, drag * c.v * c.v,
     max(-u, 0.0)}
  end

  defp dot({x, y, z}, {a, b, c}), do: x * a + y * b + z * c

  # 与主线 FieldEnergy 一致，每个微元的势权重至多为一，任意位置的球内质量
  # 同时受快照总质量和包围盒内最多格数限制。演示半空间仍用最密地层的零高度峰值。
  defp peak_mass(%{world: b}, l), do: min(b.mass_kg, ceil(2 * l) ** 3 * b.max_density)
  defp peak_mass(rho, l), do: elem(half_space(0.0, l, rho, 1.0), 1)

  # 厚地层的径向阻尼随质量累加。按整船质量限制总阻尼系数，避免单拍反向加速。
  defp damping_rate(%{mass_kg: mass}, b, current) when current > 0,
    do: min(b, @decay_per_s * mass / current)

  defp damping_rate(_, b, _), do: b

  # 若减弱吸引，需同时支付旧负势解除差额。
  defp limit(request, count, peak, current, balance, old, capacity) do
    cond do
      peak == 0 ->
        request

      request < 0.0 ->
        # 每角向上取整至毫焦，另留合计舍入的一个毫焦。
        budget = max(balance - count - 1, 0)
        headroom = max(budget + min(old, 0), 0)
        release_limit = if peak > current, do: headroom / (peak - current), else: -request
        -min(-request, min(budget / peak, release_limit))

      true ->
        funded = if current > 0, do: max(balance + old, 0) / current, else: request
        min(request, min(capacity / peak, funded))
    end
  end

  @doc "全船每拍仅回补一次，按未冻结的余额支付涵道和左右矢量推进。"
  def propel(bank, dt, demand_mj) do
    locked = reserve(bank)
    if bank.balance_mj < locked, do: raise(ArgumentError, "灵炁余额不足以覆盖解除储备")

    {recovered, fraction} = recover(bank, dt)
    balance = bank.balance_mj + recovered
    paid = min(demand_mj, balance - locked)
    {%{bank | balance_mj: balance - paid, recovery_fraction_mj: fraction}, recovered, paid}
  end

  defp recover(%{balance_mj: balance, capacity_mj: balance}, _dt), do: {0, 0.0}

  defp recover(bank, dt) do
    # 同参各格的闭式回补为线性，按平均格计算以保留单格吸附阈值。
    cell_mj = AnimaField.rest_j(bank.params, @stone_mu) * 1000
    count = bank.capacity_mj / cell_mj

    # 未满一毫焦的回补只参与下一拍演化，不能提前支付。吸附时一次兑现全部缺额。
    record = %{a_j: (bank.balance_mj + bank.recovery_fraction_mj) / (count * 1000), at_us: 0}
    after_j = AnimaField.value(record, bank.params, round(dt * 1.0e6), @stone_mu)
    delta = after_j * count * 1000 - bank.balance_mj
    whole = floor(delta)
    {whole, delta - whole}
  end

  defp reserve(bank), do: Enum.sum(Map.values(bank.reserves_mj))

  @doc "按积分后的同一组角点逐个锁定负势额度，位移功只计入机械交换。"
  def settle(bank, ledger, corners, l, env) do
    {potential, reserves} =
      Enum.reduce(corners, {0.0, %{}}, fn c, {total, locks} ->
        {_, _, u, _, release} = sample(c, l, bank.q, 0.0)
        {total + u, Map.put(locks, c.id, ceil(release * 1000))}
      end)

    motion = round(bank.potential_j * 1000) - round(potential * 1000)
    bank = %{bank | potential_j: potential, reserves_mj: reserves}
    ledger = %{ledger | repulsor_motion_work_mj: ledger.repulsor_motion_work_mj + motion}

    env = %{
      env
      | repulsor_q: bank.q,
        repulsor_potential_j: potential,
        attraction_reserve_j: reserve(bank) / 1000,
        anima_remaining_j: bank.balance_mj / 1000,
        anima_capacity_j: bank.capacity_mj / 1000
    }

    {bank, ledger, env}
  end
end
