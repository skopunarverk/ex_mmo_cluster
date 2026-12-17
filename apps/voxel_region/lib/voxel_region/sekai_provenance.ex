defmodule VoxelRegion.SekaiProvenance do
  @moduledoc """
  分类：全局系统功能。Sekai「一锚多图」跨产物同源指纹与地理配准一致性校验器。

  在开服组合根与 `WorldGenesis` 预检边界一次性校验各子产物（`.vxatlas` 地形图集、
  `weather-climate.json` 空间气候、`sovereignty_hierarchy.json` 主权层级、
  `CityPlan v1` 城市规划与创世 `sekai_source`）是否来自同一颗 Sekai 世界与同一地理锚点，
  拒绝静默混用不同世界或错位朝向/比例尺的产物。
  """

  alias VoxelRegion.SekaiAtlas

  @geo_tol_deg 1.0e-3
  @scale_rel_tol 1.0e-3

  @type issue :: %{code: atom(), artifact: atom(), message: String.t()}

  @doc "校验服务端权威天气配置与 `.vxatlas` 地形图集是否同源、同锚点、同朝向与同比例尺。"
  @spec verify_weather(SekaiAtlas.t() | map(), map()) :: :ok | {:error, [issue()]}
  def verify_weather(atlas, weather_cfg) when is_map(atlas) and is_map(weather_cfg) do
    src = map_get(weather_cfg, "source", :source) || %{}
    reg = map_get(weather_cfg, "region", :region) || %{}

    []
    |> check_fingerprint(
      :weather,
      atlas_field(atlas, :source_fingerprint_hex),
      field(src, :build_result_hash)
    )
    |> check_geo(atlas, reg, :weather)
    |> check_weather_height(
      atlas,
      field(reg, :reference_elevation_m),
      field(weather_cfg, :spatial)
    )
    |> finalize()
  end

  @doc "从磁盘读取 `.vxatlas` 与 `weather-climate.json` 并执行同源校验。"
  @spec verify_weather_file(String.t(), String.t()) :: :ok | {:error, term()}
  def verify_weather_file(atlas_dir, weather_path)
      when is_binary(atlas_dir) and is_binary(weather_path) do
    with {:ok, atlas} <- load_atlas_manifest(atlas_dir),
         {:ok, raw} <- File.read(weather_path),
         {:ok, weather_cfg} <- Jason.decode(raw) do
      verify_weather(atlas, weather_cfg)
    end
  end

  @doc "启动门禁版天气同源校验；任何不匹配显式抛异常阻止开服。"
  @spec verify_weather_file!(String.t(), String.t()) :: :ok
  def verify_weather_file!(atlas_dir, weather_path) do
    case verify_weather_file(atlas_dir, weather_path) do
      :ok ->
        :ok

      {:error, reason} ->
        raise "sekai_provenance_mismatch(weather): atlas=#{atlas_dir} weather=#{weather_path} reason=#{inspect(reason)}"
    end
  end

  @doc "校验 `sovereignty_hierarchy.json` 与 `.vxatlas` 的 `atlas_id` 及坐标系一致性。"
  @spec verify_sovereignty(SekaiAtlas.t() | map(), map()) :: :ok | {:error, [issue()]}
  def verify_sovereignty(atlas, hierarchy) when is_map(atlas) and is_map(hierarchy) do
    atlas_id = atlas_field(atlas, :atlas_id)
    h_atlas = map_get(hierarchy, "atlas_id", :atlas_id)
    frame = atlas_field(atlas, :coordinate_frame)
    h_frame = map_get(hierarchy, "coordinate_frame", :coordinate_frame)

    issues =
      []
      |> maybe_mismatch(
        :sovereignty,
        :atlas_id_mismatch,
        atlas_id,
        h_atlas,
        "主权层级 atlas_id=#{inspect(h_atlas)} 与地形图集 #{inspect(atlas_id)} 不一致"
      )
      |> maybe_mismatch(
        :sovereignty,
        :coordinate_frame_mismatch,
        frame,
        h_frame,
        "主权层级 coordinate_frame=#{inspect(h_frame)} 与地形图集 #{inspect(frame)} 不一致"
      )

    finalize(issues)
  end

  @doc "校验 `CityPlan v1` 的 `geo_anchor.sekai_world_fingerprint_hex` 与 `.vxatlas` 同源。"
  @spec verify_city_plan(SekaiAtlas.t() | map(), map()) :: :ok | {:error, [issue()]}
  def verify_city_plan(atlas, plan) when is_map(atlas) and is_map(plan) do
    geo = map_get(plan, "geo_anchor", :geo_anchor) || %{}

    issues =
      check_fingerprint(
        [],
        :city_plan,
        atlas_field(atlas, :source_fingerprint_hex),
        field(geo, :sekai_world_fingerprint_hex)
      )

    finalize(issues)
  end

  @doc "校验创世清单声明的 `sekai_source` 与 `.vxatlas` 的源指纹和地理配准完全一致。"
  @spec verify_genesis_source(SekaiAtlas.t() | map(), map()) :: :ok | {:error, [issue()]}
  def verify_genesis_source(atlas, source) when is_map(atlas) and is_map(source) do
    []
    |> check_identity(atlas, source, :genesis)
    |> check_geo(atlas, source, :genesis)
    |> finalize()
  end

  @doc "原始导出清单的身份必须与图集一致。显式声明地理配准时校验整组字段。"
  def verify_world_bundle(atlas, bundle) do
    issues = check_identity([], atlas, bundle, :bundle)

    case Map.fetch(bundle, "geo_registration") do
      :error ->
        finalize(issues)

      {:ok, geo} ->
        issues
        |> check_geo(atlas, geo, :bundle)
        |> maybe_mismatch(
          :bundle,
          :coordinate_frame_mismatch,
          atlas_field(atlas, :coordinate_frame),
          field(geo, :coordinate_frame),
          "清单坐标系不符"
        )
        |> finalize()
    end
  end

  @doc "源世界指纹不可用图集自身摘要替代。"
  def require_fingerprint(atlas) do
    if normalize_hex(atlas_field(atlas, :source_fingerprint_hex)),
      do: :ok,
      else: {:error, :missing_source_fingerprint}
  end

  defp check_identity(acc, atlas, src, kind) do
    acc
    |> maybe_mismatch(
      kind,
      :atlas_id_mismatch,
      atlas_field(atlas, :atlas_id),
      field(src, :atlas_id),
      "#{kind} 缺少 atlas_id 或与图集不符"
    )
    |> check_fingerprint(
      kind,
      atlas_field(atlas, :source_fingerprint_hex),
      field(src, :source_fingerprint_hex)
    )
  end

  @doc "按天气运行时的高度差公式，将源海拔参考点映射至世界，反向比例用于由世界米恢复海拔差。"
  def weather_height(atlas, ref) do
    scale = atlas_field(atlas, :vertical_scale)
    sea = atlas_field(atlas, :sea_level_m)

    if is_number(scale) and scale > 0 and is_number(sea) and is_number(ref) and ref >= -12000 and
         ref <= 20000 do
      {:ok, %{world_reference_y_m: sea + ref * scale, vertical_scale: 1.0 / scale}}
    else
      {:error, :invalid_vertical_registration}
    end
  end

  defp check_weather_height(acc, atlas, ref, spatial) do
    case weather_height(atlas, ref) do
      {:ok, expected} ->
        Enum.reduce(expected, acc, fn {key, value}, issues ->
          compare(issues, :weather, key, value, field(spatial, key))
        end)

      {:error, _} ->
        [
          %{code: :geo_registration_mismatch, artifact: :weather, message: "天气参考海拔或图集垂向参数无效"}
          | acc
        ]
    end
  end

  defp check_geo(acc, atlas, geo, kind) do
    fields = [:anchor_lat_deg, :anchor_lon_deg, :heading_deg, :horizontal_scale]
    fields = if kind == :weather, do: fields, else: fields ++ [:vertical_scale, :sea_level_m]

    Enum.reduce(fields, acc, fn key, issues ->
      expected = atlas_field(atlas, key)

      actual =
        field(geo, if(kind == :weather and key == :horizontal_scale, do: :scale, else: key))

      compare(issues, kind, key, expected, actual)
    end)
  end

  defp compare(issues, kind, key, expected, actual) do
    if is_number(expected) and is_number(actual) and matches?(key, expected, actual) do
      issues
    else
      [
        %{
          code: :geo_registration_mismatch,
          artifact: kind,
          message: "#{kind} #{key}=#{inspect(actual)} 与图集 #{inspect(expected)} 不符或缺失"
        }
        | issues
      ]
    end
  end

  defp matches?(:world_reference_y_m, a, b), do: abs(a - b) <= 1.0e-3
  defp matches?(:sea_level_m, a, b), do: a == b

  defp matches?(k, a, b) when k in [:horizontal_scale, :vertical_scale],
    do: a > 0 and b > 0 and abs(a - b) <= a * @scale_rel_tol

  defp matches?(_, a, b) do
    r = rem_float(abs(a - b), 360.0)
    min(r, 360.0 - r) <= @geo_tol_deg
  end

  defp field(map, key) when is_map(map), do: map_get(map, Atom.to_string(key), key)
  defp field(_, _), do: nil

  @doc "一次性校验整个部署包中提供的所有 Sekai 关联产物，收集全部违规项。"
  @spec verify_bundle(String.t(), keyword()) :: :ok | {:error, [issue()]}
  def verify_bundle(atlas_dir, opts \\ []) when is_binary(atlas_dir) do
    with {:ok, atlas} <- load_atlas_manifest(atlas_dir) do
      issues =
        []
        |> verify_opt_file(atlas, opts[:weather_path], :weather, &verify_weather/2)
        |> verify_opt_file(atlas, opts[:sovereignty_path], :sovereignty, &verify_sovereignty/2)
        |> verify_opt_files(
          atlas,
          opts[:sovereignty_paths] || [],
          :sovereignty,
          &verify_sovereignty/2
        )
        |> verify_opt_files(atlas, opts[:city_plan_paths] || [], :city_plan, &verify_city_plan/2)
        |> verify_opt_map(atlas, opts[:genesis_source], &verify_genesis_source/2)

      finalize(issues)
    end
  end

  @doc "轻量读取 `.vxatlas` 目录的 `manifest.json`（不打开分片句柄）。"
  @spec load_atlas_manifest(String.t()) :: {:ok, map()} | {:error, term()}
  def load_atlas_manifest(atlas_dir) when is_binary(atlas_dir) do
    path = Path.join(atlas_dir, "manifest.json")

    with {:ok, raw} <- File.read(path),
         {:ok, decoded} <- Jason.decode(raw) do
      {:ok, decoded}
    end
  end

  # ---- 内部辅助 ----

  defp verify_opt_file(acc, _atlas, nil, _artifact, _fun), do: acc

  defp verify_opt_file(acc, atlas, path, artifact, fun) do
    case File.read(path) do
      {:ok, raw} ->
        case Jason.decode(raw) do
          {:ok, decoded} when not is_map(decoded) ->
            [%{code: :invalid_json, artifact: artifact, message: "#{path} 需要 JSON 对象"} | acc]

          {:ok, decoded} ->
            case fun.(atlas, decoded) do
              :ok -> acc
              {:error, errs} -> errs ++ acc
            end

          {:error, err} ->
            [
              %{code: :invalid_json, artifact: artifact, message: "#{path}: #{inspect(err)}"}
              | acc
            ]
        end

      {:error, reason} ->
        [
          %{code: :file_unreadable, artifact: artifact, message: "#{path}: #{inspect(reason)}"}
          | acc
        ]
    end
  end

  defp verify_opt_files(acc, atlas, paths, artifact, fun) do
    Enum.reduce(paths, acc, &verify_opt_file(&2, atlas, &1, artifact, fun))
  end

  defp verify_opt_map(acc, _atlas, nil, _fun), do: acc

  defp verify_opt_map(acc, atlas, map, fun) when is_map(map) do
    case fun.(atlas, map) do
      :ok -> acc
      {:error, errs} -> errs ++ acc
    end
  end

  defp check_fingerprint(acc, artifact, expected, actual) do
    exp = normalize_hex(expected)
    act = normalize_hex(actual)

    cond do
      exp == nil or act == nil ->
        [
          %{
            code: :missing_source_fingerprint,
            artifact: artifact,
            message: "#{artifact} 或图集缺少源指纹"
          }
          | acc
        ]

      exp == act ->
        acc

      true ->
        [
          %{
            code: :source_fingerprint_mismatch,
            artifact: artifact,
            message:
              "#{artifact} 源指纹 #{String.slice(act, 0, 16)} 与地形图集 #{String.slice(exp, 0, 16)} 不一致"
          }
          | acc
        ]
    end
  end

  defp maybe_mismatch(acc, artifact, code, expected, actual, msg) do
    if is_binary(expected) and String.trim(expected) != "" and actual == expected,
      do: acc,
      else: [%{code: code, artifact: artifact, message: msg} | acc]
  end

  defp normalize_hex(val) when is_binary(val) do
    trimmed = val |> String.trim() |> String.downcase()
    if trimmed == "", do: nil, else: trimmed
  end

  defp normalize_hex(_), do: nil

  defp rem_float(x, m), do: x - Float.floor(x / m) * m

  defp atlas_field(%SekaiAtlas{} = a, key), do: Map.get(a, key)
  defp atlas_field(m, key) when is_map(m), do: map_get(m, Atom.to_string(key), key)

  defp map_get(map, str_key, atom_key) when is_map(map) do
    case Map.fetch(map, str_key) do
      {:ok, v} -> v
      :error -> Map.get(map, atom_key)
    end
  end

  defp finalize([]), do: :ok
  defp finalize(issues), do: {:error, Enum.reverse(issues)}
end
