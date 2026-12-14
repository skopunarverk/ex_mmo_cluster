defmodule VoxelRegion.Transfer do
  @moduledoc """
  全局系统功能：为单次需求从有限来源拟定扣量。供给与需求使用调用方约定的同一单位。
  与地形、具体材料和触发条件无关，返回完整扣量清单后才允许调用方提交。
  """

  @doc """
  按优先顺序逐个取用唯一来源。每项给出来源键、可扣余额与每交付一单位的成本。
  同一来源的多条路线只取第一条。余额合计不足时放弃整笔计划。
  """
  @spec plan([{term(), number(), number()}], number()) ::
          {:ok, [{term(), number()}]} | :insufficient
  def plan(offers, need) when is_number(need) and need >= 0 do
    allocate(Enum.uniq_by(offers, &elem(&1, 0)), need, [])
  end

  defp allocate(_, need, taken) when need == 0, do: {:ok, Enum.reverse(taken)}
  defp allocate([], _, _), do: :insufficient

  defp allocate([{key, available, rate} | rest], need, taken)
       when is_number(available) and available >= 0 and is_number(rate) and rate >= 1 do
    debit = need * rate

    cond do
      available >= debit -> {:ok, Enum.reverse([{key, debit} | taken])}
      available == 0 -> allocate(rest, need, taken)
      true -> allocate(rest, need - available / rate, [{key, available} | taken])
    end
  end
end
