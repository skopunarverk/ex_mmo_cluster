defmodule MmoContracts.CityPlan.GeoAnchor do
  @moduledoc """
  分类：全局系统功能（城市总规 P0 地理锚定与正交 2×2 带符号置换基变换，单一事实源）。

  决策稿：`docs/10-active/cross-cutting/2026-12-10-city-planner-architecture-design.md` §4.1。
  纯函数模块，定义 Sekai 局部切平面（左上原点，`+x_m` 东、`+y_m` 南）与 Voxim 目标规范
  Frame（`world` 或 `island_local`，canonical Y-up，`+X` 东、`+Z` 南）之间的一次配准与精确逆变换：

  - 基底矩阵 `basis_2x2` 按目标轴行存储 `[[east_x, south_x], [east_z, south_z]]`，
    强制为带符号置换矩阵（每行每列恰有一个 `±1`、其余为 `0`），允许手性反射（`det = ±1`）
    并显式拒绝剪切与缩放；
  - 从 Sekai 导入时一次性变换到 `target_frame`，落盘在 `CityPlan` 中的所有点、标高、朝向
    与 `anchor_micro` 均已处于 `target_frame`，编译期不再二次应用 `GeoAnchor`；
  - `GeoAnchor` 保留作溯源身份与 `CityLocalOverride` 未量化反变换回写之用。
  """

  @micro_resolution 8
  @valid_frames ["world", "island_local"]
  @valid_datums ["world_surface", "fixed_y"]
  @hex64_regex ~r/\A[0-9a-f]{64}\z/
  @hex16_regex ~r/\A[0-9a-f]{16}\z/

  @enforce_keys [
    :source_window_m,
    :target_world_key,
    :target_frame,
    :voxim_content_version_hex,
    :origin_macro,
    :basis_2x2,
    :elevation_datum,
    :elevation_offset_m
  ]
  defstruct [
    :sekai_world_fingerprint_hex,
    :sekai_settlement_id,
    :sekai_generator_version,
    :source_window_m,
    :target_world_key,
    :target_frame,
    :voxim_content_version_hex,
    :origin_macro,
    :basis_2x2,
    :elevation_datum,
    :elevation_offset_m
  ]

  @type basis_2x2 :: {{integer(), integer()}, {integer(), integer()}}
  @type t :: %__MODULE__{
          sekai_world_fingerprint_hex: String.t() | nil,
          sekai_settlement_id: non_neg_integer() | nil,
          sekai_generator_version: pos_integer() | nil,
          source_window_m: {float(), float()},
          target_world_key: String.t(),
          target_frame: String.t(),
          voxim_content_version_hex: String.t(),
          origin_macro: {integer(), integer(), integer()},
          basis_2x2: basis_2x2(),
          elevation_datum: String.t(),
          elevation_offset_m: integer()
        }

  @doc "信任边界单次校验并构造合法 `GeoAnchor`。"
  @spec new(map()) :: {:ok, t()} | {:error, term()}
  def new(attrs) when is_map(attrs) do
    fp = fetch(attrs, :sekai_world_fingerprint_hex)
    sid = fetch(attrs, :sekai_settlement_id)
    gen_ver = fetch(attrs, :sekai_generator_version)
    win = fetch(attrs, :source_window_m)
    world_key = fetch(attrs, :target_world_key)
    frame = fetch(attrs, :target_frame)
    cv = fetch(attrs, :voxim_content_version_hex)
    origin = fetch(attrs, :origin_macro)
    basis = fetch(attrs, :basis_2x2)
    datum = fetch(attrs, :elevation_datum)
    elev_off = fetch(attrs, :elevation_offset_m)

    with :ok <- validate_optional_hex64(fp, :invalid_sekai_fingerprint),
         :ok <- validate_optional_non_neg_int(sid, :invalid_sekai_settlement_id),
         :ok <- validate_optional_pos_int(gen_ver, :invalid_sekai_generator_version),
         {:ok, win_tuple} <- parse_window(win),
         :ok <- validate_non_empty_string(world_key, :invalid_target_world_key),
         :ok <- validate_in(frame, @valid_frames, :invalid_target_frame),
         :ok <- validate_hex16(cv, :invalid_voxim_content_version),
         {:ok, origin_tuple} <- parse_int3(origin, :invalid_origin_macro),
         {:ok, basis_tuple} <- parse_basis_2x2(basis),
         :ok <- validate_in(datum, @valid_datums, :invalid_elevation_datum),
         :ok <- validate_int(elev_off, :invalid_elevation_offset_m) do
      {:ok,
       %__MODULE__{
         sekai_world_fingerprint_hex: fp,
         sekai_settlement_id: sid,
         sekai_generator_version: gen_ver,
         source_window_m: win_tuple,
         target_world_key: world_key,
         target_frame: frame,
         voxim_content_version_hex: cv,
         origin_macro: origin_tuple,
         basis_2x2: basis_tuple,
         elevation_datum: datum,
         elevation_offset_m: elev_off
       }}
    end
  end

  def new(_), do: {:error, :invalid_geo_anchor}

  @doc "导出为严格对齐跨仓契约的 JSON 兼容 map。"
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = a) do
    {w, h} = a.source_window_m
    {ox, oy, oz} = a.origin_macro
    {{ex, sx}, {ez, sz}} = a.basis_2x2

    %{
      "sekai_world_fingerprint_hex" => a.sekai_world_fingerprint_hex,
      "sekai_settlement_id" => a.sekai_settlement_id,
      "sekai_generator_version" => a.sekai_generator_version,
      "source_window_m" => [w, h],
      "target_world_key" => a.target_world_key,
      "target_frame" => a.target_frame,
      "voxim_content_version_hex" => a.voxim_content_version_hex,
      "origin_macro" => [ox, oy, oz],
      "basis_2x2" => [[ex, sx], [ez, sz]],
      "elevation_datum" => a.elevation_datum,
      "elevation_offset_m" => a.elevation_offset_m
    }
  end

  @doc "返回 `basis_2x2` 行列式（`+1` 旋转或 `-1` 手性反射）。"
  @spec determinant(t()) :: 1 | -1
  def determinant(%__MODULE__{basis_2x2: {{ex, sx}, {ez, sz}}}), do: ex * sz - sx * ez

  @doc "Sekai 局部切平面点 `{x_m, y_m}` → 目标 Frame 未量化 `{tx, tz}`。"
  @spec forward_xz(t(), {number(), number()}) :: {float(), float()}
  def forward_xz(
        %__MODULE__{
          source_window_m: {w, h},
          origin_macro: {ox, _, oz},
          basis_2x2: {{ex, sx}, {ez, sz}}
        },
        {x_m, y_m}
      ) do
    dx_e = x_m * 1.0 - w * 0.5
    dy_s = y_m * 1.0 - h * 0.5
    {ox * 1.0 + ex * dx_e + sx * dy_s, oz * 1.0 + ez * dx_e + sz * dy_s}
  end

  @doc "目标 Frame `{tx, tz}` → Sekai 局部切平面未量化 `{x_m, y_m}`（正交基转置求逆，零漂移）。"
  @spec inverse_xz(t(), {number(), number()}) :: {float(), float()}
  def inverse_xz(
        %__MODULE__{
          source_window_m: {w, h},
          origin_macro: {ox, _, oz},
          basis_2x2: {{ex, sx}, {ez, sz}}
        },
        {tx, tz}
      ) do
    ux = tx * 1.0 - ox * 1.0
    uz = tz * 1.0 - oz * 1.0
    dx_e = ex * ux + ez * uz
    dy_s = sx * ux + sz * uz
    {dx_e + w * 0.5, dy_s + h * 0.5}
  end

  @doc "Sekai 局部点与高程 `{x_m, elev_m, y_m}` → 目标 Frame 三维点 `{tx, ty, tz}`。"
  @spec forward_point_3d(t(), {number(), number(), number()}) :: {float(), float(), float()}
  def forward_point_3d(%__MODULE__{} = a, {x_m, elev_m, y_m}) do
    {tx, tz} = forward_xz(a, {x_m, y_m})
    {_, oy, _} = a.origin_macro

    ty =
      case a.elevation_datum do
        "world_surface" -> oy * 1.0 + a.elevation_offset_m * 1.0 + elev_m * 1.0
        "fixed_y" -> oy * 1.0 + a.elevation_offset_m * 1.0
      end

    {tx, ty, tz}
  end

  @doc "目标 Frame 三维点 `{tx, ty, tz}` → Sekai `{x_m, elev_m, y_m}`；`fixed_y` 不可反推源高程。"
  @spec inverse_point_3d(t(), {number(), number(), number()}) ::
          {:ok, {float(), float(), float()}} | {:error, :non_invertible_fixed_y}
  def inverse_point_3d(%__MODULE__{elevation_datum: "fixed_y"}, _point),
    do: {:error, :non_invertible_fixed_y}

  def inverse_point_3d(%__MODULE__{elevation_datum: "world_surface"} = a, {tx, ty, tz}) do
    {x_m, y_m} = inverse_xz(a, {tx, tz})
    {_, oy, _} = a.origin_macro
    elev_m = ty * 1.0 - oy * 1.0 - a.elevation_offset_m * 1.0
    {:ok, {x_m, elev_m, y_m}}
  end

  @doc "Sekai 切平面朝向角（`0 = 东`, `+pi/2 = 南`）→ 目标 Frame canonical XZ 朝向角（`0 = +X`, `+pi/2 = +Z`）。"
  @spec forward_angle(t(), number()) :: float()
  def forward_angle(%__MODULE__{basis_2x2: {{ex, sx}, {ez, sz}}}, angle_rad) do
    c = :math.cos(angle_rad * 1.0)
    s = :math.sin(angle_rad * 1.0)
    :math.atan2(ez * c + sz * s, ex * c + sx * s)
  end

  @doc "目标 Frame 朝向角 → Sekai 切平面朝向角。"
  @spec inverse_angle(t(), number()) :: float()
  def inverse_angle(%__MODULE__{basis_2x2: {{ex, sx}, {ez, sz}}}, target_angle_rad) do
    c = :math.cos(target_angle_rad * 1.0)
    s = :math.sin(target_angle_rad * 1.0)
    :math.atan2(sx * c + sz * s, ex * c + ez * s)
  end

  @doc "变换多边形顶点并在 `det == -1` 时自动翻转绕序，保持有向面积符号不变。"
  @spec forward_polygon_xz(t(), [{number(), number()}]) :: [{float(), float()}]
  def forward_polygon_xz(%__MODULE__{} = a, points) when is_list(points) do
    transformed = Enum.map(points, &forward_xz(a, &1))
    if determinant(a) == -1, do: Enum.reverse(transformed), else: transformed
  end

  @doc "逆变换多边形顶点并在 `det == -1` 时还原绕序。"
  @spec inverse_polygon_xz(t(), [{number(), number()}]) :: [{float(), float()}]
  def inverse_polygon_xz(%__MODULE__{} = a, points) when is_list(points) do
    ordered = if determinant(a) == -1, do: Enum.reverse(points), else: points
    Enum.map(ordered, &inverse_xz(a, &1))
  end

  @doc "栅格化边界单次宏格量化（向下取整，与 canonical 空间一致）。"
  @spec quantize_macro({number(), number(), number()}) :: {integer(), integer(), integer()}
  def quantize_macro({x, y, z}), do: {floor(x), floor(y), floor(z)}

  @doc "栅格化边界单次微格量化（1 m = 8 micro，恒满足 `Integer.floor_div(micro, 8) == macro`）。"
  @spec quantize_micro({number(), number(), number()}) :: {integer(), integer(), integer()}
  def quantize_micro({x, y, z}),
    do: {floor(x * @micro_resolution), floor(y * @micro_resolution), floor(z * @micro_resolution)}

  # ---- 内部校验助手 ----

  defp fetch(map, key) do
    case Map.fetch(map, key) do
      {:ok, v} -> v
      :error -> Map.get(map, Atom.to_string(key))
    end
  end

  defp validate_optional_hex64(nil, _err), do: :ok

  defp validate_optional_hex64(val, err) when is_binary(val) do
    if Regex.match?(@hex64_regex, val), do: :ok, else: {:error, err}
  end

  defp validate_optional_hex64(_, err), do: {:error, err}

  defp validate_hex16(val, err) when is_binary(val) do
    if Regex.match?(@hex16_regex, val), do: :ok, else: {:error, err}
  end

  defp validate_hex16(_, err), do: {:error, err}

  defp validate_optional_non_neg_int(nil, _err), do: :ok
  defp validate_optional_non_neg_int(v, _err) when is_integer(v) and v >= 0, do: :ok
  defp validate_optional_non_neg_int(_, err), do: {:error, err}

  defp validate_optional_pos_int(nil, _err), do: :ok
  defp validate_optional_pos_int(v, _err) when is_integer(v) and v > 0, do: :ok
  defp validate_optional_pos_int(_, err), do: {:error, err}

  defp validate_non_empty_string(v, _err) when is_binary(v) and byte_size(v) > 0, do: :ok
  defp validate_non_empty_string(_, err), do: {:error, err}

  defp validate_in(v, allowed, err) do
    if v in allowed, do: :ok, else: {:error, err}
  end

  defp validate_int(v, _err) when is_integer(v), do: :ok
  defp validate_int(_, err), do: {:error, err}

  defp parse_window([w, h]) when is_number(w) and is_number(h) and w > 0 and h > 0,
    do: {:ok, {w * 1.0, h * 1.0}}

  defp parse_window({w, h}) when is_number(w) and is_number(h) and w > 0 and h > 0,
    do: {:ok, {w * 1.0, h * 1.0}}

  defp parse_window(_), do: {:error, :invalid_source_window_m}

  defp parse_int3([x, y, z], _err) when is_integer(x) and is_integer(y) and is_integer(z),
    do: {:ok, {x, y, z}}

  defp parse_int3({x, y, z}, _err) when is_integer(x) and is_integer(y) and is_integer(z),
    do: {:ok, {x, y, z}}

  defp parse_int3(_, err), do: {:error, err}

  # 带符号置换矩阵：分量 ∈ {-1, 0, 1} 且每行每列恰一个非零元，天然排除剪切与缩放。
  defp parse_basis_2x2([[ex, sx], [ez, sz]]), do: check_signed_perm(ex, sx, ez, sz)
  defp parse_basis_2x2({{ex, sx}, {ez, sz}}), do: check_signed_perm(ex, sx, ez, sz)
  defp parse_basis_2x2(_), do: {:error, :invalid_basis_2x2}

  defp check_signed_perm(ex, sx, ez, sz)
       when ex in [-1, 0, 1] and sx in [-1, 0, 1] and ez in [-1, 0, 1] and sz in [-1, 0, 1] do
    if abs(ex) + abs(sx) == 1 and abs(ez) + abs(sz) == 1 and
         abs(ex) + abs(ez) == 1 and abs(sx) + abs(sz) == 1 do
      {:ok, {{ex, sx}, {ez, sz}}}
    else
      {:error, :invalid_basis_2x2}
    end
  end

  defp check_signed_perm(_, _, _, _), do: {:error, :invalid_basis_2x2}
end
