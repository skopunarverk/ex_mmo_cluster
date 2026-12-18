defmodule SceneServer.Mob.Navigation do
  @moduledoc "宏格脚点导航。路径剩余部分由 Field 随个体持有，未知格保持不可通行。"
  alias SceneServer.Movement.Path
  @interval_ms 500

  @doc "世界坐标转宏格。"
  def cell({x, y, z}), do: {floor(x), floor(y), floor(z)}

  @doc "只取候选脚点所在列，按距锚点的层差选择最近站立面，同距先低后高。"
  def resolve_ground(grid_fn, {x, _, z} = pos, species, search_range \\ 16)
      when is_integer(search_range) and search_range >= 0 do
    {i, y, k} = cell(pos)
    height = ceil(species.height_m)
    low = y - search_range - 1
    high = y + search_range + height
    grid = if is_function(grid_fn, 2), do: grid_fn.({i, low, k}, {i, high, k}), else: grid_fn

    case grid do
      {status, reason} when status in [:unavailable, :error] ->
        {:unavailable, reason}

      _ ->
        # position 同时求下落点。把函数采样约束在切片内，避免向下读出界。
        column =
          if is_function(grid, 1) do
            for h <- low..high, into: %{}, do: {{i, h, k}, grid.({i, h, k})}
          else
            grid
          end

        (y - search_range)..(y + search_range)
        |> Enum.sort_by(&abs(&1 - y))
        |> Enum.find_value({:error, :no_ground}, fn gy ->
          if Path.position(column, {i, gy, k}, height).standable, do: {:ok, {x, gy * 1.0, z}}
        end)
    end
  end

  @doc "返回本步路点或明确失败，以及下次查询所需缓存。版本变更时不沿用旧路径。`match_y: false` 时按可达地表解析目标列高度。"
  def next(cache, from, {gx, gy, gz}, s, env, now, opts \\ []) do
    match_y = Keyword.get(opts, :match_y, true)
    {tx, ty, tz} = target = cell({gx, gy, gz})
    req_goal = if(match_y, do: {gx, ty * 1.0, gz}, else: {gx, :any, gz})
    key = {if(match_y, do: target, else: {tx, :any, tz}), env.revision}

    case cache do
      %{key: ^key, path: path, goal: ^req_goal, final_goal: final_goal} ->
        # 最后一个已批准的脚点也是到达后的停留点。
        case Enum.drop_while(path, &(&1 == from)) do
          [] -> {{:ok, final_goal}, cache}
          [point | _] = rest -> {{:ok, point}, %{cache | path: rest}}
        end

      %{key: ^key, cells: cells} ->
        # 同格横移会改变胶囊扫掠范围。只复用尚在原格路径上的后缀，不缓存整片 World 网格。
        case Enum.drop_while(cells, &(&1 != cell(from))) do
          [_ | rest] ->
            plan(key, target, match_y, req_goal, from, {gx, gz}, s, env, now, rest, cache.due)

          [] ->
            search(cache, key, target, match_y, req_goal, from, {gx, gz}, s, env, now)
        end

      %{key: ^key, result: result, due: due} when now < due ->
        {result, cache}

      _ ->
        search(cache, key, target, match_y, req_goal, from, {gx, gz}, s, env, now)
    end
  end

  defp search(%{due: due} = cache, _, _, _, _, _, _, _, _, now) when now < due,
    do: {{:unavailable, :throttled}, cache}

  defp search(_, key, target, match_y, req_goal, from, xz, s, env, now),
    do: plan(key, target, match_y, req_goal, from, xz, s, env, now, nil, now + @interval_ms)

  defp plan(
         key,
         {gx, gy, gz} = target,
         match_y,
         req_goal,
         from,
         {px, pz},
         s,
         env,
         now,
         suffix,
         due
       ) do
    start = cell(from)
    grid = if is_function(env.grid_fn, 2), do: env.grid_fn.(start, target), else: env.grid_fn
    height = ceil(s.height_m)
    goal_y = if(match_y, do: gy, else: nil)

    with grid when is_map(grid) or is_function(grid, 1) <- grid,
         {:ok, cells} <-
           if(is_nil(suffix),
             do:
               Path.find(grid, start, {gx, gz}, goal_y, floor(s.step_height_m), height,
                 max_nodes: env.max_nodes
               ),
             else: {:ok, suffix}
           ) do
      final_y = resolved_y(grid, start, cells, gy, match_y, height)
      final_goal = {px, final_y * 1.0, pz}
      [point | _] = path = waypoints(grid, from, final_goal, cells, s.radius_m, height)

      {{:ok, point},
       %{
         key: key,
         cells: [start | cells],
         goal: req_goal,
         final_goal: final_goal,
         path: path,
         due: due
       }}
    else
      failure ->
        result =
          case failure do
            :no_path -> :no_path
            {:error, :search_limit} -> {:unavailable, :search_limit}
            {:error, reason} -> {:unavailable, {:world_error, reason}}
            {:unavailable, _} -> failure
          end

        {result, %{key: key, result: result, due: now + @interval_ms}}
    end
  end

  defp resolved_y(_grid, _start, _cells, gy, true, _height), do: gy

  defp resolved_y(grid, start, [], _gy, false, height) do
    case Path.position(grid, start, height).landed do
      {_, ly, _} -> ly
      nil -> elem(start, 1)
    end
  end

  defp resolved_y(_grid, _start, cells, _gy, false, _height), do: cells |> List.last() |> elem(1)

  defp waypoints(grid, {x, sy, z}, {a, gy, b}, cells, radius, height) do
    y = floor(sy)

    # smooth 只返回水平点。逐层恢复脚高，上台阶先抬脚，下落先移出原列。
    points = Path.smooth(grid, {x, z}, y, cells, {a, b}, radius, height)

    {legs, _} =
      Enum.map_reduce(points, {{x, y, z}, cells}, fn {px, pz}, {{lx, ly, lz}, remaining} ->
        {level, tail} =
          case Enum.drop_while(remaining, fn {i, _, k} -> i != floor(px) or k != floor(pz) end) do
            [{_, h, _} | tail] -> {h, tail}
            [] -> {gy, []}
          end

        point = {px, level * 1.0, pz}

        leg =
          cond do
            level > ly -> [{lx, level * 1.0, lz}, point]
            level < ly -> [{px, ly * 1.0, pz}, point]
            true -> [point]
          end

        {leg, {point, tail}}
      end)

    List.flatten(legs)
  end
end
