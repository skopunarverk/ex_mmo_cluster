defmodule VoxelRegion.SekaiGeography do
  @moduledoc """
  分类：全局系统功能。Sekai `.vxatlas` 矢量（`.vxv`）与放置物（`.vxp`）的运行时地理查询与
  Voxim 世界地图（`UVoximMapAtlasAsset` / `FVoximMapLandmark`）标注导出器。

  为大地图/小地图、地名横幅、NPC 语境与任务系统提供单一事实源地理查询：
  - `query_region/3`：按世界 XZ 盒查询去重后的聚落、山口、矿点、河流、官道、溪涧与湖泊；
  - `nearest_place/3`：按玩家/NPC 坐标快速定位最近命名聚落、河流或山口；
  - `export_voxim_map_overlay/2`：输出对齐 Voxim `FVoximMapLandmark` 与水系/道路折线的地图叠加 JSON。
  """

  alias VoxelRegion.{SekaiAtlas, SekaiBridges}

  @doc "按世界坐标盒 `{min_x, max_x}`, `{min_z, max_z}` 联合查询去重后的 `.vxv` 矢量与 `.vxp` 放置物。"
  @spec query_region(SekaiAtlas.t(), {number(), number()}, {number(), number()}) ::
          {:ok, map()} | {:error, term()}
  def query_region(%SekaiAtlas{} = atlas, {min_x, max_x}, {min_z, max_z}) do
    box = {min_x, max_x, min_z, max_z}
    x_range = {floor(min_x), ceil(max_x)}
    z_range = {floor(min_z), ceil(max_z)}

    with {:ok, v_buckets} <- SekaiAtlas.fetch_vectors_for_box(atlas, x_range, z_range),
         {:ok, p_buckets} <-
           SekaiAtlas.fetch_placements_for_box(atlas, x_range, z_range) do
      settlements =
        p_buckets
        |> Enum.flat_map(&Map.get(&1, "settlements", []))
        |> Enum.filter(&inside?(&1["x"], &1["z"], box))
        |> Enum.uniq_by(& &1["id"])
        |> Enum.sort_by(& &1["id"])

      passes =
        p_buckets
        |> Enum.flat_map(&Map.get(&1, "passes", []))
        |> Enum.filter(&inside?(&1["x"], &1["z"], box))
        |> Enum.uniq_by(& &1["cell"])
        |> Enum.sort_by(& &1["cell"])

      deposits =
        p_buckets
        |> Enum.flat_map(&Map.get(&1, "mineral_deposits", []))
        |> Enum.filter(&inside?(&1["x"], &1["z"], box))
        |> Enum.uniq_by(&{&1["species_id"], round(&1["x"] || 0), round(&1["z"] || 0)})

      rivers =
        v_buckets
        |> Enum.flat_map(&Map.get(&1, "rivers", []))
        |> Enum.filter(&intersects?(&1["points"], box))
        |> Enum.uniq_by(&{&1["from_cell"], &1["to_cell"], length(&1["points"] || [])})

      roads =
        v_buckets
        |> Enum.flat_map(&Map.get(&1, "roads", []))
        |> Enum.filter(&intersects?(&1["points"], box))
        |> Enum.uniq_by(&{&1["id"], length(&1["points"] || [])})

      creeks =
        v_buckets
        |> Enum.flat_map(&Map.get(&1, "creeks", []))
        |> Enum.filter(&intersects?(&1["points"], box))
        |> Enum.uniq_by(& &1["points"])

      lakes =
        v_buckets
        |> Enum.flat_map(&Map.get(&1, "lakes", []))
        |> Enum.filter(&lake_intersects?(&1, box))
        |> Enum.uniq_by(& &1["lake_id"])

      {:ok,
       %{
         settlements: settlements,
         passes: passes,
         mineral_deposits: deposits,
         rivers: rivers,
         roads: roads,
         creeks: creeks,
         lakes: lakes
       }}
    end
  rescue
    e in [ArgumentError, FunctionClauseError, ArithmeticError] ->
      {:error, {:invalid_geography, Exception.message(e)}}
  end

  @doc "查询距离 `(x_m, z_m)` 最近的地名要素（聚落 / 山口 / 命名河流），供地名横幅与 NPC 语境使用。"
  @spec nearest_place(SekaiAtlas.t(), number(), number(), keyword()) ::
          {:ok, map() | nil} | {:error, term()}
  def nearest_place(%SekaiAtlas{} = atlas, x_m, z_m, opts \\ []) do
    radius = Keyword.get(opts, :radius_m, 2048)

    with {:ok, geo} <-
           query_region(atlas, {x_m - radius, x_m + radius}, {z_m - radius, z_m + radius}) do
      candidates =
        Enum.map(geo.settlements, fn s ->
          dist = dist2d(x_m, z_m, s["x"] || 0.0, s["z"] || 0.0)

          %{
            kind: :settlement,
            id: "settlement:#{s["id"]}",
            name_zh: s["name_zh"],
            name_latin: s["name_latin"],
            polity_zh: s["polity_zh"],
            tier: s["tier"],
            x: s["x"],
            y: s["surface_y_m"],
            z: s["z"],
            distance_m: dist
          }
        end) ++
          Enum.map(geo.passes, fn p ->
            dist = dist2d(x_m, z_m, p["x"] || 0.0, p["z"] || 0.0)

            %{
              kind: :mountain_pass,
              id: "pass:#{p["cell"]}",
              name_zh: "山口 #{p["cell"]}",
              name_latin: nil,
              polity_zh: nil,
              tier: "pass",
              x: p["x"],
              y: p["elevation_m"],
              z: p["z"],
              distance_m: dist
            }
          end) ++
          Enum.flat_map(geo.rivers, fn r ->
            pts = r["points"] || []

            if length(pts) >= 2 and (is_binary(r["name_zh"]) or is_binary(r["name_latin"])) do
              {best_d, [rx, ry, rz]} =
                pts
                |> Enum.chunk_every(2, 1, :discard)
                |> Enum.map(&project(&1, x_m, z_m))
                |> Enum.min_by(&elem(&1, 0))

              [
                %{
                  kind: :river,
                  id: "river:#{r["from_cell"]}_#{r["to_cell"]}",
                  name_zh: r["name_zh"],
                  name_latin: r["name_latin"],
                  polity_zh: nil,
                  tier: "river",
                  x: rx,
                  y: ry,
                  z: rz,
                  distance_m: best_d
                }
              ]
            else
              []
            end
          end)

      nearest =
        candidates
        |> Enum.filter(&(&1.distance_m <= radius))
        |> Enum.min_by(& &1.distance_m, fn -> nil end)

      {:ok, nearest}
    end
  end

  @doc """
  导出与 Voxim `UVoximMapAtlasAsset` / `FVoximMapLandmark` 严格对齐的大地图叠加层 JSON 结构，
  涵盖聚落、山口、河流地标及官道。`:include_bridges` 默认启用，`:crossings` 可传入已装配的桥位与桥面高度。
  """
  @spec export_voxim_map_overlay(SekaiAtlas.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def export_voxim_map_overlay(%SekaiAtlas{} = atlas, opts \\ []) do
    min_x = atlas.tile_min_x * atlas.tile_size_m
    max_x = (atlas.tile_max_x + 1) * atlas.tile_size_m
    min_z = atlas.tile_min_z * atlas.tile_size_m
    max_z = (atlas.tile_max_z + 1) * atlas.tile_size_m

    with :ok <- VoxelRegion.SekaiProvenance.require_fingerprint(atlas),
         {:ok, geo} <- query_region(atlas, {min_x, max_x}, {min_z, max_z}),
         :ok <- validate_lines(geo),
         {:ok, bridges} <- overlay_bridges(atlas, opts) do
      landmarks =
        build_settlement_landmarks(geo.settlements) ++
          build_pass_landmarks(geo.passes) ++
          build_river_landmarks(geo.rivers) ++
          build_bridge_landmarks(bridges)

      overlay = %{
        "schema" => "voxim-map-overlay-v1",
        "atlas_id" => atlas.atlas_id,
        "source_fingerprint_hex" => atlas.source_fingerprint_hex,
        "coordinate_frame" => atlas.coordinate_frame,
        "world_min_xz" => [min_x, min_z],
        "world_max_xz" => [max_x, max_z],
        "landmarks" => landmarks,
        "rivers" =>
          Enum.map(geo.rivers, fn r ->
            %{
              "name_zh" => r["name_zh"] || "",
              "name_latin" => r["name_latin"] || "",
              "strahler_order" => r["strahler_order"],
              "width_m" => r["width_m"],
              "points_xz" => Enum.map(r["points"] || [], fn [x, _y, z] -> [x, z] end)
            }
          end),
        "roads" =>
          Enum.map(geo.roads, fn r ->
            %{
              "id" => r["id"],
              "tier" => r["tier"],
              "width_m" => r["width_m"],
              "points_xz" => r["points"] || []
            }
          end),
        "bridges" =>
          Enum.map(bridges, fn b ->
            %{
              "id" => b.id,
              "road_id" => b.road_id,
              "road_tier" => b.road_tier,
              "canonical_pos" => [b.x, b.deck_y, b.z],
              "river_name_zh" => b.river_name_zh || ""
            }
          end)
      }

      {:ok, overlay}
    end
  end

  @doc "导出大地图叠加层并原子写出到 JSON 文件。"
  @spec export_voxim_map_overlay_file(String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def export_voxim_map_overlay_file(atlas_dir, out_path, opts \\ [])
      when is_binary(atlas_dir) and is_binary(out_path) do
    with {:ok, atlas} <- SekaiAtlas.open(atlas_dir),
         {:ok, overlay} <- export_voxim_map_overlay(atlas, opts) do
      File.mkdir_p!(Path.dirname(out_path))
      tmp = out_path <> ".tmp"
      File.write!(tmp, Jason.encode!(overlay, pretty: true))
      File.rename!(tmp, out_path)
      {:ok, overlay}
    end
  end

  # ---- 内部地标构造（字段严格对齐 FVoximMapLandmark） ----

  defp overlay_bridges(atlas, opts) do
    cond do
      not Keyword.get(opts, :include_bridges, true) -> {:ok, []}
      Keyword.has_key?(opts, :crossings) -> {:ok, opts[:crossings]}
      true -> SekaiBridges.planned_crossings(atlas, opts)
    end
  end

  defp validate_lines(geo) do
    valid = fn row ->
      is_number(row["width_m"]) and row["width_m"] > 0 and length(row["points"]) >= 2
    end

    cond do
      r =
          Enum.find(geo.rivers, fn r ->
            not (valid.(r) and is_integer(r["strahler_order"]) and r["strahler_order"] > 0 and
                     Enum.all?(
                       r["points"],
                       &match?([x, y, z] when is_number(x) and is_number(y) and is_number(z), &1)
                     ))
          end) ->
        {:error, {:invalid_river, r["from_cell"]}}

      r =
          Enum.find(geo.roads, fn r ->
            not (valid.(r) and is_integer(r["id"]) and r["tier"] in ~w(trunk regional local) and
                     Enum.all?(
                       r["points"],
                       &match?([x, z] when is_number(x) and is_number(z), &1)
                     ))
          end) ->
        {:error, {:invalid_road, r["id"]}}

      true ->
        :ok
    end
  end

  # Sekai VectorLakeRecord 当前只导出 sample_x/sample_z，不能从面积猜测湖岸。
  defp lake_intersects?(%{"sample_x" => x, "sample_z" => z}, box), do: inside?(x, z, box)
  defp lake_intersects?(%{"x" => x, "z" => z}, box), do: inside?(x, z, box)

  defp lake_intersects?(%{"min_xz" => [x0, z0], "max_xz" => [x1, z1]}, {a, b, c, d}),
    do: x0 <= b and x1 >= a and z0 <= d and z1 >= c

  defp lake_intersects?(%{"polygon_xz" => [head | _] = pts}, {a, _, c, _} = box) do
    ring = pts ++ [head]
    # 盒子完全被湖围住时边界并不相交，以奇偶规则检验盒角。
    intersects?(ring, box) or
      ring
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.count(fn [[x, z], [u, v]] ->
        z > c != v > c and a < x + (c - z) * (u - x) / (v - z)
      end)
      |> rem(2) == 1
  end

  defp inside?(x, z, {a, b, c, d}), do: x >= a and x <= b and z >= c and z <= d
  defp xz([x, z]), do: {x, z}
  defp xz([x, _, z]), do: {x, z}

  # Liang–Barsky 线段裁剪。仅相交判定，不改变导出的折线坐标。
  defp intersects?(points, {a, b, c, d} = box) when is_list(points) and length(points) >= 2 do
    points
    |> Enum.map(&xz/1)
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.any?(fn [{x, z}, {u, v}] ->
      inside?(x, z, box) or
        case clip({0.0, 1.0}, x, u - x, a, b) do
          nil -> false
          t -> clip(t, z, v - z, c, d) != nil
        end
    end)
  end

  defp intersects?(_, _), do: raise(ArgumentError, "折线至少需要两个点")
  defp clip(t, x, delta, a, b) when delta == 0, do: if(x >= a and x <= b, do: t)

  defp clip({lo, hi}, x, delta, a, b) do
    p = (a - x) / delta
    q = (b - x) / delta
    left = max(lo, min(p, q))
    right = min(hi, max(p, q))
    if left <= right, do: {left, right}
  end

  defp project([[ax, ay, az], [bx, by, bz]], x, z) do
    dx = bx - ax
    dz = bz - az
    len = dx * dx + dz * dz
    t = if len == 0, do: 0.0, else: max(0.0, min(1.0, ((x - ax) * dx + (z - az) * dz) / len))
    rx = ax + t * dx
    rz = az + t * dz
    {dist2d(x, z, rx, rz), [rx, ay + t * (by - ay), rz]}
  end

  defp build_settlement_landmarks(settlements) do
    Enum.map(settlements, fn s ->
      {tier, min_zoom} =
        case s["tier"] do
          "metropolis" -> {"Region", 0.5}
          "regional_center" -> {"SubRegion", 1.0}
          _ -> {"PointOfInterest", 2.0}
        end

      desc =
        [s["polity_zh"], s["culture_zh"], s["tier"]]
        |> Enum.filter(&(is_binary(&1) and &1 != ""))
        |> Enum.join(" · ")

      %{
        "id" => "sekai_settlement_#{s["id"]}",
        "name" => pick_name(s["name_zh"], s["name_latin"], "聚落 #{s["id"]}"),
        "canonical_pos" => [s["x"] || 0.0, s["surface_y_m"] || 64.0, s["z"] || 0.0],
        "tier" => tier,
        "description" => desc,
        "min_zoom" => min_zoom,
        "max_zoom" => 16.0
      }
    end)
  end

  defp build_pass_landmarks(passes) do
    Enum.map(passes, fn p ->
      %{
        "id" => "sekai_pass_#{p["cell"]}",
        "name" => "山口 #{p["cell"]}",
        "canonical_pos" => [p["x"] || 0.0, p["elevation_m"] || 64.0, p["z"] || 0.0],
        "tier" => "PointOfInterest",
        "description" => "山脉关隘",
        "min_zoom" => 2.0,
        "max_zoom" => 16.0
      }
    end)
  end

  defp build_river_landmarks(rivers) do
    rivers
    |> Enum.flat_map(fn r ->
      pts = r["points"] || []
      name = pick_name(r["name_zh"], r["name_latin"], nil)

      if pts != [] and is_binary(name) do
        [mx, my, mz] = Enum.at(pts, div(length(pts), 2))

        [
          %{
            "id" => "sekai_river_#{r["from_cell"]}_#{r["to_cell"]}",
            "name" => name,
            "canonical_pos" => [mx, my, mz],
            "tier" => "SubRegion",
            "description" => "主干水系（宽 #{round(r["width_m"] || 10)} m）",
            "min_zoom" => 1.0,
            "max_zoom" => 12.0
          }
        ]
      else
        []
      end
    end)
  end

  defp build_bridge_landmarks(bridges) do
    Enum.map(bridges, fn b ->
      name =
        if is_binary(b.river_name_zh) and b.river_name_zh != "",
          do: "#{b.river_name_zh}石桥",
          else: "官道石桥 #{b.road_id}"

      %{
        "id" => b.id,
        "name" => name,
        "canonical_pos" => [b.x, b.deck_y, b.z],
        "tier" => "PointOfInterest",
        "description" => "跨河官道石拱桥",
        "min_zoom" => 3.0,
        "max_zoom" => 16.0
      }
    end)
  end

  defp pick_name(zh, latin, fallback) do
    cond do
      is_binary(zh) and String.trim(zh) != "" -> String.trim(zh)
      is_binary(latin) and String.trim(latin) != "" -> String.trim(latin)
      true -> fallback
    end
  end

  defp dist2d(ax, az, bx, bz) do
    dx = ax - bx
    dz = az - bz
    :math.sqrt(dx * dx + dz * dz)
  end

  defmodule Terrain do
    @moduledoc """
    离线地块共享的真实 L0 读面。缓存只在本次装配进程内存活，按完整 region 坐标解码一次。
    地块整盒替换，交叠盒须继承先前地块已提交到清单的编辑，避免后装地块还原前一座桥。
    """
    alias MmoContracts.Voxel.{Payload, Skins}
    alias MmoContracts.VoxelMaterialCatalog, as: Materials
    alias VoxelRegion.{SekaiAtlas, SekaiStore, SekaiNative, Spatial, ParcelCodec}

    @doc "打开临时基线缓存，作用域结束后删除全部派生文件和解码引用。"
    def with_store(atlas_dir, fun) do
      root =
        Path.join(
          System.tmp_dir!(),
          "sekai-site-" <> Base.url_encode64(:crypto.strong_rand_bytes(12))
        )

      File.mkdir!(root)

      try do
        with {:ok, store} <- SekaiStore.open(root: root, atlas_dir: atlas_dir),
             do: with_cache(store, fun)
      after
        File.rm_rf!(root)
        SekaiAtlas.reset_ram_cache(atlas_dir)
      end
    end

    @doc "只为调用方提供的 SekaiStore 建立本进程的读缓存。"
    def with_cache(store, fun) do
      ref = make_ref()

      try do
        fun.(%{store: store, ref: ref})
      catch
        {:terrain_error, reason} -> {:error, reason}
      after
        for {^ref, _} = key <- Process.get_keys(), do: Process.delete(key)
      end
    end

    defp cached(%{ref: ref}, key, fetch) do
      case Process.get({ref, key}) do
        nil ->
          value = fetch.()
          Process.put({ref, key}, value)
          value

        value ->
          value
      end
    end

    defp region(t, r) do
      cached(t, r, fn ->
        with {:ok, bytes, _} <- SekaiStore.read(t.store, 0, r),
             {:ok, p} <- Payload.decode(bytes) do
          p
        else
          {:error, reason} -> throw({:terrain_error, {:l0_read_failed, r, reason}})
        end
      end)
    end

    @doc "读取指定世界宏格的原始 L0 材质。"
    def material(t, coord) do
      r = Spatial.region_of(coord)
      Payload.material(region(t, r), Payload.local(r, coord))
    end

    # 合成内核的保守高程界仅用于缩短搜索，最终材质与地表判定始终来自 L0。
    defp bounds(t, x, z) do
      {rx, _, rz} = Spatial.region_of({x, 0, z})

      cached(t, {rx, rz}, fn ->
        atlas = t.store.atlas
        side = Spatial.region_size()
        pad = atlas.grid_step_m + 1
        range = fn i -> {i * side - pad, (i + 1) * side + pad} end

        with {:ok, tiles} <- SekaiAtlas.fetch_tiles_for_box(atlas, range.(rx), range.(rz)) do
          SekaiNative.column_bounds(0, {rx, rz}, t.store.config, tiles)
        else
          {:error, reason} -> throw({:terrain_error, reason})
        end
      end)
    end

    @doc "返回裸地最高实心格、水顶及其上植被。坐标以世界米为单位。"
    def surface(t, x, z) do
      {lo, hi, _, _} = bounds(t, x, z)

      Enum.reduce_while(hi..lo//-1, {nil, []}, fn y, {water, cover} = acc ->
        m = material(t, {x, y, z})

        cond do
          m == 0 -> {:cont, acc}
          m == 21 -> {:cont, {water || y, cover}}
          Materials.natural_vegetation?(m) -> {:cont, {water, [{y, m} | cover]}}
          true -> {:halt, {y, water, cover}}
        end
      end)
      |> case do
        {_, _, _} = s -> s
        _ -> throw({:terrain_error, {:missing_bed, x, z}})
      end
    end

    @doc "计算实际写入集的半开三维盒。"
    def box(changes) do
      {x, y, z} = hd(Map.keys(changes))

      Enum.reduce(changes, {{x, y, z}, {x + 1, y + 1, z + 1}}, fn {{a, b, c}, _},
                                                                  {{i, j, k}, {u, v, w}} ->
        {{min(i, a), min(j, b), min(k, c)}, {max(u, a + 1), max(v, b + 1), max(w, c + 1)}}
      end)
    end

    @doc "从同一真实基底构建完整地块；仅作者编辑格使用新材质及规范均匀表皮。"
    def parcel(t, changes, dy, opts \\ []) do
      {{x0, y0, z0}, {x1, y1, z1}} = box = Keyword.get_lazy(opts, :box, fn -> box(changes) end)
      previous = Process.get({t.ref, :edits}, %{})

      cells =
        for x <- x0..(x1 - 1), z <- z0..(z1 - 1), y <- y0..(y1 - 1), into: %{} do
          pos = {x, y, z}
          world = {x, y + dy, z}

          value =
            case Map.get(changes, pos, Map.get(previous, world)) do
              nil ->
                r = Spatial.region_of(world)
                Payload.value(region(t, r), Payload.local(r, world))

              mat ->
                {mat, Skins.uniform(mat)}
            end

          {pos, value}
        end

      %{
        format: 1,
        cv: Keyword.get(opts, :cv, t.store.content_version),
        seq: 0,
        units_per_micro: Keyword.get(opts, :units_per_micro, 4096),
        box: box,
        cells: cells,
        refined: %{},
        macro_owners: %{},
        liquid_units: %{},
        instances: %{},
        attachments: %{},
        attachment_owners: %{},
        property_rows: [],
        definitions: %{}
      }
    end

    @doc "按实际三维区域切分跨区大盒。小盒只导出一份，所有分片共享同一份编译结果。"
    def write(t, changes, dy, dir, name, key, opts \\ []) do
      {{x, y, z}, {a, b, c}} = box(changes)

      parts =
        if (a - x) * (b - y) * (c - z) <= Integer.pow(Spatial.region_size(), 3) do
          [changes]
        else
          changes
          |> Enum.group_by(fn {{i, j, k}, _} -> Spatial.region_of({i, j + dy, k}) end)
          |> Enum.sort()
          |> Enum.map(fn {_, entries} -> Map.new(entries) end)
        end

      entries =
        parts
        |> Enum.with_index(1)
        |> Enum.map(fn {part, i} ->
          suffix = if i == 1, do: "", else: "_#{i}"
          filename = name <> suffix <> ".vxparcel"
          path = Path.join(dir, filename)
          rel = if prefix = opts[:relative_prefix], do: Path.join(prefix, filename), else: path
          p = parcel(t, part, dy, opts)

          case ParcelCodec.write_file(path, p) do
            {:ok, bytes} ->
              {%{"key" => key <> suffix, "path" => rel, "delta_m" => [0, dy, 0]}, bytes, p.box}

            {:error, reason} ->
              throw({:terrain_error, {path, reason}})
          end
        end)

      previous = Process.get({t.ref, :edits}, %{})

      Process.put(
        {t.ref, :edits},
        Enum.reduce(changes, previous, fn {{i, j, k}, m}, acc ->
          Map.put(acc, {i, j + dy, k}, m)
        end)
      )

      entries
    end
  end
end
