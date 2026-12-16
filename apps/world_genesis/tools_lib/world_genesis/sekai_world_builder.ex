defmodule WorldGenesis.SekaiWorldBuilder do
  @moduledoc """
  将 Sekai v1 bundle 离线装配为世界部署目录。以通过同源检查和创世预检后
  原子发布的 build_report.json 为完成标记。调用方独占输出目录，输入保持只读。

  坐标依据 Sekai export_vxatlas.rs 的 export_bundle_city_plans 和
  city_plan_bridge.rs 的 compute_plan_bounds_macro。XZ 已配准，源高程可能使整个
  规划盒高于聚落台地。安装仅平移 Y，地表路网使用真实 L0 计算地面与净空。
  跨区域的路网和长桥按三维区域拆成紧盒，第一份保留原名，后续按排序追加编号。
  无实际编辑的规划保留同源检查，跳过空地块。
  """
  alias MmoContracts.{CityPlan, Weather}
  alias VoxelRegion.SekaiGeography.Terrain
  alias VoxelRegion.{SekaiAtlas, SekaiBridges, SekaiGeography, SekaiProvenance}
  alias VoxelRegion.{ParcelCodec, Spatial}
  alias VoxelRegion.CityPlan.{Author, Compiler}
  alias WorldGenesis.SekaiSkeleton

  @schema "voxim-sekai-world-bundle-v1"
  @weather "weather-climate.json"
  @hierarchy "sovereignty_hierarchy.json"
  @overlay "map_overlay.json"
  @genesis "genesis.json"
  @report "build_report.json"

  @doc """
  装配并返回字符串键报告。支持 :world_pack、:weather_years（默认 20）、
  :prefab_dir、:skip_weather、:skip_cities 和 :skip_bridges。
  """
  @spec build(Path.t(), Path.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def build(raw, out, opts \\ []) do
    started = System.monotonic_time(:millisecond)

    with {:ok, raw, out} <- disjoint_paths(raw, out),
         {:ok, bundle} <- read_bundle(raw),
         artifacts = bundle["artifacts"],
         atlas_dir = Path.join(out, "atlas"),
         genesis_path = Path.join(out, @genesis),
         :ok <- File.mkdir_p(out),
         :ok <- clean(out),
         {:ok, atlas} <- pack(raw, atlas_dir),
         :ok <- SekaiProvenance.verify_world_bundle(atlas, bundle),
         {:ok, weather} <- weather(raw, out, artifacts["site_climatology"], atlas, opts),
         {:ok, hierarchy} <- hierarchy(raw, out, artifacts["sovereignty_hierarchy"]),
         {:ok, cities, bridges} <- parcels(raw, out, atlas_dir, artifacts["city_plans"], opts),
         {:ok, overlay} <-
           SekaiGeography.export_voxim_map_overlay_file(atlas_dir, Path.join(out, @overlay),
             include_bridges: !opts[:skip_bridges],
             crossings: bridges.crossings
           ),
         city_parts = Enum.flat_map(cities, & &1.entries),
         parcels = Enum.map(city_parts, &elem(&1, 0)) ++ bridges.parcels,
         {:ok, genesis} <-
           SekaiSkeleton.generate_file(atlas_dir, genesis_path,
             world_pack: Keyword.get(opts, :world_pack, atlas.atlas_id),
             sovereignty_hierarchy_file: hierarchy,
             parcels: parcels
           ),
         :ok <-
           SekaiProvenance.verify_bundle(atlas_dir,
             weather_path: weather && Path.join(out, @weather),
             sovereignty_path: hierarchy && Path.join(out, hierarchy),
             city_plan_paths: Enum.map(cities, & &1.source),
             genesis_source: genesis["sekai_source"]
           ),
         {:ok, summary} <- WorldGenesis.preflight(genesis_path, sekai_atlas_dir: atlas_dir) do
      report = %{
        "atlas_id" => atlas.atlas_id,
        "source_fingerprint_hex" => genesis["sekai_source"]["source_fingerprint_hex"],
        "world_pack" => summary.world_pack,
        "artifacts" => %{
          "atlas" => "atlas",
          "weather" => weather && @weather,
          "sovereignty_hierarchy" => hierarchy,
          "map_overlay" => @overlay,
          "genesis" => @genesis,
          "parcels" => Enum.map(parcels, & &1["path"])
        },
        "weather_k" => weather && weather.k,
        "weather_years" => weather && weather.calibration_years,
        "city_count" => Enum.count(cities, &(&1.entries != [])),
        "city_bytes" => Map.new(city_parts, fn {p, bytes, _} -> {p["path"], bytes} end),
        "city_boxes" =>
          Map.new(city_parts, fn {p, _, {lo, hi}} ->
            {p["path"], [Tuple.to_list(lo), Tuple.to_list(hi)]}
          end),
        "bridge_count" => length(bridges.crossings),
        "skipped_bridges" =>
          Enum.map(bridges.skipped, fn skip ->
            %{"id" => skip.id, "reason" => Atom.to_string(skip.reason)}
          end),
        "bridges" =>
          Enum.map(bridges.crossings, fn c ->
            %{
              "id" => c.id,
              "span_m" => c.span_m,
              "exit_steps_m" => c.exit_steps_m,
              "left_bank_y" => c.left_bank_y,
              "right_bank_y" => c.right_bank_y,
              "deck" => [round(c.x), c.deck_y, round(c.z)]
            }
          end),
        "landmark_count" => length(overlay["landmarks"]),
        "sovereignty_zones" => summary.sovereignty_zones,
        "preflight" => "ok",
        "elapsed_ms" => System.monotonic_time(:millisecond) - started
      }

      atomic_write(Path.join(out, @report), Jason.encode!(report, pretty: true))
      {:ok, report}
    end
  rescue
    e in [
      File.Error,
      File.CopyError,
      Jason.DecodeError,
      ArgumentError,
      MatchError,
      KeyError,
      BadMapError,
      FunctionClauseError
    ] ->
      {:error, Exception.message(e)}
  end

  # pack_raw_export 的并发瓦片任务通过链接传播失败。按 Task.Supervisor.async_nolink
  # 的退出契约隔离此边界，避免坏瓦片终止装配调用方。
  defp pack(raw, atlas_dir) do
    {:ok, supervisor} = Task.Supervisor.start_link()

    try do
      task =
        Task.Supervisor.async_nolink(supervisor, SekaiAtlas, :pack_raw_export, [
          raw,
          atlas_dir,
          []
        ])

      case Task.yield(task, :infinity) do
        {:ok, result} -> result
        {:exit, reason} -> {:error, {:atlas_pack, reason}}
      end
    after
      Supervisor.stop(supervisor)
    end
  end

  defp read_bundle(raw) do
    path = Path.join(raw, "world_bundle.json")

    with {:ok, bytes} <- File.read(path),
         {:ok, bundle} <- Jason.decode(bytes) do
      case bundle do
        %{"schema" => @schema, "artifacts" => artifacts} when is_map(artifacts) ->
          {:ok, bundle}

        %{"schema" => @schema} ->
          {:error, :invalid_bundle_artifacts}

        %{"schema" => schema} ->
          {:error, {:invalid_bundle_schema, schema}}

        _ ->
          {:error, :invalid_world_bundle}
      end
    else
      {:error, reason} -> {:error, {path, reason}}
    end
  end

  # Linux realpath -P 在处理 .. 前展开链接，-m 允许尚未创建的输出尾段。
  # 两侧逐级比较设备号和 inode，也覆盖目录别名指向输入子树的情况。
  defp disjoint_paths(raw, out) do
    case System.cmd("realpath", ["-Pmz", "--", raw, out], stderr_to_stdout: true) do
      {paths, 0} ->
        [source, target, ""] = String.split(paths, <<0>>)

        with {:ok, raw_id} <- identity(source),
             {:ok, out_id} <- identity(target),
             :ok <- outside(target, raw_id),
             :ok <- outside(source, out_id) do
          {:ok, source, target}
        end

      {message, _} ->
        {:error, {:realpath_failed, message}}
    end
  end

  defp identity(path) do
    case File.stat(path) do
      {:ok, stat} -> {:ok, {stat.major_device, stat.inode}}
      {:error, :enoent} -> {:ok, nil}
      {:error, reason} -> {:error, {path, reason}}
    end
  end

  defp outside(_, nil), do: :ok

  defp outside(path, id) do
    case identity(path) do
      {:ok, ^id} -> {:error, :output_overlaps_input}
      {:ok, _} when path == "/" -> :ok
      {:ok, _} -> outside(Path.dirname(path), id)
      error -> error
    end
  end

  # 只清理装配器拥有的固定输出，保留同目录其他文件。
  defp clean(out) do
    for name <- [@report, "atlas", "parcels", @weather, @hierarchy, @overlay, @genesis] do
      File.rm_rf!(Path.join(out, name))
    end

    :ok
  end

  defp source(raw, file) when is_binary(file) and file != "" do
    case Path.safe_relative(file, raw) do
      {:ok, path} -> {:ok, Path.join(raw, path)}
      :error -> {:error, {:invalid_artifact_path, file}}
    end
  end

  defp source(_, file), do: {:error, {:invalid_artifact_path, file}}

  defp weather(raw, out, file, atlas, opts) do
    if opts[:skip_weather] || file in [nil, ""] do
      {:ok, nil}
    else
      with {:ok, path} <- source(raw, file),
           {:ok, raw_json} <- File.read(path),
           {:ok, export} <- Jason.decode(raw_json),
           ref = get_in(export, ["region", "elevation_m", "mean"]),
           {:ok, height} <- SekaiProvenance.weather_height(atlas, ref),
           {:ok, cfg, report} <-
             Weather.Calibration.build_from_file(path,
               world_reference_y_m: height.world_reference_y_m,
               vertical_scale: height.vertical_scale,
               years: Keyword.get(opts, :weather_years, 20)
             ),
           {:ok, json} <- Weather.to_json(cfg) do
        atomic_write(Path.join(out, @weather), json)
        {:ok, report}
      end
    end
  end

  defp hierarchy(_, _, file) when file in [nil, ""], do: {:ok, nil}

  defp hierarchy(raw, out, file) do
    with {:ok, path} <- source(raw, file) do
      File.cp!(path, Path.join(out, @hierarchy))
      {:ok, @hierarchy}
    end
  end

  defp parcels(raw, out, atlas_dir, entries, opts) do
    Terrain.with_store(atlas_dir, fn t ->
      with {:ok, cities} <- cities(raw, out, t, entries, opts),
           {:ok, bridges} <- bridges(atlas_dir, out, t, opts) do
        {:ok, cities, bridges}
      end
    end)
  end

  defp cities(raw, out, t, entries, opts) do
    cond do
      opts[:skip_cities] || entries in [nil, []] ->
        {:ok, []}

      not is_list(entries) ->
        {:error, :invalid_city_plans}

      true ->
        Enum.reduce_while(entries, {:ok, []}, fn entry, {:ok, acc} ->
          case city(raw, out, entry, t, opts[:prefab_dir]) do
            {:ok, city} -> {:cont, {:ok, [city | acc]}}
            {:error, reason} -> {:halt, {:error, {:city_plan, entry, reason}}}
          end
        end)
        |> case do
          {:ok, list} -> {:ok, Enum.reverse(list)}
          error -> error
        end
    end
  end

  defp city(raw, out, %{"file" => file, "settlement_id" => id} = entry, t, prefab_dir)
       when is_integer(id) and id >= 0 do
    with {:ok, path} <- source(raw, file),
         {:ok, bytes} <- File.read(path),
         {:ok, plan} <- CityPlan.from_json(bytes),
         %{target_frame: "world", sekai_settlement_id: ^id, origin_macro: {_, y, _} = origin} <-
           plan.geo_anchor,
         true <- Map.get(entry, "origin_macro", Tuple.to_list(origin)) == Tuple.to_list(origin),
         {{_, lo, _}, {_, hi, _}} = plan.bounds_macro_xyz,
         # Sekai 的 y 为首个空气格。仅当源高程使整个盒脱离台地时平移一次。
         dy = y - 1 - min(max(y - 1, lo), hi - 1),
         # Sekai 源文件按要素类型导出，桥可能排在普通道路之前。编译器按输入顺序覆盖，
         # 先铺地面道路，再由桥面决定交叠处的最终净空，组内保留原顺序。
         plan =
           update_in(
             plan.networks.road_edges,
             &Enum.sort_by(&1, fn edge -> edge.kind == "bridge" end)
           ),
         {:ok, entries} <- export_city(plan, t, dy, Path.join(out, "parcels"), id, prefab_dir) do
      {:ok, %{source: path, entries: entries}}
    else
      {:error, _} = error -> error
      _ -> {:error, :city_anchor_mismatch}
    end
  end

  defp city(_, _, _, _, _), do: {:error, :invalid_city_entry}

  # 纯路网没有建筑实例闭包。按折线各段包围盒收集可能被编译器读取的地表与植被，
  # 用 Compiler 的增量切点入口完成裸地识别。全部路段共用一次编译，最终只分割输出。
  defp export_city(%{placements: [], earthworks: []} = plan, t, dy, dir, id, _) do
    {{x0, y0, z0}, {x1, y1, z1}} = plan.bounds_macro_xyz
    net = plan.networks

    lines =
      Enum.map(net.road_edges, &{&1.control_points, &1.width_m / 2}) ++
        Enum.map(net.linear_chains, fn c ->
          {if(c.closed, do: c.points ++ [hd(c.points)], else: c.points), 2}
        end)

    columns =
      for {points, width} <- lines,
          [{a, b}, {c, d}] <- Enum.chunk_every(points, 2, 1, :discard),
          pad = ceil(width) + 3,
          x <- max(x0, floor(min(a, c)) - pad)..min(x1 - 1, ceil(max(a, c)) + pad)//1,
          z <- max(z0, floor(min(b, d)) - pad)..min(z1 - 1, ceil(max(b, d)) + pad)//1,
          into: MapSet.new(),
          do: {x, z}

    # 编译器用原格过滤无变化的写入。桥面可能低于沿途山坡，不能省略地下格，
    # 否则清空覆土会被当成“空气改空气”。按完整列增量装入，避免物化全城体积。
    tops =
      Enum.map(columns, fn {x, z} ->
        {ground, water, cover} = Terrain.surface(t, x, z)
        surface = water || ground
        top = Enum.reduce(cover, surface, fn {y, _}, h -> max(y, h) end)
        {x, z, surface - dy, top - dy}
      end)

    {lo, hi} =
      Enum.reduce(tops, {y0, y1}, fn {_, _, ground, top}, {lo, hi} ->
        {min(lo, ground), max(hi, top + Spatial.chunk_size())}
      end)

    box = {{x0, lo, z0}, {x1, hi, z1}}

    empty = %{
      box: box,
      cells: %{},
      surface_y: %{},
      raw_top_y: %{},
      wild_trunk_columns: MapSet.new(),
      occupied_macros: MapSet.new(),
      seq: 0
    }

    site =
      tops
      |> Stream.chunk_every(Spatial.region_size())
      |> Enum.reduce(empty, fn batch, site ->
        values =
          for {x, z, _, top} <- batch,
              y <- lo..top,
              do: {{x, y, z}, Terrain.material(t, {x, y + dy, z})}

        Compiler.patch_site_cells(site, values)
      end)

    # world_surface 的桥头跟随真实地面，避免把离开台地的桥面固定在源城图的海拔上。
    nodes =
      Enum.map(net.nodes, fn n ->
        if n.kind == "bridgehead" and plan.geo_anchor.elevation_datum == "world_surface" do
          %{n | y_override: nil}
        else
          n
        end
      end)

    plan = %{plan | bounds_macro_xyz: box, networks: %{net | nodes: nodes}}

    with {:ok, compiled} <- Compiler.compile(plan, site, %{}) do
      changes = Map.new(compiled.edits)

      {:ok,
       if(map_size(changes) == 0,
         do: [],
         else:
           Terrain.write(t, changes, dy, dir, "city_#{id}", "sekai_city_#{id}",
             relative_prefix: "parcels"
           )
       )}
    end
  end

  # 土方和预制体依赖完整体积、液体与实例树。让唯一作者入口在真实 VXPL 切点上编译一次，
  # 只裁掉导出后未变化的边缘，不切分跨格实例。
  defp export_city(plan, t, dy, dir, id, prefab_dir) do
    file = "city_#{id}.vxparcel"
    path = Path.join(dir, file)
    site_path = Path.join(t.store.root, "site.vxparcel")
    site = Terrain.parcel(t, %{}, dy, box: plan.bounds_macro_xyz)

    with {:ok, _} <- ParcelCodec.write_file(site_path, site),
         {:ok, _} <-
           Author.export_offline(plan, site, %{
             out: path,
             prefab_dir: prefab_dir,
             site_vxpl: site_path
           }),
         {:ok, p} <- ParcelCodec.read_file(path) do
      edited =
        Map.reject(p.cells, fn {coord, value} ->
          site.cells[coord] == value and
            not (Map.has_key?(p.refined, coord) or Map.has_key?(p.macro_owners, coord) or
                   Map.has_key?(p.liquid_units, coord))
        end)

      if map_size(edited) == 0 do
        File.rm!(path)
        {:ok, []}
      else
        box = Terrain.box(edited)

        trimmed =
          Map.filter(p.cells, fn {coord, _} -> VoxelRegion.CollisionSource.in_box?(coord, box) end)

        with {:ok, bytes} <- ParcelCodec.write_file(path, %{p | box: box, cells: trimmed}) do
          ref = %{
            "key" => "sekai_city_#{id}",
            "path" => "parcels/" <> file,
            "delta_m" => [0, dy, 0]
          }

          {:ok, [{ref, bytes, box}]}
        end
      end
    end
  end

  defp bridges(atlas_dir, out, t, opts) do
    if opts[:skip_bridges] do
      {:ok, %{parcels: [], crossings: [], skipped: []}}
    else
      SekaiBridges.generate_bridge_parcels(atlas_dir, Path.join(out, "parcels"),
        relative_prefix: "parcels",
        terrain: t
      )
    end
  end

  defp atomic_write(path, bytes) do
    tmp = path <> ".tmp"

    try do
      File.write!(tmp, bytes)
      File.rename!(tmp, path)
    after
      File.rm(tmp)
    end
  end
end
