defmodule MmoContracts.CityPlan.LocalOverride do
  @moduledoc """
  分类：全局系统功能（城市总规 P0 双向回写 Sekai 局部聚落覆盖契约 `CityLocalOverride` v1）。

  决策稿：`docs/10-active/cross-cutting/2026-12-10-city-planner-architecture-design.md` §4.3。
  承载在 Voxim 规划沙盘中修改后的城门位置/朝向/名称、入境道路接点与坊区/地标实名，
  使用未量化 Sekai 局部米制坐标回传 `sekai-cities-roads` 局部覆盖层，不触碰全球真值 T 与线上 `content_version`。
  """

  alias MmoContracts.CityPlan
  alias MmoContracts.CityPlan.GeoAnchor

  @schema_version 1
  @hex64_regex ~r/\A[0-9a-f]{64}\z/

  @enforce_keys [
    :schema_version,
    :sekai_world_fingerprint_hex,
    :sekai_settlement_id,
    :source_generator_version,
    :gate_overrides,
    :road_junction_overrides,
    :district_renames,
    :landmark_renames
  ]
  defstruct [
    :schema_version,
    :sekai_world_fingerprint_hex,
    :sekai_settlement_id,
    :source_generator_version,
    :city_name_zh,
    gate_overrides: [],
    road_junction_overrides: [],
    district_renames: [],
    landmark_renames: []
  ]

  @type t :: %__MODULE__{
          schema_version: 1,
          sekai_world_fingerprint_hex: String.t(),
          sekai_settlement_id: non_neg_integer(),
          source_generator_version: pos_integer(),
          city_name_zh: String.t() | nil,
          gate_overrides: [map()],
          road_junction_overrides: [map()],
          district_renames: [map()],
          landmark_renames: [map()]
        }

  @doc "校验并构造合法 `CityLocalOverride` v1。"
  @spec new(map()) :: {:ok, t()} | {:error, term()}
  def new(attrs) when is_map(attrs) do
    ver = fetch(attrs, :schema_version, @schema_version)
    fp = fetch(attrs, :sekai_world_fingerprint_hex)
    sid = fetch(attrs, :sekai_settlement_id)
    gen_ver = fetch(attrs, :source_generator_version)
    city_name = fetch(attrs, :city_name_zh)
    gates = fetch(attrs, :gate_overrides, [])
    roads = fetch(attrs, :road_junction_overrides, [])
    districts = fetch(attrs, :district_renames, [])
    landmarks = fetch(attrs, :landmark_renames, [])

    with :ok <- if(ver == @schema_version, do: :ok, else: {:error, :unsupported_schema_version}),
         :ok <- validate_hex64(fp, :invalid_sekai_fingerprint),
         :ok <- validate_non_neg_int(sid, :invalid_sekai_settlement_id),
         :ok <- validate_pos_int(gen_ver, :invalid_source_generator_version),
         :ok <- validate_optional_string(city_name, :invalid_city_name_zh),
         {:ok, parsed_gates} <- parse_list(gates, &parse_gate_override/1, :invalid_gate_overrides),
         {:ok, parsed_roads} <-
           parse_list(roads, &parse_road_override/1, :invalid_road_junction_overrides),
         {:ok, parsed_districts} <-
           parse_list(districts, &parse_rename(&1, :district_index), :invalid_district_renames),
         {:ok, parsed_landmarks} <-
           parse_list(landmarks, &parse_rename(&1, :landmark_index), :invalid_landmark_renames) do
      {:ok,
       %__MODULE__{
         schema_version: @schema_version,
         sekai_world_fingerprint_hex: fp,
         sekai_settlement_id: sid,
         source_generator_version: gen_ver,
         city_name_zh: city_name,
         gate_overrides: parsed_gates,
         road_junction_overrides: parsed_roads,
         district_renames: parsed_districts,
         landmark_renames: parsed_landmarks
       }}
    end
  end

  def new(_), do: {:error, :invalid_local_override}

  @doc """
  从已校验 `CityPlan` 与变更摘要构造 `CityLocalOverride`，自动经 `GeoAnchor` 逆变换为未量化 Sekai 坐标。

  `changes` 可选键：
  - `:city_name_zh`
  - `:gate_overrides` — 每项含 `%{gate_index, node_id, angle_target_rad, name_zh}`
  - `:road_junction_overrides` — 每项含 `%{road_index, endpoint, pos_xz_target, entry_label}`
  - `:district_renames` — 每项含 `%{district_index, name_zh}`
  - `:landmark_renames` — 每项含 `%{landmark_index, name_zh}`
  """
  @spec from_plan_changes(CityPlan.t(), map()) :: {:ok, t()} | {:error, term()}
  def from_plan_changes(%CityPlan{geo_anchor: %GeoAnchor{} = anchor} = plan, changes)
      when is_map(changes) do
    cond do
      is_nil(anchor.sekai_world_fingerprint_hex) or is_nil(anchor.sekai_settlement_id) or
          is_nil(anchor.sekai_generator_version) ->
        {:error, :missing_sekai_provenance}

      true ->
        nodes_by_id = Map.new(plan.networks.nodes, &{&1.id, &1})

        with {:ok, gates} <-
               build_gate_overrides(Map.get(changes, :gate_overrides, []), nodes_by_id, anchor),
             {:ok, roads} <-
               build_road_overrides(Map.get(changes, :road_junction_overrides, []), anchor) do
          new(%{
            schema_version: @schema_version,
            sekai_world_fingerprint_hex: anchor.sekai_world_fingerprint_hex,
            sekai_settlement_id: anchor.sekai_settlement_id,
            source_generator_version: anchor.sekai_generator_version,
            city_name_zh: Map.get(changes, :city_name_zh),
            gate_overrides: gates,
            road_junction_overrides: roads,
            district_renames: Map.get(changes, :district_renames, []),
            landmark_renames: Map.get(changes, :landmark_renames, [])
          })
        end
    end
  end

  @doc "编码为 JSON 字符串。"
  @spec to_json(t()) :: {:ok, String.t()} | {:error, term()}
  def to_json(%__MODULE__{} = override) do
    Jason.encode(to_map(override))
  end

  @doc "从 JSON 字符串解码并执行单次信任边界校验。"
  @spec from_json(String.t()) :: {:ok, t()} | {:error, term()}
  def from_json(json) when is_binary(json) do
    with {:ok, raw} <- Jason.decode(json) do
      new(raw)
    end
  end

  @doc "转为 JSON 兼容 map。"
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = o) do
    %{
      "schema_version" => o.schema_version,
      "sekai_world_fingerprint_hex" => o.sekai_world_fingerprint_hex,
      "sekai_settlement_id" => o.sekai_settlement_id,
      "source_generator_version" => o.source_generator_version,
      "city_name_zh" => o.city_name_zh,
      "gate_overrides" =>
        Enum.map(o.gate_overrides, fn g ->
          {x, y} = g.position_m

          %{
            "gate_index" => g.gate_index,
            "position_m" => [x, y],
            "angle_rad" => g.angle_rad,
            "name_zh" => g.name_zh
          }
        end),
      "road_junction_overrides" =>
        Enum.map(o.road_junction_overrides, fn r ->
          {x, y} = r.position_m

          %{
            "road_index" => r.road_index,
            "endpoint" => r.endpoint,
            "position_m" => [x, y],
            "entry_label" => r.entry_label
          }
        end),
      "district_renames" =>
        Enum.map(o.district_renames, fn d ->
          %{"district_index" => d.district_index, "name_zh" => d.name_zh}
        end),
      "landmark_renames" =>
        Enum.map(o.landmark_renames, fn l ->
          %{"landmark_index" => l.landmark_index, "name_zh" => l.name_zh}
        end)
    }
  end

  # ---- 内部构建与校验 ----

  defp build_gate_overrides(items, nodes_by_id, anchor) when is_list(items) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
      node_id = fetch(item, :node_id)

      case Map.fetch(nodes_by_id, node_id) do
        {:ok, %{kind: "gate", pos_xz: pos_xz}} ->
          pos_m = GeoAnchor.inverse_xz(anchor, pos_xz)

          angle_rad =
            case fetch(item, :angle_target_rad) do
              nil -> nil
              angle -> GeoAnchor.inverse_angle(anchor, angle)
            end

          entry = %{
            gate_index: fetch(item, :gate_index),
            position_m: pos_m,
            angle_rad: angle_rad,
            name_zh: fetch(item, :name_zh)
          }

          {:cont, {:ok, [entry | acc]}}

        {:ok, _other} ->
          {:halt, {:error, {:gate_override_requires_gate_node, node_id}}}

        :error ->
          {:halt, {:error, {:unknown_node, node_id}}}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      err -> err
    end
  end

  defp build_road_overrides(items, anchor) when is_list(items) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
      case parse_float2(fetch(item, :pos_xz_target)) do
        {:ok, pos_xz} ->
          entry = %{
            road_index: fetch(item, :road_index),
            endpoint: fetch(item, :endpoint),
            position_m: GeoAnchor.inverse_xz(anchor, pos_xz),
            entry_label: fetch(item, :entry_label)
          }

          {:cont, {:ok, [entry | acc]}}

        :error ->
          {:halt, {:error, :invalid_road_junction_overrides}}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      err -> err
    end
  end

  defp parse_gate_override(item) when is_map(item) do
    idx = fetch(item, :gate_index)
    pos = fetch(item, :position_m)
    angle = fetch(item, :angle_rad)
    name = fetch(item, :name_zh)

    with :ok <- validate_non_neg_int(idx, :invalid_gate_index),
         {:ok, pos_tuple} <- parse_float2(pos),
         :ok <- validate_optional_number(angle, :invalid_angle_rad),
         :ok <- validate_optional_string(name, :invalid_name_zh) do
      {:ok,
       %{
         gate_index: idx,
         position_m: pos_tuple,
         angle_rad: if(is_number(angle), do: angle * 1.0, else: nil),
         name_zh: name
       }}
    else
      _ -> {:error, :invalid_gate_overrides}
    end
  end

  defp parse_gate_override(_), do: {:error, :invalid_gate_overrides}

  defp parse_road_override(item) when is_map(item) do
    idx = fetch(item, :road_index)
    endpoint = fetch(item, :endpoint)
    pos = fetch(item, :position_m)
    label = fetch(item, :entry_label)

    with :ok <- validate_non_neg_int(idx, :invalid_road_index),
         :ok <- if(endpoint in ["start", "end"], do: :ok, else: {:error, :invalid_endpoint}),
         {:ok, pos_tuple} <- parse_float2(pos),
         :ok <- validate_optional_string(label, :invalid_entry_label) do
      {:ok, %{road_index: idx, endpoint: endpoint, position_m: pos_tuple, entry_label: label}}
    else
      _ -> {:error, :invalid_road_junction_overrides}
    end
  end

  defp parse_road_override(_), do: {:error, :invalid_road_junction_overrides}

  defp parse_rename(item, idx_key) when is_map(item) do
    idx = fetch(item, idx_key)
    name = fetch(item, :name_zh)

    if is_integer(idx) and idx >= 0 and is_binary(name) and byte_size(name) > 0 do
      {:ok, %{idx_key => idx, name_zh: name}}
    else
      {:error, :invalid_rename}
    end
  end

  defp parse_rename(_, _), do: {:error, :invalid_rename}

  defp parse_list(list, fun, err) when is_list(list) do
    Enum.reduce_while(list, {:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, parsed} -> {:cont, {:ok, [parsed | acc]}}
        {:error, _} -> {:halt, {:error, err}}
      end
    end)
    |> case do
      {:ok, out} -> {:ok, Enum.reverse(out)}
      error -> error
    end
  end

  defp parse_list(_, _, err), do: {:error, err}

  defp parse_float2([x, y]) when is_number(x) and is_number(y), do: {:ok, {x * 1.0, y * 1.0}}
  defp parse_float2({x, y}) when is_number(x) and is_number(y), do: {:ok, {x * 1.0, y * 1.0}}
  defp parse_float2(_), do: :error

  defp fetch(map, key, default \\ nil) do
    case Map.fetch(map, key) do
      {:ok, v} -> v
      :error -> Map.get(map, Atom.to_string(key), default)
    end
  end

  defp validate_hex64(val, err) when is_binary(val) do
    if Regex.match?(@hex64_regex, val), do: :ok, else: {:error, err}
  end

  defp validate_hex64(_, err), do: {:error, err}

  defp validate_non_neg_int(v, _err) when is_integer(v) and v >= 0, do: :ok
  defp validate_non_neg_int(_, err), do: {:error, err}

  defp validate_pos_int(v, _err) when is_integer(v) and v > 0, do: :ok
  defp validate_pos_int(_, err), do: {:error, err}

  defp validate_optional_string(nil, _err), do: :ok
  defp validate_optional_string(v, _err) when is_binary(v) and byte_size(v) > 0, do: :ok
  defp validate_optional_string(_, err), do: {:error, err}

  defp validate_optional_number(nil, _err), do: :ok
  defp validate_optional_number(v, _err) when is_number(v), do: :ok
  defp validate_optional_number(_, err), do: {:error, err}
end
