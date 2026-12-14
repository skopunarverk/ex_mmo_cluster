defmodule VoxelRegion.World.PassageGeometry do
  @moduledoc """
  全局系统功能：读取同一热步内的体素通路。每次只读一点，调用方沿途传递返回的解码缓存。
  采样包含起点与终点。宏格尺度只认整格空位与完整的未细分端点，微格尺度按实际占用判定。
  线面附件独立于体素占用，不提供密封面。
  """

  alias VoxelRegion.{Damage, Prefab}
  alias VoxelRegion.World.{Canonical, Pages, Thermal}

  @type point :: {integer(), integer(), integer()}
  @type sample :: :open | :wall | :unknown | {:solid, map()}

  @doc "按起点的格距返回通路坐标，宏格和微格均用完整 XYZ。"
  @spec origin(map()) :: point()
  def origin(%{granularity: 0} = row), do: Damage.macro(row)
  def origin(%{granularity: 1, micro: point}), do: point

  @doc """
  在起点所在热分区按格距采样。实端返回精确热节点身份，墙只封路。
  越界、冷页或基底读取失败均为未知，不能通行或计入围挡。
  """
  @spec sample(point(), map(), map()) :: {sample(), map()}
  def sample(point, row, state) do
    cell = if row.granularity == 0, do: point, else: Damage.macro(%{micro: point})

    cond do
      not Pages.resident?(state, {0, Canonical.region_of(cell)}) ->
        {:unknown, state}

      Thermal.thermal_holder(state, cell) != Thermal.thermal_holder(state, Damage.macro(row)) ->
        {:unknown, state}

      row.granularity == 0 and Map.has_key?(state.refined, cell) ->
        {:wall, state}

      true ->
        micro = if row.granularity == 0, do: Prefab.micro_coord(cell, 0), else: point
        occupancy(micro, row.granularity, state)
    end
  end

  defp occupancy(micro, granularity, state) do
    case Canonical.fetch_target_at(micro, state) do
      {:error, _reason, state} ->
        {:unknown, state}

      {:ok, nil, state} ->
        {:open, state}

      {:ok, %{granularity: 2} = target, state} ->
        {{:solid, %{target | granularity: 1}}, state}

      {:ok, target, state} ->
        if granularity == 0 and Canonical.finite_volume(state, target) < 1.0,
          do: {:wall, state},
          else: {{:solid, target}, state}
    end
  end
end
