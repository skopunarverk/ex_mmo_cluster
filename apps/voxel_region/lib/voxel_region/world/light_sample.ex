defmodule VoxelRegion.World.LightSample do
  @moduledoc """
  P2-D 相对照度。光源和受光位置都取同一热拍的起始状态，消除结构步进顺序影响。
  仅查询实占用微格，不引入人物或手持物遮挡。读页产生的缓存随 World 状态返回。
  """
  alias MmoContracts.WorldTime
  alias VoxelRegion.{Damage, Magic.Structure, Phase}
  alias VoxelRegion.World.Canonical

  @range 8
  @sky 64
  @rays 8
  @full 10_000

  @doc "每个活跃感光结构得到一个整数基点读数，关阀时不取样。"
  def read(state, ordered, sites, now_us) do
    sensors = for {id, %{structure: %{appearance_enabled: true}}} <- ordered, do: id

    if sensors == [] do
      {%{}, state}
    else
      %{minute_of_day: minute} = WorldTime.at_configured(now_us)
      sunlight = max(0, round(-@full * :math.cos(minute * :math.pi() / 720)))
      lights = sources(state.thermal_work.burning, ordered, sites)

      Enum.reduce(sensors, {%{}, state}, fn id, {readings, st} ->
        pos = sites[id].position
        {sky, st} = sky(st, pos, sunlight)

        {bp, st} =
          Enum.reduce(nearby(lights, id, pos), {sky, st}, fn {d2, _, point, w, fire}, {bp, acc} ->
            {visible, acc} = visible(acc, pos, point, d2, fire)

            # 100 W 在 1 m 处取满量程，近场封顶；只测相对照度，不向能量池充能。
            gain = if visible, do: round(100 * w / max(1, d2)), else: 0
            {min(@full, bp + gain), acc}
          end)

        {Map.put(readings, id, bp), st}
      end)
    end
  end

  # 只遍历热工作集中的燃烧足迹，按宏格去重。同拍共用三维光源桶。
  defp sources(burning, ordered, sites) do
    lamps =
      for {id, e} <- ordered,
          w = Structure.emission_w(e.structure),
          w > 0,
          do: {id, sites[id].position, w, nil}

    fires =
      for {_, cells} <- burning,
          {x, y, z} = cell <- cells,
          uniq: true,
          do: {:fire, {x + 0.5, y + 0.5, z + 0.5}, 100, cell}

    Enum.group_by(lamps ++ fires, fn {_, p, _, _} -> bucket(p) end)
  end

  defp bucket({x, y, z}), do: {floor(x / @range), floor(y / @range), floor(z / @range)}

  defp nearby(lights, id, {x, y, z} = pos) do
    {i, j, k} = bucket(pos)

    for(
      dx <- -1..1,
      dy <- -1..1,
      dz <- -1..1,
      {other, {a, b, c} = point, w, fire} <- Map.get(lights, {i + dx, j + dy, k + dz}, []),
      other != id,
      d2 = (a - x) * (a - x) + (b - y) * (b - y) + (c - z) * (c - z),
      d2 <= @range * @range,
      do: {d2, other, point, w, fire}
    )
    |> Enum.sort()
    |> Enum.take(@rays)
  end

  defp sky(state, _, 0), do: {0, state}

  defp sky(state, {x, y, z}, sunlight) do
    # 从上方第一格底面到第 64 格顶面前，避免把第 65 格边界算入。
    {visible, state} = trace(state, {x, floor(y) + 1.0, z}, {0.0, 1.0, 0.0}, @sky - 0.0625, nil)
    {if(visible, do: sunlight, else: 0), state}
  end

  defp visible(state, _, _, d2, _) when d2 == 0, do: {true, state}

  defp visible(state, {x, y, z} = origin, {a, b, c}, d2, fire) do
    d = :math.sqrt(d2)
    trace(state, origin, {(a - x) / d, (b - y) / d, (c - z) / d}, d, fire)
  end

  defp opaque_at(micro, state) do
    {hit, state} = Canonical.target_at(micro, state)
    if hit && Phase.liquid?(hit.material), do: {nil, state}, else: {hit, state}
  end

  defp trace(state, origin, dir, length, fire) do
    case Damage.raycast(origin, dir, length, state, &opaque_at/2) do
      {:error, :no_target, state} -> {true, state}
      # 燃烧格本身就是终点，命中其表面仍然可见。
      {:ok, hit, state} -> {fire != nil and Damage.macro(hit) == fire, state}
    end
  end
end
