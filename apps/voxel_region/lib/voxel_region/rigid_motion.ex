defmodule VoxelRegion.RigidMotion do
  @moduledoc """
  单个自由刚体的质心运动，使用 SI 单位和 Y 向上的右手系。
  单位四元数 {w,x,y,z} 从本体系转到世界系，速度与角速度均在世界系。
  本体惯量关于质心，按行给出完整的对称正定矩阵。

  单步内质量分布不变，外部合力和关于质心的合力矩在世界系固定。
  无外矩时，体轴角动量用隐式中点法积分，姿态用配对的 Cayley 变换重建，
  在求解和舍入误差内保持转动动能和关于质心的世界角动量。姿态是二阶近似。
  载荷重采样、碰撞和约束由调用方处理，快速转动时需相应缩短步长。
  """

  @zero {0.0, 0.0, 0.0}
  defstruct position_m: @zero,
            velocity_m_s: @zero,
            rotation: {1.0, 0.0, 0.0, 0.0},
            omega_rad_s: @zero

  @type vec3 :: {number(), number(), number()}
  @type t :: %__MODULE__{
          position_m: vec3(),
          velocity_m_s: vec3(),
          rotation: {number(), number(), number(), number()},
          omega_rad_s: vec3()
        }
  @type props :: %{mass_kg: number(), inertia_kg_m2: {vec3(), vec3(), vec3()}}
  @type load :: %{force_n: vec3(), torque_nm: vec3()}

  defguardp vec(v)
            when is_tuple(v) and tuple_size(v) == 3 and is_number(elem(v, 0)) and
                   is_number(elem(v, 1)) and is_number(elem(v, 2))

  @doc "把相对于质心的本地偏移转到世界系，返回该点的位置与包含转动贡献的速度。"
  @spec point(t(), vec3()) :: %{position_m: vec3(), velocity_m_s: vec3()}
  def point(s, offset_m) when vec(offset_m) do
    arm = rotate(orientation!(s), offset_m)

    %{
      position_m: add(s.position_m, arm),
      velocity_m_s: add(s.velocity_m_s, cross(s.omega_rad_s, arm))
    }
  end

  def point(_, _), do: raise(ArgumentError, "本地偏移必须是三维数值向量")

  @doc "将世界点反变换为相对质心的本地坐标。"
  def local_point(s, point), do: rotate(conjugate(orientation!(s)), sub(point,s.position_m))

  @doc "按已含重力的世界系载荷推进 dt_s。中点迭代未收敛时抛出 ArithmeticError。"
  @spec step(t(), props(), load(), number()) :: t()
  def step(s, props, %{force_n: force, torque_nm: torque}, dt_s)
      when vec(force) and vec(torque) and is_number(dt_s) and dt_s > 0 do
    q = orientation!(s)
    {mass, inertia, factors} = properties!(props)
    dv = scale(force, dt_s / mass)
    v_mid = add(s.velocity_m_s, scale(dv, 0.5))

    # 两个半步角冲量在世界系相同，分别按步首和步末姿态转入本体系。
    half = 0.5 * dt_s
    kick = scale(torque, half)
    initial = mul(inertia, rotate(conjugate(q), s.omega_rad_s))
    p = add(initial, rotate(conjugate(q), kick))
    {mid, omega_mid} = midpoint(p, p, factors, half, 32)
    q1 = cayley(q, scale(omega_mid, half))
    final = add(sub(scale(mid, 2), p), rotate(conjugate(q1), kick))

    %__MODULE__{
      position_m: add(s.position_m, scale(v_mid, dt_s)),
      velocity_m_s: add(s.velocity_m_s, dv),
      rotation: q1,
      omega_rad_s: rotate(q1, solve(factors, final))
    }
  end

  def step(_, _, _, _), do: raise(ArgumentError, "需要三维合力、力矩和正的时间步长")

  @doc "求质心平动与绕质心转动的动能之和，单位为焦耳。"
  @spec energy_j(t(), props()) :: float()
  def energy_j(s, props) do
    omega = rotate(conjugate(orientation!(s)), s.omega_rad_s)
    {mass, inertia, _} = properties!(props)
    0.5 * (mass * dot(s.velocity_m_s, s.velocity_m_s) + dot(omega, mul(inertia, omega)))
  end

  @doc "绕质心的世界系角动量，供接触与冲量结算使用。"
  def angular_momentum(s, props) do
    q = orientation!(s)
    rotate(q, mul(props.inertia_kg_m2, rotate(conjugate(q), s.omega_rad_s)))
  end

  defp orientation!(%__MODULE__{rotation: {w, x, y, z} = q} = s)
       when vec(s.position_m) and vec(s.velocity_m_s) and vec(s.omega_rad_s) and
              is_number(w) and is_number(x) and is_number(y) and is_number(z) and
              abs(w * w + x * x + y * y + z * z - 1) < 1.0e-10,
       do: q

  defp orientation!(_), do: raise(ArgumentError, "刚体状态需要三维数值向量和单位四元数")

  # 对称惯量只分解一次。LDLᵀ 的三个正主元同时给出正定判据。
  defp properties!(%{mass_kg: mass, inertia_kg_m2: {r1, r2, r3} = inertia})
       when is_number(mass) and mass > 0 and vec(r1) and vec(r2) and vec(r3) do
    {a, b, c} = r1
    {d, e, f} = r2
    {g, h, i} = r3

    unless b == d and c == g and f == h, do: raise(ArgumentError, "惯量张量必须对称")

    d1 = positive!(a)
    l21 = b / d1
    l31 = c / d1
    d2 = positive!(e - l21 * b)
    l32 = (f - l21 * c) / d2
    d3 = positive!(i - l31 * c - l32 * l32 * d2)
    {mass, inertia, {d1, d2, d3, l21, l31, l32}}
  end

  defp properties!(_), do: raise(ArgumentError, "需要正质量和三行三列的惯量张量")

  defp positive!(d) when d > 0, do: d
  defp positive!(_), do: raise(ArgumentError, "惯量张量必须正定")

  defp solve({d1, d2, d3, l21, l31, l32}, {a, b, c}) do
    y = b - l21 * a
    wz = (c - l31 * a - l32 * y) / d3
    wy = y / d2 - l32 * wz
    {a / d1 - l21 * wy - l31 * wz, wy, wz}
  end

  # 欧拉方程 dp/dt = p × ω。中点是首末角动量的均值，二者模长相同。
  # 因而中点的最大分量至多为初值最大分量的 √3 倍，越出该界时提前拒绝大步。
  defp midpoint(p, mid, factors, half, left) do
    omega = solve(factors, mid)
    next = add(p, scale(cross(mid, omega), half))
    magnitude = max_abs(p)

    cond do
      max_abs(sub(next, mid)) <= 1.0e-13 * magnitude ->
        {next, solve(factors, next)}

      left == 1 or max_abs(next) > :math.sqrt(3) * magnitude ->
        raise ArithmeticError, "刚体中点迭代未收敛，请缩短时间步长"

      true ->
        midpoint(p, next, factors, half, left - 1)
    end
  end

  # 本体系相对旋转对应归一化 (1, dt·ω/2)，右乘后与原姿态一起归一化。
  defp cayley({w, x, y, z}, u) do
    v = {x, y, z}
    a = w - dot(v, u)
    b = add(v, add(scale(u, w), cross(v, u)))
    n = :math.sqrt(a * a + dot(b, b))
    {i, j, k} = scale(b, 1 / n)
    {a / n, i, j, k}
  end

  defp conjugate({w, x, y, z}), do: {w, -x, -y, -z}

  defp rotate({w, x, y, z}, v) do
    u = {x, y, z}
    add(v, scale(cross(u, add(cross(u, v), scale(v, w))), 2))
  end

  defp mul({a, b, c}, v), do: {dot(a, v), dot(b, v), dot(c, v)}
  defp max_abs({x, y, z}), do: max(abs(x), max(abs(y), abs(z)))
  defp add({x, y, z}, {a, b, c}), do: {x + a, y + b, z + c}
  defp sub({x, y, z}, {a, b, c}), do: {x - a, y - b, z - c}
  defp scale({x, y, z}, k), do: {x * k, y * k, z * k}
  defp dot({x, y, z}, {a, b, c}), do: x * a + y * b + z * c
  defp cross({x, y, z}, {a, b, c}), do: {y * c - z * b, z * a - x * c, x * b - y * a}
end
