defmodule VoxelRegion.Magic.FieldEnergy do
  @moduledoc """
  质量耦合试验共用的建场和供能计算。每个单元独占一个已建立的驱动，储能与收支由
  `Structure` 维护。本模块无状态，调用方负责运动、外部能量移交和终止结算。
  """

  alias VoxelRegion.Magic.{Catalog, Structure}

  @doc """
  预付单元建场功。强度恒定，质量总和包含载体自身及本次试验中可能进入作用区的全部微元，
  每个微元只计一次。初始有符号势由 `MassCoupling.sample/3` 给出。

  权重在 0 到 1 之间，故可达势差上界为 |q|·Σm，按驱动额定容量校验。吸引场留存这份上界，
  以抵消解除时的负势。初始净额向上取整为毫焦，尾差随场保留。运行中外场能量等于当前势、
  解除留存与尾差之和，终止时按此净额一次结清。
  """
  @spec start(Structure.t(), Catalog.t(), number(), number(), number()) ::
          {:ok,
           %{
             drive: Structure.t(),
             ledger: map(),
             reserve_j: number(),
             rounding_j: number(),
             field_j: number()
           }}
          | {:error, :insufficient_energy | :throughput | :field_capacity}
  def start(
        %Structure{status: :running} = drive,
        %Catalog{} = catalog,
        q_j_kg,
        total_coupled_mass_kg,
        initial_potential_j
      )
      when is_number(q_j_kg) and is_number(total_coupled_mass_kg) and total_coupled_mass_kg >= 0 and
             is_number(initial_potential_j) do
    with {:ok, reserve_j} <-
           reserve(q_j_kg, total_coupled_mass_kg, initial_potential_j, drive.e_cap_mj) do
      prepay(drive, catalog, reserve_j, initial_potential_j + reserve_j)
    end
  end

  # 在守卫中比较峰值，乘积溢出也会走容量拒绝分支。通过后才把净额换成毫焦。
  defp reserve(q, mass, potential, cap_mj) when abs(q * mass) * 1000 <= cap_mj do
    limit = q * mass

    if potential >= min(0, limit) and potential <= max(0, limit),
      do: {:ok, max(0.0, -limit)},
      else: {:error, :field_capacity}
  end

  defp reserve(_, _, _, _), do: {:error, :field_capacity}

  defp prepay(drive, catalog, reserve_j, required_j) do
    charge_mj = ceil(required_j * 1000)

    cond do
      charge_mj > drive.e_op_mj - drive.e_min_mj ->
        {:error, :insufficient_energy}

      charge_mj > drive.phi_cap_w * Structure.tick_ms() ->
        {:error, :throughput}

      true ->
        {next, out} = Structure.apply_mech_work(drive, charge_mj, catalog)
        paid_j = out.ledger.out.structure_mech_work_mj / 1000

        {:ok,
         %{
           drive: next,
           ledger: out.ledger,
           reserve_j: reserve_j,
           rounding_j: paid_j - required_j,
           field_j: paid_j
         }}
    end
  end

  @doc """
  静态试验环境内推进一个运转拍，沿用结构的热容输入，净换热为零，无邻居、接触与外来干预。
  供能源仅移交本拍接纳的毫焦数，即 `ledger.in.feed_mj - ledger.out.feed_rejected_mj`。
  """
  @spec step(Structure.t(), Catalog.t(), non_neg_integer(), number()) ::
          {Structure.t(), Structure.outputs()}
  def step(drive, catalog, feed_w, temperature_k) do
    unless is_integer(feed_w) and feed_w >= 0, do: raise(ArgumentError, "推送功率必须为非负整数")

    inputs = %{
      net_heat_j: 0.0,
      feed_w: feed_w,
      temperature_k: temperature_k,
      cell_heat_capacity_j_per_k: 1200.0,
      embedded: false,
      neighbors: [],
      fields: [],
      release_doses: [],
      contact: false
    }

    Structure.step(drive, inputs, drive.last_tick + 1, catalog)
  end
end
