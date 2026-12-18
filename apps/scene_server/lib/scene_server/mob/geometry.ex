defmodule SceneServer.Mob.Geometry do
  @moduledoc "XYZ 距离与单步位移。只有朝向与地面逃跑方向投影到水平面。"
  @doc "两点间距离，单位米。"
  def distance(a, b) do
    v = diff(a, b)
    :math.sqrt(dot(v, v))
  end

  @doc "两点间水平距离（忽略 Y），单位米。"
  def planar_distance({x, _, z}, {a, _, c}) do
    dx = x - a
    dz = z - c
    :math.sqrt(dx * dx + dz * dz)
  end

  @doc "线段与危险球内部是否相交，包含跨越整个火堆的长步。"
  def crosses?(from, to, center, radius) do
    v = diff(to, from)
    square = dot(v, v)
    t = if square == 0, do: 0.0, else: max(0.0, min(1.0, dot(diff(center, from), v) / square))
    distance(add(from, v, t), center) < radius
  end

  @doc "从场内位置向外取水平逃离点。重合时沿正 X 离开。"
  def away({x, y, z} = pos, source) do
    {dx, _, dz} = diff(pos, source)
    if dx == 0 and dz == 0, do: {x + 1, y, z}, else: {x + dx, y, z + dz}
  end

  @doc "沿已知的目标连线取近战范围边界，不越过目标。"
  def approach(pos, target, reach) do
    add(pos, diff(target.pos, pos), 1 - reach / target.distance_m)
  end

  @doc "水平观察目标，不改变位置。"
  def facing(pos, goal, yaw) do
    {dx, _, dz} = diff(goal, pos)
    if dx == 0 and dz == 0, do: yaw, else: :math.atan2(dz, dx)
  end

  @doc "朝向目标，位移不超过预算。"
  def advance(pos, goal, yaw, limit, d) do
    next = if d <= limit, do: goal, else: add(pos, diff(goal, pos), limit / d)
    {next, facing(pos, goal, yaw)}
  end

  defp diff({x, y, z}, {a, b, c}), do: {x - a, y - b, z - c}
  defp dot({x, y, z}, {a, b, c}), do: x * a + y * b + z * c
  defp add({x, y, z}, {a, b, c}, t), do: {x + a * t, y + b * t, z + c * t}
end
