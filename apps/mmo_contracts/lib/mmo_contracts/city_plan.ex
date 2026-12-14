defmodule MmoContracts.CityPlan do
  @moduledoc """
  分类：全局系统功能（城市总规 `CityPlan` v1 跨三仓统一契约，单一事实源）。

  决策稿：`docs/10-active/cross-cutting/2026-12-10-city-planner-architecture-design.md` §5。
  纯声明式五层 JSON 文档契约，不存任何原始体素，也不构成第二份世界真值：

  - 所有落盘坐标、标高、朝向与 `anchor_micro` 均已处于 `geo_anchor.target_frame`（导入时一次配准）；
  - 桥梁作为连接两个 `bridgehead` 节点的独立 `road_edges`（`kind == "bridge"`）显式表达；
  - 墙链门洞通过 `gate_openings[].node_id` 显式引用 `nodes[]` 中的 `gate` 节点；
  - 坊区与地块只表达规划语义，不自动投影为 `Protection`；
  - 本模块在信任边界执行单次完整校验并构造类型化合法状态，供服务端编译器、出口 A 与出口 B 共用。
  """

  alias MmoContracts.CityPlan.GeoAnchor

  @schema_version 1
  @hex64_regex ~r/\A[0-9a-f]{64}\z/

  @valid_earthwork_kinds ["terrace_pad", "channel_basin"]
  @valid_edge_modes ["retaining_wall", "natural_slope", "buttress"]
  @valid_node_kinds ["junction", "gate", "bridgehead", "plaza_entry"]
  @valid_road_kinds [
    "major_arterial",
    "citadel_approach",
    "secondary_inner",
    "secondary_suburb",
    "bridge"
  ]
  @valid_chain_kinds ["wall", "quay", "pier", "props_line"]
  @valid_zones [
    "merchant",
    "craftsmen",
    "patriciate",
    "administration",
    "military",
    "slum",
    "dockside",
    "suburb",
    "farmstead",
    "nomad_tent",
    "plaza",
    "citadel",
    "temple",
    "park"
  ]

  @enforce_keys [
    :schema_version,
    :plan_id,
    :display_name,
    :geo_anchor,
    :bounds_macro_xyz,
    :phases,
    :earthworks,
    :networks,
    :districts,
    :lots,
    :massings,
    :placements
  ]
  defstruct [
    :schema_version,
    :plan_id,
    :display_name,
    :geo_anchor,
    :bounds_macro_xyz,
    phases: [],
    earthworks: [],
    networks: %{nodes: [], road_edges: [], linear_chains: []},
    districts: [],
    lots: [],
    massings: [],
    placements: []
  ]

  @type box3i :: {{integer(), integer(), integer()}, {integer(), integer(), integer()}}
  @type t :: %__MODULE__{
          schema_version: 1,
          plan_id: String.t(),
          display_name: String.t(),
          geo_anchor: GeoAnchor.t(),
          bounds_macro_xyz: box3i(),
          phases: [map()],
          earthworks: [map()],
          networks: %{nodes: [map()], road_edges: [map()], linear_chains: [map()]},
          districts: [map()],
          lots: [map()],
          massings: [map()],
          placements: [map()]
        }

  @doc "信任边界单次校验并构造合法 `CityPlan` v1。"
  @spec new(map()) :: {:ok, t()} | {:error, term()}
  def new(attrs) when is_map(attrs) do
    ver = fetch(attrs, :schema_version)
    plan_id = fetch(attrs, :plan_id)
    display_name = fetch(attrs, :display_name)
    raw_anchor = fetch(attrs, :geo_anchor)
    raw_bounds = fetch(attrs, :bounds_macro_xyz)
    raw_phases = fetch(attrs, :phases, [])
    raw_earthworks = fetch(attrs, :earthworks, [])
    raw_networks = fetch(attrs, :networks, %{})
    raw_districts = fetch(attrs, :districts, [])
    raw_lots = fetch(attrs, :lots, [])
    raw_massings = fetch(attrs, :massings, [])
    raw_placements = fetch(attrs, :placements, [])

    with :ok <- if(ver == @schema_version, do: :ok, else: {:error, :unsupported_schema_version}),
         :ok <- validate_non_empty_string(plan_id, :invalid_plan_id),
         :ok <- validate_non_empty_string(display_name, :invalid_display_name),
         {:ok, anchor} <- parse_anchor(raw_anchor),
         {:ok, bounds} <- parse_box3i(raw_bounds, :invalid_bounds_macro_xyz),
         {:ok, phases, phase_ids} <- parse_phases(raw_phases),
         {:ok, earthworks} <- parse_earthworks(raw_earthworks, phase_ids),
         {:ok, networks} <- parse_networks(raw_networks, phase_ids),
         {:ok, districts, district_ids} <- parse_districts(raw_districts),
         {:ok, lots, lot_ids} <- parse_lots(raw_lots, district_ids, phase_ids),
         {:ok, massings} <- parse_massings(raw_massings, lot_ids, phase_ids),
         {:ok, placements} <- parse_placements(raw_placements, lot_ids, phase_ids) do
      {:ok,
       %__MODULE__{
         schema_version: @schema_version,
         plan_id: plan_id,
         display_name: display_name,
         geo_anchor: anchor,
         bounds_macro_xyz: bounds,
         phases: phases,
         earthworks: earthworks,
         networks: networks,
         districts: districts,
         lots: lots,
         massings: massings,
         placements: placements
       }}
    end
  end

  def new(_), do: {:error, :invalid_city_plan}

  @doc "从 JSON 字符串解码并执行单次校验。"
  @spec from_json(String.t()) :: {:ok, t()} | {:error, term()}
  def from_json(json) when is_binary(json) do
    with {:ok, raw} <- Jason.decode(json) do
      new(raw)
    end
  end

  @doc "编码为标准 `CityPlan` v1 JSON 字符串。"
  @spec to_json(t()) :: {:ok, String.t()} | {:error, term()}
  def to_json(%__MODULE__{} = plan) do
    Jason.encode(to_map(plan))
  end

  @doc "转为与跨仓 JSON 契约逐字段对齐的 map。"
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = plan) do
    %{
      "schema_version" => plan.schema_version,
      "plan_id" => plan.plan_id,
      "display_name" => plan.display_name,
      "geo_anchor" => GeoAnchor.to_map(plan.geo_anchor),
      "bounds_macro_xyz" => box3i_to_list(plan.bounds_macro_xyz),
      "phases" =>
        Enum.map(plan.phases, fn p ->
          %{"id" => p.id, "label" => p.label, "order" => p.order}
        end),
      "earthworks" => Enum.map(plan.earthworks, &earthwork_to_map/1),
      "networks" => %{
        "nodes" =>
          Enum.map(plan.networks.nodes, fn n ->
            {x, z} = n.pos_xz

            %{
              "id" => n.id,
              "pos_xz" => [x, z],
              "y_override" => n.y_override,
              "kind" => n.kind,
              "label_zh" => n.label_zh
            }
          end),
        "road_edges" =>
          Enum.map(plan.networks.road_edges, fn r ->
            %{
              "id" => r.id,
              "from_node_id" => r.from_node_id,
              "to_node_id" => r.to_node_id,
              "control_points" => Enum.map(r.control_points, fn {x, z} -> [x, z] end),
              "kind" => r.kind,
              "width_m" => r.width_m,
              "paving_material" => r.paving_material,
              "stair_slope_deg" => r.stair_slope_deg,
              "bridge_prefab_id" => r.bridge_prefab_id,
              "phase_id" => r.phase_id,
              "entry_label" => r.entry_label
            }
          end),
        "linear_chains" =>
          Enum.map(plan.networks.linear_chains, fn c ->
            %{
              "id" => c.id,
              "kind" => c.kind,
              "points" => Enum.map(c.points, fn {x, z} -> [x, z] end),
              "closed" => c.closed,
              "waterfront_flags" => c.waterfront_flags,
              "segment_prefab_id" => c.segment_prefab_id,
              "corner_prefab_id" => c.corner_prefab_id,
              "tower_prefab_id" => c.tower_prefab_id,
              "spacing_m" => c.spacing_m,
              "gate_openings" =>
                Enum.map(c.gate_openings, fn g ->
                  %{
                    "node_id" => g.node_id,
                    "segment_index" => g.segment_index,
                    "width_m" => g.width_m,
                    "gate_prefab_id" => g.gate_prefab_id
                  }
                end),
              "phase_id" => c.phase_id
            }
          end)
      },
      "districts" =>
        Enum.map(plan.districts, fn d ->
          {ax, az} = d.anchor_xz

          %{
            "id" => d.id,
            "name_zh" => d.name_zh,
            "zone" => d.zone,
            "polygons_xz" =>
              Enum.map(d.polygons_xz, fn poly -> Enum.map(poly, fn {x, z} -> [x, z] end) end),
            "anchor_xz" => [ax, az],
            "is_inner" => d.is_inner
          }
        end),
      "lots" =>
        Enum.map(plan.lots, fn l ->
          %{
            "id" => l.id,
            "district_id" => l.district_id,
            "footprint_xz" => Enum.map(l.footprint_xz, fn {x, z} -> [x, z] end),
            "front_dir" => l.front_dir,
            "max_height_m" => l.max_height_m,
            "phase_id" => l.phase_id
          }
        end),
      "massings" =>
        Enum.map(plan.massings, fn m ->
          %{
            "id" => m.id,
            "lot_id" => m.lot_id,
            "bounds_macro_xyz" => box3i_to_list(m.bounds_macro_xyz),
            "orientation_4" => m.orientation_4,
            "label_zh" => m.label_zh,
            "phase_id" => m.phase_id
          }
        end),
      "placements" =>
        Enum.map(plan.placements, fn pl ->
          {mx, my, mz} = pl.anchor_micro

          %{
            "id" => pl.id,
            "lot_id" => pl.lot_id,
            "prefab_id" => pl.prefab_id,
            "anchor_micro" => [mx, my, mz],
            "orientation_24" => pl.orientation_24,
            "plinth_policy" => plinth_to_map(pl.plinth_policy),
            "required" => pl.required,
            "phase_id" => pl.phase_id
          }
        end)
    }
  end

  # ---- 各层解析与校验 ----

  defp parse_anchor(%GeoAnchor{} = a), do: {:ok, a}
  defp parse_anchor(map) when is_map(map), do: GeoAnchor.new(map)
  defp parse_anchor(_), do: {:error, :invalid_geo_anchor}

  defp parse_phases(list) when is_list(list) and list != [] do
    Enum.reduce_while(list, {:ok, [], MapSet.new()}, fn item, {:ok, acc, ids} ->
      id = is_map(item) && fetch(item, :id)
      label = is_map(item) && fetch(item, :label)
      order = is_map(item) && fetch(item, :order)

      cond do
        not (is_binary(id) and byte_size(id) > 0) ->
          {:halt, {:error, :invalid_phase_id}}

        MapSet.member?(ids, id) ->
          {:halt, {:error, {:duplicate_phase_id, id}}}

        not (is_binary(label) and byte_size(label) > 0) ->
          {:halt, {:error, :invalid_phase_label}}

        not (is_integer(order) and order > 0) ->
          {:halt, {:error, :invalid_phase_order}}

        true ->
          {:cont, {:ok, [%{id: id, label: label, order: order} | acc], MapSet.put(ids, id)}}
      end
    end)
    |> case do
      {:ok, acc, ids} -> {:ok, Enum.reverse(acc), ids}
      err -> err
    end
  end

  defp parse_phases(_), do: {:error, :invalid_phases}

  defp parse_earthworks(list, phase_ids) when is_list(list) do
    parse_unique_items(list, :duplicate_earthwork_id, fn item ->
      id = fetch(item, :id)
      kind = fetch(item, :kind)
      phase_id = fetch(item, :phase_id)

      with :ok <- validate_non_empty_string(id, :invalid_earthwork_id),
           :ok <- check_phase(phase_id, phase_ids),
           :ok <- validate_in(kind, @valid_earthwork_kinds, :invalid_earthwork_kind) do
        case kind do
          "terrace_pad" ->
            with {:ok, poly} <- parse_polygon_xz(fetch(item, :polygon_xz), :invalid_polygon_xz),
                 :ok <- validate_int(fetch(item, :target_y), :invalid_target_y),
                 :ok <- validate_pos_int(fetch(item, :surface_material), :invalid_material),
                 :ok <- validate_pos_int(fetch(item, :fill_material), :invalid_material),
                 :ok <-
                   validate_in(fetch(item, :edge_mode), @valid_edge_modes, :invalid_edge_mode) do
              {:ok,
               %{
                 id: id,
                 kind: kind,
                 phase_id: phase_id,
                 polygon_xz: poly,
                 target_y: fetch(item, :target_y),
                 surface_material: fetch(item, :surface_material),
                 fill_material: fetch(item, :fill_material),
                 edge_mode: fetch(item, :edge_mode)
               }}
            end

          "channel_basin" ->
            with {:ok, pts} <- parse_polyline_xz(fetch(item, :points_xz), :invalid_points_xz),
                 :ok <- validate_pos_number(fetch(item, :width_m), :invalid_width_m),
                 :ok <- validate_int(fetch(item, :bed_y), :invalid_bed_y),
                 :ok <- validate_int(fetch(item, :water_y), :invalid_water_y),
                 true <-
                   fetch(item, :water_y) >= fetch(item, :bed_y) ||
                     {:error, :invalid_water_below_bed},
                 :ok <- validate_pos_int(fetch(item, :bank_material), :invalid_material) do
              {:ok,
               %{
                 id: id,
                 kind: kind,
                 phase_id: phase_id,
                 points_xz: pts,
                 width_m: fetch(item, :width_m) * 1.0,
                 bed_y: fetch(item, :bed_y),
                 water_y: fetch(item, :water_y),
                 bank_material: fetch(item, :bank_material)
               }}
            end
        end
      end
    end)
  end

  defp parse_earthworks(_, _), do: {:error, :invalid_earthworks}

  defp parse_networks(net, phase_ids) when is_map(net) do
    raw_nodes = fetch(net, :nodes, [])
    raw_roads = fetch(net, :road_edges, [])
    raw_chains = fetch(net, :linear_chains, [])

    with {:ok, nodes} <- parse_nodes(raw_nodes),
         nodes_by_id = Map.new(nodes, &{&1.id, &1}),
         {:ok, roads} <- parse_road_edges(raw_roads, nodes_by_id, phase_ids),
         {:ok, chains} <- parse_linear_chains(raw_chains, nodes_by_id, phase_ids) do
      {:ok, %{nodes: nodes, road_edges: roads, linear_chains: chains}}
    end
  end

  defp parse_networks(_, _), do: {:error, :invalid_networks}

  defp parse_nodes(list) when is_list(list) do
    parse_unique_items(list, :duplicate_node_id, fn item ->
      id = fetch(item, :id)
      kind = fetch(item, :kind)
      y_override = fetch(item, :y_override)
      label = fetch(item, :label_zh)

      with :ok <- validate_non_empty_string(id, :invalid_node_id),
           {:ok, pos} <- parse_float2(fetch(item, :pos_xz), :invalid_pos_xz),
           :ok <- validate_optional_int(y_override, :invalid_y_override),
           :ok <- validate_in(kind, @valid_node_kinds, :invalid_node_kind),
           :ok <- validate_optional_string(label, :invalid_label_zh) do
        {:ok, %{id: id, pos_xz: pos, y_override: y_override, kind: kind, label_zh: label}}
      end
    end)
  end

  defp parse_nodes(_), do: {:error, :invalid_nodes}

  defp parse_road_edges(list, nodes_by_id, phase_ids) when is_list(list) do
    parse_unique_items(list, :duplicate_road_edge_id, fn item ->
      id = fetch(item, :id)
      from_id = fetch(item, :from_node_id)
      to_id = fetch(item, :to_node_id)
      kind = fetch(item, :kind)
      phase_id = fetch(item, :phase_id)
      bridge_prefab = fetch(item, :bridge_prefab_id)
      entry_label = fetch(item, :entry_label)

      with :ok <- validate_non_empty_string(id, :invalid_road_edge_id),
           {:ok, from_node} <- lookup_node(nodes_by_id, from_id),
           {:ok, to_node} <- lookup_node(nodes_by_id, to_id),
           :ok <- validate_in(kind, @valid_road_kinds, :invalid_road_kind),
           :ok <- check_bridge_endpoints(id, kind, from_node, to_node),
           {:ok, pts} <-
             parse_polyline_xz(fetch(item, :control_points), :invalid_control_points),
           :ok <- validate_pos_number(fetch(item, :width_m), :invalid_width_m),
           :ok <- validate_pos_int(fetch(item, :paving_material), :invalid_material),
           :ok <- validate_pos_number(fetch(item, :stair_slope_deg), :invalid_stair_slope_deg),
           :ok <- validate_optional_hex64(bridge_prefab, :invalid_prefab_id),
           :ok <- check_phase(phase_id, phase_ids),
           :ok <- validate_optional_string(entry_label, :invalid_entry_label) do
        {:ok,
         %{
           id: id,
           from_node_id: from_id,
           to_node_id: to_id,
           control_points: pts,
           kind: kind,
           width_m: fetch(item, :width_m) * 1.0,
           paving_material: fetch(item, :paving_material),
           stair_slope_deg: fetch(item, :stair_slope_deg) * 1.0,
           bridge_prefab_id: bridge_prefab,
           phase_id: phase_id,
           entry_label: entry_label
         }}
      end
    end)
  end

  defp parse_road_edges(_, _, _), do: {:error, :invalid_road_edges}

  defp check_bridge_endpoints(edge_id, "bridge", from_node, to_node) do
    cond do
      from_node.kind != "bridgehead" ->
        {:error, {:bridge_requires_bridgehead, edge_id, from_node.id}}

      to_node.kind != "bridgehead" ->
        {:error, {:bridge_requires_bridgehead, edge_id, to_node.id}}

      true ->
        :ok
    end
  end

  defp check_bridge_endpoints(_, _, _, _), do: :ok

  defp parse_linear_chains(list, nodes_by_id, phase_ids) when is_list(list) do
    parse_unique_items(list, :duplicate_linear_chain_id, fn item ->
      id = fetch(item, :id)
      kind = fetch(item, :kind)
      closed = fetch(item, :closed)
      wf_flags = fetch(item, :waterfront_flags, [])
      phase_id = fetch(item, :phase_id)

      with :ok <- validate_non_empty_string(id, :invalid_linear_chain_id),
           :ok <- validate_in(kind, @valid_chain_kinds, :invalid_chain_kind),
           {:ok, pts} <- parse_polyline_xz(fetch(item, :points), :invalid_chain_points),
           :ok <- if(is_boolean(closed), do: :ok, else: {:error, :invalid_closed}),
           seg_count = if(closed, do: length(pts), else: length(pts) - 1),
           :ok <- validate_waterfront_flags(wf_flags, seg_count),
           :ok <- validate_optional_hex64(fetch(item, :segment_prefab_id), :invalid_prefab_id),
           :ok <- validate_optional_hex64(fetch(item, :corner_prefab_id), :invalid_prefab_id),
           :ok <- validate_optional_hex64(fetch(item, :tower_prefab_id), :invalid_prefab_id),
           :ok <- validate_pos_number(fetch(item, :spacing_m), :invalid_spacing_m),
           {:ok, openings} <-
             parse_gate_openings(
               id,
               fetch(item, :gate_openings, []),
               nodes_by_id,
               seg_count
             ),
           :ok <- check_phase(phase_id, phase_ids) do
        {:ok,
         %{
           id: id,
           kind: kind,
           points: pts,
           closed: closed,
           waterfront_flags: wf_flags,
           segment_prefab_id: fetch(item, :segment_prefab_id),
           corner_prefab_id: fetch(item, :corner_prefab_id),
           tower_prefab_id: fetch(item, :tower_prefab_id),
           spacing_m: fetch(item, :spacing_m) * 1.0,
           gate_openings: openings,
           phase_id: phase_id
         }}
      end
    end)
  end

  defp parse_linear_chains(_, _, _), do: {:error, :invalid_linear_chains}

  defp validate_waterfront_flags([], _seg_count), do: :ok

  defp validate_waterfront_flags(flags, seg_count) when is_list(flags) do
    if length(flags) == seg_count and Enum.all?(flags, &is_boolean/1),
      do: :ok,
      else: {:error, :invalid_waterfront_flags}
  end

  defp validate_waterfront_flags(_, _), do: {:error, :invalid_waterfront_flags}

  defp parse_gate_openings(chain_id, list, nodes_by_id, seg_count) when is_list(list) do
    Enum.reduce_while(list, {:ok, []}, fn item, {:ok, acc} ->
      node_id = is_map(item) && fetch(item, :node_id)
      seg_idx = is_map(item) && fetch(item, :segment_index)
      width_m = is_map(item) && fetch(item, :width_m)
      prefab_id = is_map(item) && fetch(item, :gate_prefab_id)

      with {:ok, node} <- lookup_node(nodes_by_id, node_id),
           :ok <-
             if(node.kind == "gate",
               do: :ok,
               else: {:error, {:gate_opening_requires_gate_node, chain_id, node_id}}
             ),
           :ok <-
             if(is_integer(seg_idx) and seg_idx >= 0 and seg_idx < seg_count,
               do: :ok,
               else: {:error, :invalid_segment_index}
             ),
           :ok <- validate_pos_number(width_m, :invalid_width_m),
           :ok <- validate_optional_hex64(prefab_id, :invalid_prefab_id) do
        entry = %{
          node_id: node_id,
          segment_index: seg_idx,
          width_m: width_m * 1.0,
          gate_prefab_id: prefab_id
        }

        {:cont, {:ok, [entry | acc]}}
      else
        err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      err -> err
    end
  end

  defp parse_gate_openings(_, _, _, _), do: {:error, :invalid_gate_openings}

  defp parse_districts(list) when is_list(list) do
    with {:ok, items} <-
           parse_unique_items(list, :duplicate_district_id, fn item ->
             id = fetch(item, :id)
             name = fetch(item, :name_zh)
             zone = fetch(item, :zone)
             polys = fetch(item, :polygons_xz)
             anchor = fetch(item, :anchor_xz)
             is_inner = fetch(item, :is_inner)

             with :ok <- validate_non_empty_string(id, :invalid_district_id),
                  :ok <- validate_non_empty_string(name, :invalid_district_name),
                  :ok <- validate_in(zone, @valid_zones, :invalid_zone),
                  {:ok, parsed_polys} <- parse_polygons_xz(polys),
                  {:ok, anchor_xz} <- parse_float2(anchor, :invalid_anchor_xz),
                  :ok <- if(is_boolean(is_inner), do: :ok, else: {:error, :invalid_is_inner}) do
               {:ok,
                %{
                  id: id,
                  name_zh: name,
                  zone: zone,
                  polygons_xz: parsed_polys,
                  anchor_xz: anchor_xz,
                  is_inner: is_inner
                }}
             end
           end) do
      {:ok, items, MapSet.new(items, & &1.id)}
    end
  end

  defp parse_districts(_), do: {:error, :invalid_districts}

  defp parse_lots(list, district_ids, phase_ids) when is_list(list) do
    with {:ok, items} <-
           parse_unique_items(list, :duplicate_lot_id, fn item ->
             id = fetch(item, :id)
             district_id = fetch(item, :district_id)
             front_dir = fetch(item, :front_dir)
             max_h = fetch(item, :max_height_m)
             phase_id = fetch(item, :phase_id)

             with :ok <- validate_non_empty_string(id, :invalid_lot_id),
                  :ok <- check_optional_member(district_id, district_ids, :unknown_district),
                  {:ok, fp} <- parse_polygon_xz(fetch(item, :footprint_xz), :invalid_footprint_xz),
                  :ok <-
                    if(is_integer(front_dir) and front_dir in 0..3,
                      do: :ok,
                      else: {:error, :invalid_front_dir}
                    ),
                  :ok <- validate_pos_int(max_h, :invalid_max_height_m),
                  :ok <- check_phase(phase_id, phase_ids) do
               {:ok,
                %{
                  id: id,
                  district_id: district_id,
                  footprint_xz: fp,
                  front_dir: front_dir,
                  max_height_m: max_h,
                  phase_id: phase_id
                }}
             end
           end) do
      {:ok, items, MapSet.new(items, & &1.id)}
    end
  end

  defp parse_lots(_, _, _), do: {:error, :invalid_lots}

  defp parse_massings(list, lot_ids, phase_ids) when is_list(list) do
    parse_unique_items(list, :duplicate_massing_id, fn item ->
      id = fetch(item, :id)
      lot_id = fetch(item, :lot_id)
      ori = fetch(item, :orientation_4)
      label = fetch(item, :label_zh)
      phase_id = fetch(item, :phase_id)

      with :ok <- validate_non_empty_string(id, :invalid_massing_id),
           :ok <- check_optional_member(lot_id, lot_ids, :unknown_lot),
           {:ok, box} <- parse_box3i(fetch(item, :bounds_macro_xyz), :invalid_massing_bounds),
           :ok <- if(is_integer(ori) and ori in 0..3, do: :ok, else: {:error, :invalid_ori4}),
           :ok <- validate_non_empty_string(label, :invalid_label_zh),
           :ok <- check_phase(phase_id, phase_ids) do
        {:ok,
         %{
           id: id,
           lot_id: lot_id,
           bounds_macro_xyz: box,
           orientation_4: ori,
           label_zh: label,
           phase_id: phase_id
         }}
      end
    end)
  end

  defp parse_massings(_, _, _), do: {:error, :invalid_massings}

  defp parse_placements(list, lot_ids, phase_ids) when is_list(list) do
    parse_unique_items(list, :duplicate_placement_id, fn item ->
      id = fetch(item, :id)
      lot_id = fetch(item, :lot_id)
      prefab_id = fetch(item, :prefab_id)
      ori = fetch(item, :orientation_24)
      required = fetch(item, :required, true)
      phase_id = fetch(item, :phase_id)

      with :ok <- validate_non_empty_string(id, :invalid_placement_id),
           :ok <- check_optional_member(lot_id, lot_ids, :unknown_lot),
           :ok <- validate_hex64(prefab_id, :invalid_prefab_id),
           {:ok, anchor_micro} <- parse_int3(fetch(item, :anchor_micro), :invalid_anchor_micro),
           :ok <- if(is_integer(ori) and ori in 0..23, do: :ok, else: {:error, :invalid_ori24}),
           {:ok, plinth} <- parse_plinth(fetch(item, :plinth_policy)),
           :ok <- if(is_boolean(required), do: :ok, else: {:error, :invalid_required}),
           :ok <- check_phase(phase_id, phase_ids) do
        {:ok,
         %{
           id: id,
           lot_id: lot_id,
           prefab_id: prefab_id,
           anchor_micro: anchor_micro,
           orientation_24: ori,
           plinth_policy: plinth,
           required: required,
           phase_id: phase_id
         }}
      end
    end)
  end

  defp parse_placements(_, _, _), do: {:error, :invalid_placements}

  defp parse_plinth(p) when is_map(p) do
    case fetch(p, :kind) do
      "none" ->
        {:ok, %{kind: "none"}}

      "cut_to_anchor" ->
        {:ok, %{kind: "cut_to_anchor"}}

      "auto_plinth" ->
        mat = fetch(p, :material)
        depth = fetch(p, :max_depth_m)

        if is_integer(mat) and mat > 0 and is_integer(depth) and depth > 0 do
          {:ok, %{kind: "auto_plinth", material: mat, max_depth_m: depth}}
        else
          {:error, :invalid_plinth_policy}
        end

      _ ->
        {:error, :invalid_plinth_policy}
    end
  end

  defp parse_plinth(_), do: {:error, :invalid_plinth_policy}

  # ---- 序列化与通用助手 ----

  defp earthwork_to_map(%{kind: "terrace_pad"} = e) do
    %{
      "id" => e.id,
      "kind" => e.kind,
      "phase_id" => e.phase_id,
      "polygon_xz" => Enum.map(e.polygon_xz, fn {x, z} -> [x, z] end),
      "target_y" => e.target_y,
      "surface_material" => e.surface_material,
      "fill_material" => e.fill_material,
      "edge_mode" => e.edge_mode
    }
  end

  defp earthwork_to_map(%{kind: "channel_basin"} = e) do
    %{
      "id" => e.id,
      "kind" => e.kind,
      "phase_id" => e.phase_id,
      "points_xz" => Enum.map(e.points_xz, fn {x, z} -> [x, z] end),
      "width_m" => e.width_m,
      "bed_y" => e.bed_y,
      "water_y" => e.water_y,
      "bank_material" => e.bank_material
    }
  end

  defp plinth_to_map(%{kind: "auto_plinth", material: m, max_depth_m: d}),
    do: %{"kind" => "auto_plinth", "material" => m, "max_depth_m" => d}

  defp plinth_to_map(%{kind: kind}), do: %{"kind" => kind}

  defp box3i_to_list({{x0, y0, z0}, {x1, y1, z1}}), do: [[x0, y0, z0], [x1, y1, z1]]

  defp parse_unique_items(list, dup_tag, fun) do
    Enum.reduce_while(list, {:ok, [], MapSet.new()}, fn item, {:ok, acc, ids} ->
      if is_map(item) do
        case fun.(item) do
          {:ok, parsed} ->
            if MapSet.member?(ids, parsed.id) do
              {:halt, {:error, {dup_tag, parsed.id}}}
            else
              {:cont, {:ok, [parsed | acc], MapSet.put(ids, parsed.id)}}
            end

          err ->
            {:halt, err}
        end
      else
        {:halt, {:error, :invalid_item}}
      end
    end)
    |> case do
      {:ok, acc, _} -> {:ok, Enum.reverse(acc)}
      err -> err
    end
  end

  defp lookup_node(nodes_by_id, id) do
    case Map.fetch(nodes_by_id, id) do
      {:ok, node} -> {:ok, node}
      :error -> {:error, {:unknown_node, id}}
    end
  end

  defp check_phase(phase_id, phase_ids) do
    if MapSet.member?(phase_ids, phase_id), do: :ok, else: {:error, {:unknown_phase, phase_id}}
  end

  defp check_optional_member(nil, _set, _tag), do: :ok

  defp check_optional_member(id, set, tag) do
    if MapSet.member?(set, id), do: :ok, else: {:error, {tag, id}}
  end

  defp parse_polygons_xz(list) when is_list(list) and list != [] do
    Enum.reduce_while(list, {:ok, []}, fn poly, {:ok, acc} ->
      case parse_polygon_xz(poly, :invalid_polygons_xz) do
        {:ok, parsed} -> {:cont, {:ok, [parsed | acc]}}
        err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, out} -> {:ok, Enum.reverse(out)}
      err -> err
    end
  end

  defp parse_polygons_xz(_), do: {:error, :invalid_polygons_xz}

  defp parse_polygon_xz(list, err) when is_list(list) and length(list) >= 3 do
    parse_float2_list(list, err)
  end

  defp parse_polygon_xz(_, err), do: {:error, err}

  defp parse_polyline_xz(list, err) when is_list(list) and length(list) >= 2 do
    parse_float2_list(list, err)
  end

  defp parse_polyline_xz(_, err), do: {:error, err}

  defp parse_float2_list(list, err) do
    Enum.reduce_while(list, {:ok, []}, fn pt, {:ok, acc} ->
      case parse_float2(pt, err) do
        {:ok, parsed} -> {:cont, {:ok, [parsed | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, out} -> {:ok, Enum.reverse(out)}
      error -> error
    end
  end

  defp parse_float2([x, z], _err) when is_number(x) and is_number(z),
    do: {:ok, {x * 1.0, z * 1.0}}

  defp parse_float2({x, z}, _err) when is_number(x) and is_number(z),
    do: {:ok, {x * 1.0, z * 1.0}}

  defp parse_float2(_, err), do: {:error, err}

  defp parse_box3i([[x0, y0, z0], [x1, y1, z1]], err)
       when is_integer(x0) and is_integer(y0) and is_integer(z0) and is_integer(x1) and
              is_integer(y1) and is_integer(z1) do
    if x0 < x1 and y0 < y1 and z0 < z1,
      do: {:ok, {{x0, y0, z0}, {x1, y1, z1}}},
      else: {:error, err}
  end

  defp parse_box3i({{x0, y0, z0}, {x1, y1, z1}}, err)
       when is_integer(x0) and is_integer(y0) and is_integer(z0) and is_integer(x1) and
              is_integer(y1) and is_integer(z1) do
    if x0 < x1 and y0 < y1 and z0 < z1,
      do: {:ok, {{x0, y0, z0}, {x1, y1, z1}}},
      else: {:error, err}
  end

  defp parse_box3i(_, err), do: {:error, err}

  defp parse_int3([x, y, z], _err) when is_integer(x) and is_integer(y) and is_integer(z),
    do: {:ok, {x, y, z}}

  defp parse_int3({x, y, z}, _err) when is_integer(x) and is_integer(y) and is_integer(z),
    do: {:ok, {x, y, z}}

  defp parse_int3(_, err), do: {:error, err}

  defp fetch(map, key, default \\ nil) do
    case Map.fetch(map, key) do
      {:ok, v} -> v
      :error -> Map.get(map, Atom.to_string(key), default)
    end
  end

  defp validate_non_empty_string(v, _err) when is_binary(v) and byte_size(v) > 0, do: :ok
  defp validate_non_empty_string(_, err), do: {:error, err}

  defp validate_optional_string(nil, _err), do: :ok
  defp validate_optional_string(v, _err) when is_binary(v) and byte_size(v) > 0, do: :ok
  defp validate_optional_string(_, err), do: {:error, err}

  defp validate_optional_int(nil, _err), do: :ok
  defp validate_optional_int(v, _err) when is_integer(v), do: :ok
  defp validate_optional_int(_, err), do: {:error, err}

  defp validate_int(v, _err) when is_integer(v), do: :ok
  defp validate_int(_, err), do: {:error, err}

  defp validate_pos_int(v, _err) when is_integer(v) and v > 0, do: :ok
  defp validate_pos_int(_, err), do: {:error, err}

  defp validate_pos_number(v, _err) when is_number(v) and v > 0, do: :ok
  defp validate_pos_number(_, err), do: {:error, err}

  defp validate_in(v, allowed, err) do
    if v in allowed, do: :ok, else: {:error, err}
  end

  defp validate_hex64(val, err) when is_binary(val) do
    if Regex.match?(@hex64_regex, val), do: :ok, else: {:error, err}
  end

  defp validate_hex64(_, err), do: {:error, err}

  defp validate_optional_hex64(nil, _err), do: :ok
  defp validate_optional_hex64(val, err), do: validate_hex64(val, err)
end
