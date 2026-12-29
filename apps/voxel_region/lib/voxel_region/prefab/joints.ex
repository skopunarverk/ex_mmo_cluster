defmodule VoxelRegion.Prefab.Joints do
  @moduledoc "关节作用于顶点；单位格的负轴角点修正统一留给 Refined.footprint。"
  alias VoxelRegion.Prefab
  @zero {0, 0, 0}
  @doc "关节局部有向单位轴。"
  def axis(step), do: put_elem(@zero, div(step, 2), if(rem(step, 2) == 0, do: 1, else: -1))
  @doc "求父局部系内的离散定态。"
  def pose(ref, _, :closed), do: ref

  def pose(ref, %{kind: :linear, delta_micro: delta}, :open),
    do: %{ref | anchor: Prefab.point(delta, ref.anchor, 0)}

  def pose(ref, %{kind: :revolute, pivot_micro: p, axis_step: step}, :open) do
    {a, b, c} = axis(step)

    rot =
      Enum.find(
        0..23,
        &(MmoContracts.Voxel.Refined.rotation(&1) == [
            {a * a, -c, b},
            {c, b * b, -a},
            {-b, a, c * c}
          ])
      )

    %{
      ref
      | anchor: Prefab.point(sub(ref.anchor, p), p, rot),
        orientation: Prefab.compose(rot, ref.orientation)
    }
  end

  @doc "坐标差。"
  def sub({a, b, c}, {x, y, z}), do: {a - x, b - y, c - z}
end
