defmodule VoxelRegion.Vehicle.Repulsor do
  @moduledoc """
  浮舟四角的质量耦合与独立阻尼。每拍先在原位结算调参，再按新位姿结算机械交换。
  储能余额包含各单元就地冻结的解除额度，不能用该额度支付维持费。
  """

  alias VoxelRegion.AnimaField
  alias VoxelRegion.Magic.Catalog

  @q_base 0.00517
  @damping 0.52
  @stone_mu 500.0

  defstruct [:params, :capacity_mj, :balance_mj, q: 0.0, potential_j: 0.0, reserves_mj: %{}]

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
  def engage(bank, ledger, corners, c, dt, max_density) do
    l = c.repulsor_radius_m

    requested =
      if c.burner_lit and not c.emergency_vent,
        do: @q_base * c.burner_open * c.repulsor_q_scale,
        else: 0.0

    damping = if c.repulsor_damping_on and not c.emergency_vent, do: @damping, else: 0.0
    recovered = recover(bank, dt)
    balance = bank.balance_mj + recovered
    old = round(bank.potential_j * 1000)

    # 运行与受载修复的演示标定。先扣维持预算，不可挪用上拍已冻结的储备。
    repair_w = if requested == 0.0, do: 0.0, else: 0.003 * abs(bank.potential_j)

    leak =
      round(
        dt * 1000 *
          (abs(requested / @q_base) * 2400 + 600 * damping / @damping +
             repair_w)
      )

    {q, b, paid} =
      if balance - reserve(bank) >= leak do
        {limit(requested, l, corners, max_density, balance - leak, old, bank.capacity_mj),
         damping, leak}
      else
        {0.0, 0.0, 0}
      end

    loads =
      Enum.reduce(
        corners,
        %{force: 0.0, pitch: 0.0, roll: 0.0, heat: 0.0, potential: 0.0},
        fn corner, sum ->
          {support, u} = half_space(corner.h, l, corner.rho, q)
          drag = b * corner.rho * max(1 - (corner.h / l) ** 2, 0.0) ** 2
          force = support - drag * corner.v

          %{
            force: sum.force + force,
            pitch: sum.pitch + force * corner.pitch_arm,
            roll: sum.roll + force * corner.roll_arm,
            heat: sum.heat + drag * corner.v * corner.v,
            potential: sum.potential + u
          }
        end
      )

    # 参数释放的能量从本地结构泄放，不用建场释放的负参数功给自己担保。
    work = round(loads.potential * 1000) - old
    loss = max(-work, 0)
    bank = %{bank | balance_mj: balance - paid - work - loss, q: q, potential_j: loads.potential}

    ledger = %{
      ledger
      | anima_recovered_mj: ledger.anima_recovered_mj + recovered,
        anima_maintenance_mj: ledger.anima_maintenance_mj + paid,
        repulsor_parameter_work_mj: ledger.repulsor_parameter_work_mj + work,
        repulsor_release_loss_mj: ledger.repulsor_release_loss_mj + loss,
        damping_heat_mj: ledger.damping_heat_mj + round(loads.heat * dt * 1000)
    }

    {bank, ledger, Map.put(loads, :maintenance_w, paid / 1000 / dt)}
  end

  # 在最密地层、零高度预核本拍可能达到的最大负势，防止先做功后补担保。
  # 若减弱吸引，需同时支付旧负势解除差额：B >= 峰值 + max(旧欠额 - 当前额度, 0)。
  defp limit(request, l, corners, rho_max, balance, old, capacity) do
    count = length(corners)
    peak = count * elem(half_space(0.0, l, rho_max, 1.0), 1) * 1000
    current = Enum.sum_by(corners, fn c -> elem(half_space(c.h, l, c.rho, 1.0), 1) * 1000 end)

    if request < 0.0 do
      # 每角向上取整至毫焦，另留合计舍入的一个毫焦。
      budget = max(balance - count - 1, 0)
      headroom = max(budget + min(old, 0), 0)
      release_limit = if peak > current, do: headroom / (peak - current), else: -request
      -min(-request, min(budget / peak, release_limit))
    else
      funded = if current > 0, do: max(balance + old, 0) / current, else: request
      min(request, min(capacity / peak, funded))
    end
  end

  defp recover(%{balance_mj: balance, capacity_mj: balance}, _dt), do: 0

  defp recover(bank, dt) do
    # 同参各格的闭式回补为线性，按平均格计算以保留单格吸附阈值。
    cell_mj = AnimaField.rest_j(bank.params, @stone_mu) * 1000
    count = bank.capacity_mj / cell_mj
    record = %{a_j: bank.balance_mj / (count * 1000), at_us: 0}
    after_j = AnimaField.value(record, bank.params, round(dt * 1.0e6), @stone_mu)
    round(after_j * count * 1000) - bank.balance_mj
  end

  defp reserve(bank), do: Enum.sum(Map.values(bank.reserves_mj))

  @doc "按积分后的同一组角点逐个锁定负势额度，位移功只计入机械交换。"
  def settle(bank, ledger, corners, l, env) do
    {potential, reserves} =
      Enum.reduce(corners, {0.0, %{}}, fn c, {total, locks} ->
        {_, u} = half_space(c.h, l, c.rho, bank.q)
        {total + u, Map.put(locks, c.id, ceil(max(-u, 0.0) * 1000))}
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
