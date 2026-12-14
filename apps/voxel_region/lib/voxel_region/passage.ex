defmodule VoxelRegion.Passage do
  @moduledoc """
  在六面相邻的三维格中查询短通路。调用方提供一次查询期间稳定的格分类。
  """

  @type point :: {integer(), integer(), integer()}
  @type cell :: :open | :wall | :unknown | {:port, term()}
  @type route :: %{key: term(), cost: pos_integer(), path: [point()]}

  @doc """
  返回预算内每个端口键的最小代价路径，依次按代价、路径坐标和键升序排列。

  路径从起点向端口延伸，只记录经过的空格，至少一格。起点视为墙。
  每格代价为 1，开放邻格超过两个时，每多一个加 1。含未知邻格的空格禁止通行。
  每个坐标最多查询一次，返回最后一次查询更新的上下文。
  """
  @spec routes(point(), pos_integer(), ctx, (point(), ctx -> {cell(), ctx})) ::
          {[route()], ctx}
        when ctx: term()
  def routes(origin, budget, context, lookup) when is_integer(budget) and budget > 0 do
    {sides, reads} = neighbors(origin, {%{origin => :wall}, context, lookup})
    first = for {point, :open} <- sides, do: {0, [], point}
    {found, context} = visit(Enum.sort(first), budget, MapSet.new(), reads, [])

    ordered =
      found
      |> Enum.sort_by(&{&1.cost, &1.path, &1.key})
      |> Enum.uniq_by(& &1.key)

    {ordered, context}
  end

  defp visit([], _budget, _seen, {_cache, context, _lookup}, found), do: {found, context}

  # 同一格从各方向进入的代价相同，按前驱累计代价取出时，首次到达即最优。
  defp visit([{spent, path, point} | rest], budget, seen, reads, found) do
    if MapSet.member?(seen, point) do
      visit(rest, budget, seen, reads, found)
    else
      seen = MapSet.put(seen, point)
      {sides, reads} = neighbors(point, reads)
      open = for {neighbor, :open} <- sides, do: neighbor
      cost = spent + 1 + max(0, length(open) - 2)

      if cost > budget or Enum.any?(sides, fn {_, kind} -> kind == :unknown end) do
        visit(rest, budget, seen, reads, found)
      else
        path = path ++ [point]
        ports = for {_, {:port, key}} <- sides, do: %{key: key, cost: cost, path: path}

        next =
          for neighbor <- open,
              cost < budget,
              not MapSet.member?(seen, neighbor),
              do: {cost, path, neighbor}

        visit(:lists.merge(rest, Enum.sort(next)), budget, seen, reads, ports ++ found)
      end
    end
  end

  defp neighbors(point, reads) do
    sides = VoxelRegion.Thermal.neighbors(point)

    Enum.map_reduce(sides, reads, fn neighbor, {cache, ctx, lookup} ->
      case cache do
        %{^neighbor => kind} ->
          {{neighbor, kind}, {cache, ctx, lookup}}

        _ ->
          {kind, ctx} = lookup.(neighbor, ctx)
          {{neighbor, kind}, {Map.put(cache, neighbor, kind), ctx, lookup}}
      end
    end)
  end
end
