defmodule VoxelRegion.FlatStore do
  @moduledoc """
  分类：全局系统功能。有界平坦石板广场模板（`template: {:flat, %{size_m: N}}`）的 `RegionStore` 后端（S2）。

  ## 设计契约

  - **有界欧式石板广场（默认 256×256 m，厚 16 m）**：
    - 地面顶面位于 `Y = 0.0 m`（实体占据 `y ∈ [-floor_depth_m, -1]`，`y >= 0` 全空气），玩家与 Prefab 直接落在 `Y = 0` 上；
    - 材质沿用欧式奇幻广场配色（无古风默认）：
      - 底层（`y ∈ [-floor_depth_m, -2]`）：石块（`11`）；
      - 主铺面（`y = -1`）：石灰岩（`10`），每 16 m 一道石砖分格线（`11`），外缘 8 m 为草地边框（`1`）；
      - 中央台基（`x, z ∈ [-6, 6)`）：大理石（`14`），四角 `±15 m` 处嵌萤石柱基（`23`）作为空间参照；
    - 超出 `[-half, half) × [-floor_depth_m, 0) × [-half, half)` 范围的体素全为空气（`0`），边界外区域 O(1) 返回均匀空气，不写盘、零额外内存；
  - **多级 LOD 严格一致**：`L1–L5` 按 `VoxelRegion.Reducer.reduce_cell/2`（`ReduceCellV2` + `ReduceSkinsV1`）自底向上严格归约，与在线编辑后的粗层重算逐格含表皮完全一致；
  - **缓存布局**：有效区域按需生成后以原子写缓存到 `<world_dir>/baseline/L<level>/<rx>_<ry>_<rz>.vxr4`，与可变日志文件（`overlay.log` / `pages.etf` / `prefabs/`）彻底分离。
  """

  import Bitwise
  alias MmoContracts.Voxel.{Codec, Payload, Skins}
  alias MmoContracts.WorldProfile
  alias VoxelRegion.Reducer

  @region_size WorldProfile.region_size_m()
  @extent @region_size + 2
  @max_level 5
  @default_size_m 256
  @default_floor_depth_m 16
  {min_size_m, max_size_m} = WorldProfile.flat_size_bounds()
  {min_depth_m, max_depth_m} = WorldProfile.flat_depth_bounds()
  @min_size_m min_size_m
  @max_size_m max_size_m
  @min_floor_depth_m min_depth_m
  @max_floor_depth_m max_depth_m

  # 现行体素材质目录 ID（MmoContracts.VoxelMaterialCatalog）
  @mat_air 0
  @mat_grass 1
  @mat_limestone 10
  @mat_stone 11
  @mat_marble 14
  @mat_glowstone 23

  @air_skins Skins.uniform(@mat_air)
  @stone_skins Skins.uniform(@mat_stone)
  @uniform_air_pt_key {__MODULE__, :uniform_air_body}

  defstruct [:world_dir, :cache_dir, :size_m, :half_m, :floor_depth_m, :content_version]

  @type t :: %__MODULE__{
          world_dir: Path.t(),
          cache_dir: Path.t(),
          size_m: pos_integer(),
          half_m: pos_integer(),
          floor_depth_m: pos_integer(),
          content_version: non_neg_integer()
        }

  @doc "打开有界平坦广场存储；`opts` 需包含 `:root`（世界目录），可选 `:size_m`（16..1024 偶数，默认 256）与 `:floor_depth_m`（1..64，默认 16）。"
  def open(opts) when is_list(opts) do
    root = Keyword.get(opts, :root)
    size_m = Keyword.get(opts, :size_m, @default_size_m)
    floor_depth_m = Keyword.get(opts, :floor_depth_m, @default_floor_depth_m)

    cond do
      not is_binary(root) or root == "" ->
        {:error, :no_world}

      not (is_integer(size_m) and size_m >= @min_size_m and size_m <= @max_size_m and
               rem(size_m, 2) == 0) ->
        {:error, :invalid_flat_template}

      not (is_integer(floor_depth_m) and floor_depth_m >= @min_floor_depth_m and
               floor_depth_m <= @max_floor_depth_m) ->
        {:error, :invalid_flat_template}

      true ->
        case File.mkdir_p(root) do
          :ok ->
            cv =
              Keyword.get(
                opts,
                :content_version,
                compute_content_version(size_m, floor_depth_m)
              )

            {:ok,
             %__MODULE__{
               world_dir: root,
               cache_dir: Path.join(root, "baseline"),
               size_m: size_m,
               half_m: div(size_m, 2),
               floor_depth_m: floor_depth_m,
               content_version: cv
             }}

          {:error, reason} ->
            {:error, {:mkdir_failed, reason}}
        end
    end
  end

  @doc "返回当前模板的确定性 content_version。"
  def content_version(%__MODULE__{content_version: cv}), do: cv

  @doc "返回世界根目录路径。"
  def world_dir(%__MODULE__{world_dir: dir}), do: dir

  @doc "列出指定 LOD 层级与广场相交的所有区域坐标。"
  def list_regions(%__MODULE__{half_m: half, floor_depth_m: depth}, level)
      when level in 0..@max_level do
    step = 1 <<< level
    span = @region_size * step
    rx_min = Integer.floor_div(-half, span)
    rx_max = Integer.floor_div(half - 1, span)
    ry_min = Integer.floor_div(-depth, span)
    ry_max = Integer.floor_div(-1, span)

    for rx <- rx_min..rx_max,
        ry <- ry_min..ry_max,
        rz <- rx_min..rx_max,
        do: {rx, ry, rz}
  end

  @doc "按需读取指定层级的区域 VXR4 载荷；边界外区域 O(1) 返回均匀空气。返回 `{:ok, bytes, header}`。"
  def read(%__MODULE__{} = store, level, region) when level in 0..@max_level do
    if not overlaps_plaza?(store, level, region) do
      bytes = uniform_air_payload(level, region, store.content_version)
      {:ok, header} = Codec.decode_payload_header(bytes)
      {:ok, bytes, header}
    else
      path = region_path(store.cache_dir, level, region)

      with {:ok, bytes} <- read_or_generate(store, level, region, path),
           {:ok, header} <- Codec.decode_payload_header(bytes),
           true <-
             header.level == level and header.region == region and
               header.content_version == store.content_version do
        {:ok, bytes, header}
      else
        {:error, _} = error -> error
        false -> {:error, :corrupted_cache}
      end
    end
  end

  defp read_or_generate(store, level, region, path) do
    case File.read(path) do
      {:ok, bytes} -> {:ok, bytes}
      {:error, :enoent} -> generate_and_cache(store, level, region, path)
      {:error, reason} -> {:error, {:read_failed, reason}}
    end
  end

  @doc "确保指定区域已生成并缓存到本地基线目录。"
  def ensure(%__MODULE__{} = store, level, region) when level in 0..@max_level do
    if not overlaps_plaza?(store, level, region) do
      :ok
    else
      path = region_path(store.cache_dir, level, region)

      if File.regular?(path) do
        :ok
      else
        case generate_and_cache(store, level, region, path) do
          {:ok, _} -> :ok
          error -> error
        end
      end
    end
  end

  @doc "返回已生成计数（供 `World.stats/1` 统一读取）。"
  def generated(_store), do: 0

  @doc "查询指定区域是否已缓存（边界外区域恒为 true）。"
  def cached?(%__MODULE__{} = store, level, region) when level in 0..@max_level do
    if not overlaps_plaza?(store, level, region) do
      true
    else
      File.regular?(region_path(store.cache_dir, level, region))
    end
  end

  @doc "查询单格世界坐标 `(wx, wy, wz)` 在 L0 广场模板下的权威材质 ID（纯函数，供测试与外部检验）。"
  @spec cell_material(integer(), integer(), integer(), pos_integer(), pos_integer()) ::
          non_neg_integer()
  def cell_material(
        wx,
        wy,
        wz,
        half_m \\ div(@default_size_m, 2),
        floor_depth_m \\ @default_floor_depth_m
      ) do
    cond do
      wy >= 0 or wy < -floor_depth_m ->
        @mat_air

      wx < -half_m or wx >= half_m or wz < -half_m or wz >= half_m ->
        @mat_air

      wy == -1 ->
        surface_material(wx, wz, half_m)

      true ->
        @mat_stone
    end
  end

  @doc "按 `Reducer.reduce_cell/2` 归约单个粗层格 `{cx, cy, cz}`，返回 `{material, skins}`（纯函数，供测试验证）。"
  @spec reduced_cell(0..5, integer(), integer(), integer(), pos_integer(), pos_integer()) ::
          {non_neg_integer(), term()}
  def reduced_cell(0, cx, cy, cz, half_m, depth) do
    m = cell_material(cx, cy, cz, half_m, depth)
    {m, Skins.uniform(m)}
  end

  def reduced_cell(level, cx, cy, cz, half_m, depth) when level in 1..@max_level do
    step = 1 <<< level
    x0 = cx * step
    y0 = cy * step
    z0 = cz * step
    x1 = x0 + step
    y1 = y0 + step
    z1 = z0 + step

    cond do
      # 1. 与广场包围盒完全不相交 → 全空气
      x1 <= -half_m or x0 >= half_m or z1 <= -half_m or z0 >= half_m or y1 <= -depth or y0 >= 0 ->
        {@mat_air, @air_skins}

      # 2. 严格位于地表以下纯石块体内部 → 全石块
      x0 >= -half_m and x1 <= half_m and z0 >= -half_m and z1 <= half_m and
        y0 >= -depth and y1 <= -1 ->
        {@mat_stone, @stone_skins}

      # 3. 水平方向严格落入广场内部且表面材质完全一致 → 4 条垂直柱完全相同，O(level) 精确归约
      x0 >= -half_m and x1 <= half_m and z0 >= -half_m and z1 <= half_m ->
        case uniform_surface_material(x0, z0, step, half_m) do
          {:ok, ms} ->
            reduce_vertical_uniform(level, y0, depth, ms)

          :mixed ->
            reduce_octants(level, cx, cy, cz, half_m, depth)
        end

      # 4. 跨广场边界 → 逐八分格严格调用 Reducer.reduce_cell/2
      true ->
        reduce_octants(level, cx, cy, cz, half_m, depth)
    end
  end

  # ---- 内部生成与编码

  defp overlaps_plaza?(%__MODULE__{half_m: half, floor_depth_m: depth}, level, {rx, ry, rz}) do
    step = 1 <<< level
    # 含前后各 1 格 halo ring（66³ 范围：[rx*64 - 1, rx*64 + 65)）
    x_min = (rx * @region_size - 1) * step
    x_max = (rx * @region_size + @extent - 1) * step
    y_min = (ry * @region_size - 1) * step
    y_max = (ry * @region_size + @extent - 1) * step
    z_min = (rz * @region_size - 1) * step
    z_max = (rz * @region_size + @extent - 1) * step

    x_min < half and x_max > -half and
      z_min < half and z_max > -half and
      y_min < 0 and y_max > -depth
  end

  defp generate_and_cache(%__MODULE__{} = store, 0, {rx, ry, rz} = region, path) do
    base_x = rx * @region_size - 1
    base_y = ry * @region_size - 1
    base_z = rz * @region_size - 1
    half = store.half_m
    depth = store.floor_depth_m

    air_row = :binary.copy(<<0::16-little>>, @extent)
    air_plane = :binary.copy(air_row, @extent)

    cells =
      for lz <- 0..(@extent - 1), into: <<>> do
        wz = base_z + lz

        if wz < -half or wz >= half do
          air_plane
        else
          for ly <- 0..(@extent - 1), into: <<>> do
            wy = base_y + ly

            if wy >= 0 or wy < -depth do
              air_row
            else
              for lx <- 0..(@extent - 1), into: <<>> do
                wx = base_x + lx
                m = cell_material(wx, wy, wz, half, depth)
                <<m::16-little>>
              end
            end
          end
        end
      end

    payload = %Payload{
      level: 0,
      region: region,
      cells: cells,
      records: %{}
    }

    bytes = Payload.encode(payload, %{}, 0, store.content_version)
    atomic_cache_write(path, bytes)
  end

  defp generate_and_cache(%__MODULE__{} = store, level, {rx, ry, rz} = region, path)
       when level in 1..@max_level do
    step = 1 <<< level
    base_cx = rx * @region_size - 1
    base_cy = ry * @region_size - 1
    base_cz = rz * @region_size - 1
    half = store.half_m
    depth = store.floor_depth_m

    air_row = :binary.copy(<<0::16-little>>, @extent)
    air_plane = :binary.copy(air_row, @extent)

    {planes_rev, records, max_ext} =
      Enum.reduce(0..(@extent - 1), {[], %{}, 1}, fn lz, {planes_acc, rec_acc, ext_acc} ->
        cz = base_cz + lz
        z0 = cz * step

        if z0 + step <= -half or z0 >= half do
          {[air_plane | planes_acc], rec_acc, ext_acc}
        else
          {rows_rev, rec_acc, ext_acc} =
            Enum.reduce(0..(@extent - 1), {[], rec_acc, ext_acc}, fn ly,
                                                                     {rows_acc, r_acc, e_acc} ->
              cy = base_cy + ly
              y0 = cy * step

              if y0 + step <= -depth or y0 >= 0 do
                {[air_row | rows_acc], r_acc, e_acc}
              else
                {row_iodata_rev, r_acc, e_acc} =
                  Enum.reduce(0..(@extent - 1), {[], r_acc, e_acc}, fn lx, {c_acc, ra, ea} ->
                    cx = base_cx + lx
                    {mat, skins} = reduced_cell(level, cx, cy, cz, half, depth)

                    {ra, ea} =
                      if Skins.trivial?(skins, mat) do
                        {ra, ea}
                      else
                        {ext, _} = skins
                        {Map.put(ra, {lx, ly, lz}, skins), max(ea, ext)}
                      end

                    {[<<mat::16-little>> | c_acc], ra, ea}
                  end)

                {[IO.iodata_to_binary(Enum.reverse(row_iodata_rev)) | rows_acc], r_acc, e_acc}
              end
            end)

          {[IO.iodata_to_binary(Enum.reverse(rows_rev)) | planes_acc], rec_acc, ext_acc}
        end
      end)

    cells = IO.iodata_to_binary(Enum.reverse(planes_rev))

    payload = %Payload{
      level: level,
      region: region,
      cells: cells,
      records: records,
      map_extent: max_ext
    }

    bytes = Payload.encode(payload, %{}, 0, store.content_version)
    atomic_cache_write(path, bytes)
  end

  defp reduce_octants(level, cx, cy, cz, half_m, depth) do
    children =
      for oct <- 0..7 do
        ox = oct &&& 1
        oy = oct >>> 1 &&& 1
        oz = oct >>> 2 &&& 1
        reduced_cell(level - 1, cx * 2 + ox, cy * 2 + oy, cz * 2 + oz, half_m, depth)
      end

    Reducer.reduce_cell(children, level)
  end

  defp reduce_vertical_uniform(0, y0, depth, ms) do
    m =
      cond do
        y0 >= 0 or y0 < -depth -> @mat_air
        y0 == -1 -> ms
        true -> @mat_stone
      end

    {m, Skins.uniform(m)}
  end

  defp reduce_vertical_uniform(level, y0, depth, ms) when level >= 1 do
    step = 1 <<< level
    y1 = y0 + step

    cond do
      y1 <= -depth or y0 >= 0 ->
        {@mat_air, @air_skins}

      y0 >= -depth and y1 <= -1 ->
        {@mat_stone, @stone_skins}

      true ->
        half_step = step >>> 1
        low = reduce_vertical_uniform(level - 1, y0, depth, ms)
        high = reduce_vertical_uniform(level - 1, y0 + half_step, depth, ms)
        Reducer.reduce_cell([low, low, high, high, low, low, high, high], level)
    end
  end

  # 判断 [x0, x0+step) × [z0, z0+step)（已知严格在 [-half, half)² 内）上的地表材质是否完全一致。
  defp uniform_surface_material(x0, z0, step, half) do
    x1 = x0 + step
    z1 = z0 + step
    overlaps_dais? = x0 < 6 and x1 > -6 and z0 < 6 and z1 > -6
    overlaps_lantern? = overlaps_lantern_axis?(x0, x1) and overlaps_lantern_axis?(z0, z1)

    cond do
      # 1. 完全落在大理石中央台基内（规则最高优先级）
      x0 >= -6 and x1 <= 6 and z0 >= -6 and z1 <= 6 ->
        {:ok, @mat_marble}

      overlaps_dais? or overlaps_lantern? ->
        :mixed

      # 2. 完全落在外围 8m 草地边框内
      x1 <= -half + 8 or x0 >= half - 8 or z1 <= -half + 8 or z0 >= half - 8 ->
        {:ok, @mat_grass}

      # 3. 严格避开草地边框、台基、灯柱，且不跨越任何 16m 石砖分格线（x mod 16 == 0 或 z mod 16 == 0）
      x0 >= -half + 8 and x1 <= half - 8 and z0 >= -half + 8 and z1 <= half - 8 and
        no_grid_line?(x0, x1) and no_grid_line?(z0, z1) ->
        {:ok, @mat_limestone}

      true ->
        :mixed
    end
  end

  defp overlaps_lantern_axis?(a0, a1) do
    # abs(a) in 14..15 等价于 a in -15..-14 或 a in 14..15，即区间 [-15, -13) 与 [14, 16)
    (a0 < -13 and a1 > -15) or (a0 < 16 and a1 > 14)
  end

  defp no_grid_line?(a0, a1) do
    Integer.mod(a0, 16) > 0 and Integer.floor_div(a0, 16) == Integer.floor_div(a1 - 1, 16)
  end

  defp surface_material(wx, wz, half) do
    ax = abs(wx)
    az = abs(wz)

    cond do
      # 中央 12×12 m 大理石广场台基
      wx >= -6 and wx < 6 and wz >= -6 and wz < 6 ->
        @mat_marble

      # 四角 ±15 m 萤石地灯点缀（方便夜间与光照观察）
      ax in 14..15 and az in 14..15 ->
        @mat_glowstone

      # 外缘 8 m 草地边框
      wx < -half + 8 or wx >= half - 8 or wz < -half + 8 or wz >= half - 8 ->
        @mat_grass

      # 每 16 m 石砖分格线
      Integer.mod(wx, 16) == 0 or Integer.mod(wz, 16) == 0 ->
        @mat_stone

      true ->
        @mat_limestone
    end
  end

  @doc "有界存储在显式边界外共用的全空气载荷。"
  def uniform_air_payload(level, region, cv) do
    Codec.encode_payload(level, region, 0, cv, uniform_air_body())
  end

  defp uniform_air_body do
    case :persistent_term.get(@uniform_air_pt_key, :undefined) do
      :undefined ->
        body =
          Payload.encode_terrain_body(%Payload{
            level: 0,
            region: {0, 0, 0},
            cells: :binary.copy(<<0::16-little>>, @extent * @extent * @extent),
            records: %{}
          })

        :persistent_term.put(@uniform_air_pt_key, body)
        body

      body ->
        body
    end
  end

  defp atomic_cache_write(path, bytes) do
    dir = Path.dirname(path)
    tmp = "#{path}.tmp.#{:erlang.unique_integer([:positive, :monotonic])}"

    with :ok <- File.mkdir_p(dir),
         :ok <- File.write(tmp, bytes),
         :ok <- File.rename(tmp, path) do
      {:ok, bytes}
    else
      {:error, reason} ->
        _ = File.rm(tmp)
        {:error, {:cache_write_failed, reason}}
    end
  end

  defp region_path(cache_dir, level, {rx, ry, rz}) do
    Path.join([cache_dir, "L#{level}", "#{rx}_#{ry}_#{rz}.vxr4"])
  end

  defp compute_content_version(size_m, floor_depth_m) do
    <<cv::64-unsigned-little, _::binary>> =
      :crypto.hash(:sha256, "voxim:flat_plaza:v2:#{size_m}:#{floor_depth_m}")

    cv
  end
end
