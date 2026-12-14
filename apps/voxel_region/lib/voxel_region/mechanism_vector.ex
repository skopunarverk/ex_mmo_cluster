defmodule VoxelRegion.MechanismVector do
  @moduledoc "机构受力、力矩与盒体投影共用的三维向量运算。"
  @doc "零向量。"
  def zero, do: {0.0, 0.0, 0.0}
  @doc "向量和。"
  def add({x, y, z}, {a, b, c}), do: {x + a, y + b, z + c}
  @doc "向量差。"
  def sub({x, y, z}, {a, b, c}), do: {x - a, y - b, z - c}
  @doc "数乘。"
  def scale({x, y, z}, k), do: {x * k, y * k, z * k}
  @doc "内积。"
  def dot({x, y, z}, {a, b, c}), do: x * a + y * b + z * c
  @doc "外积。"
  def cross({x, y, z}, {a, b, c}), do: {y * c - z * b, z * a - x * c, x * b - y * a}
  @doc "模长。"
  def norm(v), do: :math.sqrt(dot(v, v))
end
