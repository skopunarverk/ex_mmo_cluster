defmodule VoxelRegion.FlatStore do
  @moduledoc """
  分类：全局系统功能（沙盒有限边界平地广场模板的确定性体素基底来源，S2）。

  遵循与 `VoxelRegion.GeneratedStore` / `VoxelRegion.FloatingIslandStore` 完全相同的 `World` `source` 契约：
  - `open/1`、`content_version/1`、`world_dir/1`、`read/3`、`ensure/3`、`generated/1`；
  - 默认 `256 m × 256 m`、厚 `16 m`（`y ∈ [-16, -1]`，地表顶面严格落在 `Y = 0.0 m`），
    因厚度与边长均为 2 的幂且对齐至 `[-16, 0)`，L0–L4 全级粗层与 `VoxelRegion.Reducer`（`ReduceBlockV1`）严丝合缝；
  - 广场美学采用欧式奇幻石砌冒险广场（石灰岩 `10` 主面 + 每 16 m 花岗/石砖 `11` 区块标尺线 + 外圈草地 `1` +
    中央大理石 `14` 圆台与四角萤石 `23` 灯柱 + 地下石基 `11`）；
  - 与广场包围盒完全不相交的 region 直接 O(1) 合成均匀空气载荷，零磁盘 I/O；仅相交的少量 `:mixed` region 落盘缓存。
  """

  import Bitwise
  alias MmoContracts.Voxel.{Codec, Payload}
  alias VoxelRegion.FloatingIslandNative

  @identity_schema "voxim-flat-plaza-content-version-md5-64-v1"
  @region_size 64
  @extent 66
  @default_size_m 256
  @default_floor_depth_m 16

  @mat_air 0
  @mat_grass 1
  @mat_limestone 10
  @mat_stone 11
  @mat_marble 14
  @mat_glowstone 23

  @doc """
  打开有限平地广场基底存储。

  必填选项：`:root`（存储根目录）；
  可选选项：`:size_m`（广场边长米，正偶数，默认 256）、`:floor_depth_m`（地下厚度米，正整数，默认 16）。
  """
  @spec open(keyword()) :: {:ok, map()} | {:error, term()}
  def open(opts) when is_list(opts) do
    root = Keyword.fetch!(opts, :root)
    size_m = Keyword.get(opts, :size_m, @default_size_m)
    floor_depth_m = Keyword.get(opts, :floor_depth_m, @default_floor_depth_m)

    if is_integer(size_m) and size_m > 0 and rem(size_m, 2) == 0 and
         is_integer(floor_depth_m) and floor_depth_m > 0 do
      half = div(size_m, 2)
      version = compute_content_version(size_m, floor_depth_m)
      world_dir = Path.join(root, hex(version))
      File.mkdir_p!(world_dir)

      {:ok,
       %{
         root: root,
         content_version: version,
         world_dir: world_dir,
         size_m: size_m,
         half: half,
         floor_depth_m: floor_depth_m,
         generations: :counters.new(1, [])
       }}
    else
      {:error, :invalid_flat_template}
    end
  end

  @doc "返回确定性 64 位内容版本（与主世界、浮空岛正交不撞号）。"
  @spec compute_content_version(pos_integer(), pos_integer()) :: non_neg_integer()
  def compute_content_version(size_m, floor_depth_m) do
    bytes =
      IO.iodata_to_binary([
        @identity_schema,
        <<0>>,
        <<size_m::32-little-signed, floor_depth_m::32-little-signed>>
      ])

    <<version::64-little, _::binary>> = :crypto.hash(:md5, bytes)
    version
  end

  @doc "返回 store 内容版本号。"
  def content_version(store), do: store.content_version

  @doc "返回 store 版本目录。"
  def world_dir(store), do: store.world_dir

  @doc "已生成非均匀 region 计数。"
  def generated(store), do: :counters.get(store.generations, 1)

  @doc "十六进制 16 字符版本号。"
  def hex(version), do: Base.encode16(<<version::64>>, case: :lower)

  @doc "读取任意层（L0..L5）region 载荷：纯空气 region O(1) 零盘合成，相交 region 读磁盘缓存或按需生成。"
  def read(store, level, {_, _, _} = region) do
    if intersects_plaza?(store, level, region) do
      path = region_path(store, level, region)

      case File.read(path) do
        {:ok, bytes} -> read_cached(bytes, store.content_version, level, region)
        {:error, :enoent} -> generate_and_cache(store, path, level, region)
        {:error, reason} -> {:error, {:cache_read_failed, reason}}
      end
    else
      bytes =
        Codec.encode_payload(
          level,
          region,
          0,
          store.content_version,
          FloatingIslandNative.uniform_body(level, @mat_air)
        )

      {:ok, header} = Codec.decode_payload_header(bytes)
      {:ok, bytes, header}
    end
  end

  @doc "预备 region（纯空气立即 `:ok`，相交 region 缺缓存则生成落盘）。"
  def ensure(store, level, {_, _, _} = region) do
    if not intersects_plaza?(store, level, region) do
      :ok
    else
      path = region_path(store, level, region)

      if File.exists?(path) do
        :ok
      else
        with {:ok, _bytes, _header} <- generate_and_cache(store, path, level, region), do: :ok
      end
    end
  end

  @doc "纯函数判定 L0 广场表面格材质（单测与生成共用）。"
  @spec surface_material(integer(), integer(), pos_integer()) :: non_neg_integer()
  def surface_material(x, z, half) do
    cond do
      abs(x) == 4 and abs(z) == 4 ->
        @mat_glowstone

      abs(x) <= 4 and abs(z) <= 4 ->
        @mat_marble

      half > 48 and (abs(x) >= half - 24 or abs(z) >= half - 24) ->
        @mat_grass

      Integer.mod(x, 16) == 0 or Integer.mod(z, 16) == 0 ->
        @mat_stone

      true ->
        @mat_limestone
    end
  end

  # ---- 内部几何与缓存实现

  defp intersects_plaza?(store, level, {rx, ry, rz}) do
    step = 1 <<< level
    half = store.half
    depth = store.floor_depth_m

    x0 = (rx * @region_size - 1) * step
    x1 = (rx * @region_size + @region_size) * step + (step - 1)
    y0 = (ry * @region_size - 1) * step
    y1 = (ry * @region_size + @region_size) * step + (step - 1)
    z0 = (rz * @region_size - 1) * step
    z1 = (rz * @region_size + @region_size) * step + (step - 1)

    x1 >= -half and x0 <= half - 1 and
      y1 >= -depth and y0 <= -1 and
      z1 >= -half and z0 <= half - 1
  end

  defp generate_and_cache(store, path, level, {rx, ry, rz} = region) do
    :counters.add(store.generations, 1, 1)
    step = 1 <<< level
    half = store.half
    depth = store.floor_depth_m
    ox = rx * @region_size - 1
    oy = ry * @region_size - 1
    oz = rz * @region_size - 1

    # 按 Payload 约定：66³ u16 LE，x 最快（z 外层、y 中层、x 内层）。
    # 对完全在广场 Y 范围外或 Z 范围外的整行/整面直接复制全零切片，避免无谓循环。
    zero_row = :binary.copy(<<0, 0>>, @extent)
    zero_plane = :binary.copy(zero_row, @extent)
    min_solid_vol = div(5 * step * step * step + 7, 8)

    cells =
      for dz <- 0..(@extent - 1), into: <<>> do
        wz0 = (oz + dz) * step
        wz1 = wz0 + step - 1
        ov_z = overlap(wz0, wz1, -half, half - 1)

        if ov_z == 0 do
          zero_plane
        else
          for dy <- 0..(@extent - 1), into: <<>> do
            wy0 = (oy + dy) * step
            wy1 = wy0 + step - 1
            ov_y = overlap(wy0, wy1, -depth, -1)

            if ov_y == 0 do
              zero_row
            else
              top_layer? = wy1 >= -1
              mid_z = wz0 + div(step, 2)

              for dx <- 0..(@extent - 1), into: <<>> do
                wx0 = (ox + dx) * step
                wx1 = wx0 + step - 1
                ov_x = overlap(wx0, wx1, -half, half - 1)

                mat =
                  if ov_x * ov_y * ov_z >= min_solid_vol do
                    if top_layer?,
                      do: surface_material(wx0 + div(step, 2), mid_z, half),
                      else: @mat_stone
                  else
                    @mat_air
                  end

                <<mat::16-little>>
              end
            end
          end
        end
      end

    payload = %Payload{level: level, region: region, cells: cells}
    bytes = Payload.encode(payload, %{}, 0, store.content_version)

    File.mkdir_p!(Path.dirname(path))
    tmp = path <> ".#{System.pid()}.#{System.unique_integer([:positive, :monotonic])}.tmp"
    File.write!(tmp, bytes)

    case File.ln(tmp, path) do
      :ok ->
        File.rm!(tmp)
        {:ok, header} = Codec.decode_payload_header(bytes)
        {:ok, bytes, header}

      {:error, :eexist} ->
        File.rm!(tmp)

        case File.read(path) do
          {:ok, published} -> read_cached(published, store.content_version, level, region)
          {:error, reason} -> {:error, {:cache_read_failed, reason}}
        end

      {:error, reason} ->
        File.rm(tmp)
        {:error, {:cache_publish_failed, reason}}
    end
  end

  defp overlap(a0, a1, b0, b1) do
    lo = max(a0, b0)
    hi = min(a1, b1)
    if hi >= lo, do: hi - lo + 1, else: 0
  end

  defp region_path(store, level, {rx, ry, rz}) do
    Path.join([store.world_dir, "L#{level}", "r_#{rx}_#{ry}_#{rz}.vxr4"])
  end

  defp read_cached(bytes, version, level, region) do
    try do
      with {:ok, header, _raw} <- Codec.decode_payload_body(bytes),
           true <-
             header.level == level and header.region == region and
               header.content_version == version do
        {:ok, bytes, header}
      else
        _ -> {:error, :invalid_cache}
      end
    rescue
      ErlangError -> {:error, :invalid_cache}
    end
  end
end
