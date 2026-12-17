defmodule VoxelRegion.SekaiBridges do
  @moduledoc """
  分类：全局系统功能。消费 `.vxatlas` 矢量分桶（`.vxv`）自动检测官道与主干河流交叉点，
  并生成可由 `VoxelRegion.World.parcel_install/4` 与 `WorldGenesis` 直接安装的石拱桥 `.vxparcel` 地块。

  工程契约：
  - 桥面铺装与官道一致（`pebble_paving = 79`），桥拱/护栏/桥墩采用 `stone = 11` 与 `granite = 12`；
  - 地块继承真实 L0，水顶遵守 y < round(water_y)，两岸接入坡度每格不超过 1 m。
  """

  alias MmoContracts.VoxelMaterialCatalog, as: Materials
  alias VoxelRegion.SekaiAtlas
  alias VoxelRegion.SekaiGeography.Terrain

  @mat_air 0
  require Logger
  @mat_stone 11
  @mat_granite 12
  @mat_ice 20
  @mat_water 21
  @mat_pebble_paving 79
  @tier_step 26

  @default_min_spacing_m 48.0

  @type crossing :: %{
          id: String.t(),
          road_id: integer(),
          road_tier: String.t(),
          road_width_m: float(),
          river_name_zh: String.t() | nil,
          river_name_latin: String.t() | nil,
          river_width_m: float(),
          x: float(),
          water_y: float(),
          z: float(),
          dir_x: float(),
          dir_z: float()
        }

  @doc """
  扫描 `.vxatlas` 图集全部 `.vxv` 矢量分桶，检测官道与主干河流的二维交叉点并按 `min_spacing_m` 去重聚类。
  """
  @spec detect_crossings(SekaiAtlas.t(), keyword()) :: {:ok, [crossing()]} | {:error, term()}
  def detect_crossings(%SekaiAtlas{} = atlas, opts \\ []) do
    min_spacing = Keyword.get(opts, :min_spacing_m, @default_min_spacing_m) * 1.0
    {min_x, max_x, min_z, max_z} = atlas_world_bounds(atlas)

    with {:ok, buckets} <- SekaiAtlas.fetch_vectors_for_box(atlas, {min_x, max_x}, {min_z, max_z}) do
      roads =
        buckets
        |> Enum.flat_map(&Map.get(&1, "roads", []))
        |> Enum.uniq_by(&{&1["id"], length(&1["points"] || [])})

      rivers =
        buckets
        |> Enum.flat_map(&Map.get(&1, "rivers", []))
        |> Enum.uniq_by(&{&1["from_cell"], &1["to_cell"], length(&1["points"] || [])})

      raw_hits =
        for road <- roads,
            {ra, rb} <- polyline_segments_2d(road["points"] || []),
            river <- rivers,
            {va, vb} <- polyline_segments_3d(river["points"] || []),
            {:hit, ix, iz, water_y} <- [segment_intersection(ra, rb, va, vb)],
            ix >= min_x and ix <= max_x and iz >= min_z and iz <= max_z do
          {dx, dz} = unit_dir(ra, rb)

          %{
            road_id: road["id"] || 0,
            road_tier: to_string(road["tier"] || "regional"),
            road_width_m: (road["width_m"] || 8.0) * 1.0,
            river_name_zh: river["name_zh"],
            river_name_latin: river["name_latin"],
            river_width_m: (river["width_m"] || 12.0) * 1.0,
            x: ix,
            water_y: water_y,
            z: iz,
            dir_x: dx,
            dir_z: dz
          }
        end

      clustered =
        raw_hits
        |> Enum.sort_by(&{&1.road_id, round(&1.x), round(&1.z)})
        |> cluster_crossings(min_spacing)
        |> Enum.with_index(1)
        |> Enum.map(fn {hit, idx} ->
          Map.put(Map.put(hit, :atlas_dir, atlas.dir), :id, "sekai_bridge_#{hit.road_id}_#{idx}")
        end)

      {:ok, clustered}
    end
  end

  @doc "使用真实地形采样构造单桥地块。提供 :store 或 :atlas_dir，也可传入检测结果携带的图集目录。"
  def build_bridge_parcel(crossing, opts \\ []) do
    build = fn t ->
      with {:ok, _, changes} <- bridge(t, crossing), do: Terrain.parcel(t, changes, 0, opts)
    end

    cond do
      opts[:store] -> Terrain.with_cache(opts[:store], build)
      dir = opts[:atlas_dir] || crossing[:atlas_dir] -> Terrain.with_store(dir, build)
      true -> {:error, :missing_sekai_atlas}
    end
  end

  @doc "从真实河床和干岸推导桥体并写出地块。不可通行的交点只返回拒建原因。"
  def generate_bridge_parcels(atlas_dir, out_dir, opts \\ []) do
    with {:ok, atlas} <- SekaiAtlas.open(atlas_dir) do
      plan(atlas, opts, fn t, c, changes ->
        Terrain.write(t, changes, 0, out_dir, c.id, c.id, opts) |> Enum.map(&elem(&1, 0))
      end)
    end
  end

  @doc "仅查询通过和地块生成相同几何门禁的桥位，不写文件。"
  def planned_crossings(atlas, opts \\ []) do
    with {:ok, plan} <- plan(atlas, opts, fn _, _, _ -> [] end), do: {:ok, plan.crossings}
  end

  defp plan(atlas, opts, emit) do
    with {:ok, hits} <- detect_crossings(atlas, opts) do
      build = fn t ->
        result =
          Enum.reduce(hits, %{crossings: [], parcels: [], skipped: []}, fn hit, acc ->
            case Enum.find(acc.crossings, &covers?(&1, hit)) do
              nil ->
                case bridge(t, hit) do
                  {:ok, c, changes} ->
                    %{
                      acc
                      | crossings: acc.crossings ++ [c],
                        parcels: acc.parcels ++ emit.(t, c, changes)
                    }

                  {:error, reason} ->
                    skip(acc, hit, reason)
                end

              _ ->
                skip(acc, hit, :covered_by_bridge)
            end
          end)

        {:ok, result}
      end

      if opts[:terrain], do: build.(opts[:terrain]), else: Terrain.with_store(atlas.dir, build)
    end
  end

  defp skip(acc, hit, reason) do
    Logger.warning("sekai_bridge_skipped id=#{hit.id} reason=#{reason}",
      bridge_id: hit.id,
      reason: reason
    )

    %{acc | skipped: acc.skipped ++ [%{id: hit.id, reason: reason}]}
  end

  defp covers?(c, hit) do
    dx = hit.x - c.x
    dz = hit.z - c.z
    u = (dx * c.dir_x + dz * c.dir_z) * c.scale

    c.road_id == hit.road_id and abs(dx * c.dir_z - dz * c.dir_x) < 1 and u >= -c.left and
      u <= c.right
  end

  # 按主轴栅格化官道，任意相邻格至多跨过一个断面。每个断面用同一桥面标高。
  defp position(c, i, j) do
    if abs(c.dir_x) >= abs(c.dir_z) do
      x = round(c.x) + if(c.dir_x > 0, do: i, else: -i)
      {x, round(c.z + (x - c.x) * c.dir_z / c.dir_x) + j}
    else
      z = round(c.z) + if(c.dir_z > 0, do: i, else: -i)
      {round(c.x + (z - c.z) * c.dir_x / c.dir_z) + j, z}
    end
  end

  # 以三个 L0 区域边长为整桥工程上限，避免沿峡谷追岸数百米。
  @max_span_m 3 * VoxelRegion.Spatial.region_size()

  defp bridge(t, hit) do
    scale = max(abs(hit.dir_x), abs(hit.dir_z))
    half = max(2, round(hit.road_width_m / (2 * scale)))
    c = Map.merge(hit, %{scale: scale, half_width: half})
    limit = floor(@max_span_m * scale)

    with {:ok, center} <- section(t, c, 0),
         {:ok, left} <- shore(t, c, -1, limit, center),
         {:ok, right} <- shore(t, c, 1, limit, center),
         true <- left.n + right.n <= limit || {:error, :span_limit},
         true <- abs(left.y - right.y) <= left.n + right.n || {:error, :unreachable_grade} do
      sections = Enum.reverse(left.sections) ++ [center] ++ right.sections
      heights = profile(sections, left, right)

      with {:ok, piers, footings} <- validate_profile(t, c, sections, heights, left, right) do
        bays =
          piers
          |> Enum.chunk_every(2, 1, :discard)
          |> Enum.map(fn [a, b] -> bay(sections, heights, a, b, c.half_width) end)

        info =
          Map.merge(c, %{
            left: left.n,
            right: right.n,
            left_bank_y: left.y,
            right_bank_y: right.y,
            span_m: (left.n + right.n) / scale,
            deck_y: Enum.at(heights, left.n),
            left_bank: position(c, -left.n, 0),
            right_bank: position(c, right.n, 0),
            exit_steps_m: [left.step, right.step],
            bays: bays,
            profile: heights
          })

        {:ok, info, build_cells(info, sections, piers, footings)}
      end
    end
  end

  # 两侧额外一列覆盖斜向栅格取整的横向偏移。先取全宽最高水格，
  # 再决定纵坡，不允许靠清空河水获得桥面净空。
  defp section(t, c, i) do
    {x0, x1, z0, z1} = atlas_world_bounds(t.store.atlas)
    extent = c.half_width + 1
    points = for j <- -extent..extent, do: {j, position(c, i, j)}

    if Enum.all?(points, fn {_, {x, z}} -> x >= x0 and x < x1 and z >= z0 and z < z1 end) do
      cols =
        Enum.map(points, fn {j, {x, z}} ->
          {ground, water, cover} = Terrain.surface(t, x, z)

          # SekaiSynth 将冻结水柱的顶格变成冰。surface 在冰面停止，冰盖及其下的水仍属湿区。
          water = water || if(Terrain.material(t, {x, ground, z}) == @mat_ice, do: ground)
          top = Enum.reduce(cover, water || ground, fn {y, _}, acc -> max(acc, y) end)
          %{j: j, x: x, z: z, ground: ground, water: water, top: top, cover: cover}
        end)

      wet = for %{water: w} <- cols, is_integer(w), do: w
      {:ok, %{i: i, cols: cols, water: Enum.max(wet, fn -> nil end)}}
    else
      {:error, :atlas_boundary}
    end
  end

  defp shore(t, c, sign, limit, center) do
    # 按每格最多下降一米传播水顶约束。出口必须是未改动的整排干岸。
    initial = {[], if(center.water, do: center.water + 2)}

    Enum.reduce_while(1..limit, initial, fn n, {sections, required} ->
      case section(t, c, n * sign) do
        {:error, _} = e ->
          {:halt, e}

        {:ok, row} ->
          bank =
            if n >= 5 and row.water == nil and hd(sections).water == nil do
              exit_ground(c, row, hd(sections), required)
            end

          if bank do
            {:halt, {:ok, Map.merge(bank, %{n: n - 1, sections: Enum.reverse(sections)})}}
          else
            floor = if row.water, do: row.water + 2
            next = if required, do: max(required - 1, floor || required - 1), else: floor
            {:cont, {[row | sections], next}}
          end
      end
    end)
    |> case do
      {:ok, _} = ok -> ok
      {:error, _} = e -> e
      _ -> {:error, :no_full_width_dry_exit}
    end
  end

  # 同时覆盖轴向直走与随道路方向斜走的出口。所有可走列的 ±1 可达区间必须有交集。
  defp exit_ground(c, row, last, required) do
    {dx, dz} = position(c, row.i, 0)
    {px, pz} = position(c, last.i, 0)
    shift = if abs(c.dir_x) >= abs(c.dir_z), do: pz - dz, else: px - dx
    exits = Enum.filter(row.cols, &(abs(&1.j) < c.half_width or abs(&1.j - shift) < c.half_width))
    {low, high} = Enum.min_max(Enum.map(exits, & &1.ground))
    y = max(round((low + high) / 2), required || high - 1)

    if y <= low + 1 and y >= high - 1 and Enum.all?(exits, &(&1.top == &1.ground)) do
      %{y: y, step: max(abs(y - low), abs(high - y))}
    end
  end

  defp profile(sections, left, right) do
    span = left.n + right.n
    delta = right.y - left.y

    rise =
      cond do
        abs(delta) * 4 > span -> 0
        span >= 26 -> 3
        true -> 2
      end

    # Felzenszwalb & Huttenlocher (2012) 一维 L1 距离变换取负：
    # 双向扫描传播水顶下界，通常每两格升一米。保留小数到最后，避免逐步取整累积误差。
    slope = max(0.5, abs(delta) / span)
    relax = fn y, prev -> max(y, prev - slope) end

    sections
    |> Enum.map(fn s ->
      t = (left.n + s.i) / span
      y = left.y + delta * t + rise * 4 * t * (1 - t)
      if s.water, do: max(y, s.water + 2), else: y
    end)
    |> Enum.scan(relax)
    |> Enum.reverse()
    |> Enum.scan(relax)
    |> Enum.reverse()
    |> Enum.with_index(fn y, d ->
      # 只在缓坡无法接岸时，贴合由两个端点限定的最大可达高度。
      min(round(y), min(left.y + d, right.y + span - d))
    end)
  end

  defp validate_profile(t, c, sections, heights, left, right) do
    cond do
      hd(heights) != left.y or List.last(heights) != right.y or left.step > 1 or right.step > 1 ->
        {:error, :disconnected_exit}

      Enum.any?(Enum.chunk_every(heights, 2, 1, :discard), fn [a, b] -> abs(a - b) > 1 end) ->
        {:error, :unreachable_grade}

      Enum.any?(Enum.zip(sections, heights), fn {s, y} -> s.water != nil and y < s.water + 2 end) ->
        {:error, :insufficient_water_clearance}

      true ->
        locate_piers(t, c, Enum.zip(sections, heights), left.n + right.n)
    end
  end

  defp locate_piers(t, c, profile, span) do
    count = if span < 22, do: 1, else: max(2, round(span / 18))

    piers =
      for i <- 0..count do
        p = round(i * span / count)
        offsets = if p in [0, span], do: [0], else: [0, -1, 1, -2, 2]

        Enum.find_value(offsets, fn offset ->
          center = p + offset
          rows = Enum.slice(profile, max(center - 1, 0)..min(center + 1, span))

          bases =
            for {s, y} <- rows,
                col <- s.cols,
                abs(col.j) <= c.half_width,
                do: {{col.x, col.z}, rock_y(t, col, y)}

          if Enum.all?(bases, fn {_, base} -> is_integer(base) end), do: {center, bases}
        end)
      end

    if nil in piers do
      {:error, :unsupported_pier}
    else
      {centers, bases} = Enum.unzip(piers)
      {:ok, centers, Map.new(List.flatten(bases))}
    end
  end

  # 挖方可能切穿洞顶。只从施工后留下的墩底往下找，按图集有符号 Q4 高程下界及合成深度限定搜索。
  defp rock_y(t, col, y) do
    start = min(col.ground, y - 2)
    {_, _, soil, cave, _, _, _} = t.store.config
    bottom = min(start, div(-32_768, 16)) - max(soil, cave)

    Enum.find(start..bottom//-1, fn cy ->
      mat = Terrain.material(t, {col.x, cy, col.z})

      mat not in [@mat_air, @mat_water, @mat_ice] and
        not Materials.natural_vegetation?(mat) and Materials.blocks_movement?(mat)
    end)
  end

  # 两端扣除墩身，首尾两个净跨断面恰在椭圆的两端。下层横撑共享水平起拱线。
  defp bay(sections, heights, a, b, half_width) do
    first = a + 2
    last = b - 2
    radius = (last - first) / 2
    drop = round(radius * 0.78) |> max(2) |> min(7)
    spring = min(Enum.at(heights, first), Enum.at(heights, last)) - 2 - drop
    rows = Enum.slice(sections, first..last)
    floor = Enum.max(for s <- rows, col <- s.cols, do: col.water || col.ground)
    water = Enum.max(for(s <- rows, s.water, do: s.water), fn -> nil end)
    tier_drop = min(5, max(4, drop))

    tiers =
      for level <- 1..2,
          crown = spring - level * @tier_step,
          crown >= floor,
          top = crown + 4,
          is_nil(water) or crown - tier_drop >= water + 6,
          tier_clear?(rows, half_width, radius, tier_drop, top),
          do: top

    %{
      first: first,
      last: last,
      radius: radius,
      drop: drop,
      spring_y: spring,
      tier_drop: tier_drop,
      tiers: tiers
    }
  end

  # 整层拱券、腹墙和腰线一并接纳。surface 已列出地表以上所有植被，不逐格绕开树冠或岩凸。
  defp tier_clear?(rows, half_width, radius, drop, top) do
    rows
    |> Enum.with_index()
    |> Enum.all?(fn {s, offset} ->
      bottom = top - tier_depth(drop, arch_curve(offset, radius))

      Enum.all?(s.cols, fn col ->
        abs(col.j) > half_width or
          (bottom > col.ground and Enum.all?(col.cover, fn {cy, _} -> cy not in bottom..top end))
      end)
    end)
  end

  defp arch_curve(offset, radius) do
    u = offset / radius - 1
    1 - :math.sqrt(max(0.0, 1 - u * u))
  end

  defp tier_depth(drop, curve), do: 4 + round(drop * curve)

  defp build_cells(c, sections, piers, footings) do
    for {s, y} <- Enum.zip(sections, c.profile),
        d = s.i + c.left,
        shape = section_shape(c.bays, d, y, s.water),
        col <- s.cols,
        abs(col.j) <= c.half_width,
        reduce: %{} do
      acc ->
        edge = abs(col.j) == c.half_width
        rail = if edge, do: if(d in piers, do: 2, else: 1), else: 0

        acc =
          Enum.reduce((y - 1)..max(y + 4, col.top), acc, fn cy, cells ->
            mat =
              cond do
                cy > y + rail -> @mat_air
                cy == y and not edge -> @mat_pebble_paving
                true -> @mat_stone
              end

            Map.put(cells, {col.x, cy, col.z}, mat)
          end)

        masonry(acc, footings, shape, col, y)
    end
  end

  defp section_shape(bays, d, y, water) do
    case Enum.find(bays, &(d in &1.first..&1.last)) do
      nil ->
        # 取相邻拱脚的矢高，帽石随本断面桥面起伏，避免斜坡上同墩出现两道错层线脚。
        adjacent = Enum.find(bays, &(d in (&1.first - 3)..(&1.last + 3)))
        {:pier, y - 2 - adjacent.drop}

      bay ->
        curve = arch_curve(d - bay.first, bay.radius)
        raw = y - 2 - round(bay.drop * curve)
        bottom = if water, do: max(raw, water + 2), else: raw
        {:arch, bottom, bay.tiers, tier_depth(bay.tier_drop, curve)}
    end
  end

  defp masonry(cells, footings, {:pier, cap}, col, y) do
    rock = Map.fetch!(footings, {col.x, col.z})

    Enum.reduce(rock..(y - 2), cells, fn cy, acc ->
      mat = if cy == cap, do: @mat_stone, else: @mat_granite
      Map.put(acc, {col.x, cy, col.z}, mat)
    end)
  end

  defp masonry(cells, _footings, {:arch, bottom, tiers, depth}, col, y) do
    start = max(bottom, col.ground + 1)

    cells =
      Enum.reduce(start..(y - 2)//1, cells, fn cy, acc ->
        mat = if cy < start + 2, do: @mat_stone, else: @mat_granite
        Map.put(acc, {col.x, cy, col.z}, mat)
      end)

    for top <- tiers,
        cy <- (top - depth)..top,
        reduce: cells do
      acc ->
        mat = if cy == top or cy < top - depth + 2, do: @mat_stone, else: @mat_granite
        Map.put(acc, {col.x, cy, col.z}, mat)
    end
  end

  # ---- 几何计算辅助 ----

  defp atlas_world_bounds(%SekaiAtlas{} = atlas) do
    min_x = atlas.tile_min_x * atlas.tile_size_m
    max_x = (atlas.tile_max_x + 1) * atlas.tile_size_m
    min_z = atlas.tile_min_z * atlas.tile_size_m
    max_z = (atlas.tile_max_z + 1) * atlas.tile_size_m
    {min_x, max_x, min_z, max_z}
  end

  defp polyline_segments_2d(pts) when length(pts) >= 2 do
    pts
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.map(fn [[ax, az], [bx, bz]] -> {{ax * 1.0, az * 1.0}, {bx * 1.0, bz * 1.0}} end)
  end

  defp polyline_segments_2d(_), do: []

  defp polyline_segments_3d(pts) when length(pts) >= 2 do
    pts
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.map(fn [[ax, ay, az], [bx, by, bz]] ->
      {{ax * 1.0, ay * 1.0, az * 1.0}, {bx * 1.0, by * 1.0, bz * 1.0}}
    end)
  end

  defp polyline_segments_3d(_), do: []

  defp segment_intersection({ax, az}, {bx, bz}, {cx, cy, cz}, {dx, dy, dz}) do
    rx = bx - ax
    rz = bz - az
    sx = dx - cx
    sz = dz - cz
    denom = rx * sz - rz * sx

    if abs(denom) < 1.0e-9 do
      :miss
    else
      qpx = cx - ax
      qpz = cz - az
      t = (qpx * sz - qpz * sx) / denom
      u = (qpx * rz - qpz * rx) / denom

      if t >= 0.0 and t <= 1.0 and u >= 0.0 and u <= 1.0 do
        ix = ax + t * rx
        iz = az + t * rz
        water_y = cy + u * (dy - cy)
        {:hit, ix, iz, water_y}
      else
        :miss
      end
    end
  end

  defp unit_dir({ax, az}, {bx, bz}) do
    dx = bx - ax
    dz = bz - az
    len = :math.sqrt(dx * dx + dz * dz)
    if len > 1.0e-6, do: {dx / len, dz / len}, else: {1.0, 0.0}
  end

  defp cluster_crossings(hits, min_spacing) do
    min_sq = min_spacing * min_spacing

    Enum.reduce(hits, [], fn hit, acc ->
      too_close =
        Enum.any?(acc, fn existing ->
          dx = hit.x - existing.x
          dz = hit.z - existing.z
          dx * dx + dz * dz < min_sq
        end)

      if too_close, do: acc, else: [hit | acc]
    end)
    |> Enum.reverse()
  end
end
