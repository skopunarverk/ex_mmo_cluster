defmodule VoxelRegion.Magic.MassCoupling do
  @moduledoc """
  单个拟态单元与普通质量微元之间的缓变响应（WB-PROP-antigravity-v3）。

  坐标采用世界 Y 向上，所有位置、速度及力矩参考点使用同一惯性系。调用方
  提供各采样点的实际速度（含刚体转动）和不重复的质量采样。此模块只读快照，
  不推进时钟、不扣除运行时的整数毫焦余额，也不提供任何坐标锚点支撑。
  """

  @type vec3 :: {number(), number(), number()}
  @type unit :: %{
          body: term(),
          position_m: vec3(),
          velocity_m_s: vec3(),
          radius_m: number(),
          q_j_kg: number(),
          b_per_s: number()
        }
  @type element :: %{
          body: term(),
          position_m: vec3(),
          velocity_m_s: vec3(),
          mass_kg: number()
        }
  @type load :: %{force_n: vec3(), torque_nm: vec3()}
  @type result :: %{
          unit_force_n: vec3(),
          loads: %{term() => load()},
          potential_j: float(),
          heat_w: float(),
          release_reserve_j: float()
        }

  @zero {0.0, 0.0, 0.0}
  @no_load %{force_n: @zero, torque_nm: @zero}

  @doc """
  计算单元受力、按刚体标识合并的外力和关于 `origin_m` 的力矩。

  `unit_force_n` 包含载体自身物质对单元的力，`loads` 已抵消同体内力。
  `q_j_kg` 正斥负吸，`b_per_s` 非负。两者可分别设为零。`heat_w` 是阻尼
  产生的瞬时热功率。半径非正、质量或阻尼为负，或位置重合而阻尼方向
  未定义时抛出 `ArgumentError`。

  每个单元的势能只计一次，解除吸引所需最低留存
  `release_reserve_j` 先按单元求出，再跨单元累加。
  """
  @spec sample(unit(), [element()], vec3()) :: result()
  def sample(unit, elements, origin_m) do
    unless is_number(unit.radius_m) and unit.radius_m > 0 and is_number(unit.q_j_kg) and
             is_number(unit.b_per_s) and unit.b_per_s >= 0 do
      raise ArgumentError, "需要正的作用半径、数值吸斥强度和非负阻尼系数"
    end

    initial = %{
      unit_force_n: @zero,
      loads: %{unit.body => @no_load},
      potential_j: 0.0,
      heat_w: 0.0,
      release_reserve_j: 0.0
    }

    radius2 = unit.radius_m * unit.radius_m

    result =
      Enum.reduce(elements, initial, fn mass, acc ->
        unless is_number(mass.mass_kg) and mass.mass_kg >= 0 do
          raise ArgumentError, "质量微元的质量必须为非负数"
        end

        d = sub(unit.position_m, mass.position_m)
        r2 = dot(d, d)

        if r2 >= radius2 or mass.mass_kg == 0 do
          acc
        else
          t = 1.0 - r2 / radius2
          strength = unit.q_j_kg * mass.mass_kg
          # 势能为 strength * t²，直接求负梯度，无需把位移归一化。
          {drag, heat} = damping(d, r2, unit, mass, t * t)
          force = scale(d, 4.0 * strength * t / radius2 - drag)

          %{
            acc
            | unit_force_n: add(acc.unit_force_n, force),
              loads: accumulate(acc.loads, unit, mass, origin_m, force),
              potential_j: acc.potential_j + strength * t * t,
              heat_w: acc.heat_w + heat
          }
        end
      end)

    %{result | release_reserve_j: max(0.0, -result.potential_j)}
  end

  # 把阻尼力写成 −drag × d。投影只取沿连线的相对速度，热功率等于
  # 这对阻尼力所做总功率的相反数。
  defp damping(_d, _r2, %{b_per_s: b}, _mass, _weight) when b == 0, do: {0.0, 0.0}

  defp damping(_d, r2, unit, mass, _weight) when r2 == 0 do
    if unit.velocity_m_s != mass.velocity_m_s do
      raise ArgumentError, "重合点有相对运动，径向阻尼方向未定义"
    end

    {0.0, 0.0}
  end

  defp damping(d, r2, unit, mass, weight) do
    projection = dot(d, sub(unit.velocity_m_s, mass.velocity_m_s))
    drag = unit.b_per_s * mass.mass_kg * weight * projection / r2
    {drag, drag * projection}
  end

  # 内力共线且相反，在同一刚体上对任意参考点的合力、合力矩都为零。
  defp accumulate(loads, %{body: id}, %{body: id}, _origin, _force), do: loads

  defp accumulate(loads, unit, mass, origin, force) do
    loads
    |> apply_force(unit, origin, force)
    |> apply_force(mass, origin, scale(force, -1.0))
  end

  defp apply_force(loads, point, origin, force) do
    prev = Map.get(loads, point.body, @no_load)
    moment = cross(sub(point.position_m, origin), force)

    Map.put(loads, point.body, %{
      force_n: add(prev.force_n, force),
      torque_nm: add(prev.torque_nm, moment)
    })
  end

  defp add({x, y, z}, {a, b, c}), do: {x + a, y + b, z + c}
  defp sub({x, y, z}, {a, b, c}), do: {x - a, y - b, z - c}
  defp scale({x, y, z}, k), do: {x * k, y * k, z * k}
  defp dot({x, y, z}, {a, b, c}), do: x * a + y * b + z * c
  defp cross({x, y, z}, {a, b, c}), do: {y * c - z * b, z * a - x * c, x * b - y * a}
end
