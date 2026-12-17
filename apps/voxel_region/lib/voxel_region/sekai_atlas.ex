defmodule VoxelRegion.SekaiAtlas do
  @moduledoc """
  分类：全局系统功能。Sekai 宏观地形图集（`.vxatlas` / `.vxat` / `.vxv` / `.vxp`）的读写与有界内存 LRU 缓存（切片 S5+）。

  ## 瓦片格式（`.vxat` v1 & v2）

  每块瓦片覆盖 `tile_size_m × tile_size_m`（默认 `1024 m`），按 `grid_step_m`（默认 `8 m`）角点对齐采样，
  共 `side = tile_size_m / grid_step_m + 1`（默认 `129 × 129 = 16,641` 个采样点），保证跨瓦片双线性插值
  C0 连续零接缝。平面原始通道（Z 主序、X 次序）：

  - **v1（`10 B/采样点`，前向兼容保留）**：
    1. `height_q4`（`i16-little`，1/16 m 高程）
    2. `water_q4`（`i16-little`，1/16 m 水面，`-32768` = 无水）
    3. `biome`（`u8`，生物群落 ID `0..15`）
    4. `rock_province`（`u8`，基岩材质 ID `9..14`）
    5. `forest_density`（`u8`，`0..255`）
    6. `moisture`（`u8`，`0..255`）
    7. `temperature_i8`（`i8`，°C）
    8. `flags`（`u8`，bit0=河 bit1=湖 bit2=海 bit3=海岸崖 bit4=压平 bit5=河谷 bit6=官道 bit7=溪涧）
  - **v2（`12 B/采样点`，在 v1 尾部追加 2 通道）**：
    9. `mineral_pack`（`u8`，低 4 位矿种亲和 `0..7` + 高 4 位成矿品位 `0..15`）
    10. `subsurface_pack`（`u8`，低 4 位喀斯特溶洞孔隙度 `0..15` + 高 4 位次瓦片微起伏权重 `0..15`）

  落盘正文经 OTP 29 原生 `:zstd` 压缩并携带 64 位 SHA-256 截断校验，按 `8×8` 瓦片组打包为
  `shards/a_<sx>_<sz>.vxatlas`（复用 `MmoContracts.WorldPackShard` `"VXFT"` footer + `pread` 随机读）。
  空间分桶矢量（`vectors/v_<bx>_<bz>.vxv`）与放置清单（`placements/p_<bx>_<bz>.vxp`）采用同源
  `:zstd` + 64 位 SHA-256 校验封装，并完整计入图集 `fingerprint`。
  """

  alias MmoContracts.WorldPackShard

  @schema_v1 "voxim-sekai-atlas-v1"
  @schema_v2 "voxim-sekai-atlas-v2"
  @tile_magic "VXAT"
  @vector_magic "VXV1"
  @placement_magic "VXP1"
  @flag_zstd 1
  @header_bytes 32
  @bucket_header_bytes 20
  @shard_span 8
  @default_ram_bytes 128 * 1024 * 1024
  @default_vector_bucket_m 4096
  @hysteresis_num 9
  @hysteresis_den 10
  @no_water_q4 -32_768

  @lru_table :voxel_region_sekai_atlas_lru
  @meta_table :voxel_region_sekai_atlas_meta
  @lock_table :voxel_region_sekai_atlas_lock

  defstruct [
    :dir,
    :atlas_id,
    :fingerprint,
    :tile_version,
    :bytes_per_sample,
    :coordinate_frame,
    :source_fingerprint_hex,
    :anchor_lat_deg,
    :anchor_lon_deg,
    :heading_deg,
    :horizontal_scale,
    :vertical_scale,
    :tile_size_m,
    :grid_step_m,
    :samples_per_side,
    :sea_level_m,
    :tile_min_x,
    :tile_min_z,
    :tile_max_x,
    :tile_max_z,
    :vector_bucket_m,
    :ram_limit_bytes,
    :counters
  ]

  @type t :: %__MODULE__{
          dir: String.t(),
          atlas_id: String.t(),
          fingerprint: String.t(),
          tile_version: 1 | 2,
          bytes_per_sample: 10 | 12,
          coordinate_frame: String.t(),
          source_fingerprint_hex: String.t() | nil,
          anchor_lat_deg: float() | nil,
          anchor_lon_deg: float() | nil,
          heading_deg: float(),
          horizontal_scale: float(),
          vertical_scale: float(),
          tile_size_m: pos_integer(),
          grid_step_m: pos_integer(),
          samples_per_side: pos_integer(),
          sea_level_m: integer(),
          tile_min_x: integer(),
          tile_min_z: integer(),
          tile_max_x: integer(),
          tile_max_z: integer(),
          vector_bucket_m: pos_integer(),
          ram_limit_bytes: pos_integer(),
          counters: :counters.counters_ref()
        }

  @doc "无地表水哨兵值（`i16::MIN`）。"
  @spec no_water_q4() :: integer()
  def no_water_q4, do: @no_water_q4

  @doc "根据瓦片版本号返回单采样点字节数（v1=10 B，v2=12 B）。"
  @spec bytes_per_sample_for_version(1 | 2) :: 10 | 12
  def bytes_per_sample_for_version(1), do: 10
  def bytes_per_sample_for_version(2), do: 12

  @doc "编码单块 `.vxat`（v1=10 B/点，v2=12 B/点）压缩瓦片；自动按字节长度推导版本。"
  @spec encode_tile(
          {integer(), integer()},
          pos_integer(),
          pos_integer(),
          binary(),
          keyword()
        ) :: binary()
  def encode_tile({tx, tz}, grid_step_m, samples_per_side, raw, opts \\ [])
      when is_integer(tx) and is_integer(tz) and is_integer(grid_step_m) and grid_step_m > 0 and
             is_integer(samples_per_side) and samples_per_side >= 2 and is_binary(raw) do
    n = samples_per_side * samples_per_side
    expected_v1 = n * 10
    expected_v2 = n * 12

    tile_version =
      case Keyword.get(opts, :version) do
        nil ->
          cond do
            byte_size(raw) == expected_v2 ->
              2

            byte_size(raw) == expected_v1 ->
              1

            true ->
              raise ArgumentError,
                    "vxat raw size mismatch: got #{byte_size(raw)}, expected #{expected_v1} (v1) or #{expected_v2} (v2)"
          end

        ver when ver in [1, 2] ->
          expected = n * bytes_per_sample_for_version(ver)

          if byte_size(raw) != expected do
            raise ArgumentError,
                  "vxat v#{ver} raw size mismatch: got #{byte_size(raw)}, expected #{expected}"
          end

          ver
      end

    level = Keyword.get(opts, :compression_level, 6)
    hash64 = hash64(raw)
    body = IO.iodata_to_binary(:zstd.compress(raw, %{compressionLevel: level}))

    <<@tile_magic, tile_version::16-little, @flag_zstd::16-little, grid_step_m::16-little,
      samples_per_side::16-little, tx::32-little-signed, tz::32-little-signed,
      byte_size(raw)::32-little, byte_size(body)::32-little, hash64::64-little, body::binary>>
  end

  @doc "解码并校验单块 `.vxat`（v1 或 v2）瓦片，返回 `{:ok, map()}` 或显式错误。"
  @spec decode_tile(binary()) :: {:ok, map()} | {:error, term()}
  def decode_tile(
        <<@tile_magic, version::16-little, flags::16-little, grid_step_m::16-little,
          samples_per_side::16-little, tx::32-little-signed, tz::32-little-signed,
          raw_bytes::32-little, body_bytes::32-little, expected_hash::64-little, body::binary>>
      )
      when version in [1, 2] and grid_step_m > 0 and samples_per_side >= 2 and
             byte_size(body) == body_bytes do
    bps = bytes_per_sample_for_version(version)
    expected_raw = samples_per_side * samples_per_side * bps

    if raw_bytes != expected_raw do
      {:error, :invalid_tile_dimensions}
    else
      with {:ok, raw} <- decompress_tile_body(flags, body, raw_bytes),
           true <- hash64(raw) == expected_hash || {:error, :checksum_mismatch} do
        {:ok,
         %{
           version: version,
           bytes_per_sample: bps,
           tx: tx,
           tz: tz,
           grid_step_m: grid_step_m,
           samples_per_side: samples_per_side,
           raw: raw
         }}
      end
    end
  end

  def decode_tile(bin) when is_binary(bin) and byte_size(bin) < @header_bytes,
    do: {:error, :truncated_tile}

  def decode_tile(_), do: {:error, :invalid_tile_format}

  @doc """
  由回调 `sample_fn.(wx, wz)` 生成完整 `.vxatlas` 图集目录（`manifest.json` + `8×8` `.vxatlas` 分片）。

  `sample_fn.(wx, wz)` 支持两种返回格式：
  - 8 元组（编码为 `.vxat` v1，10 B/点）：`{height_m, water_m_or_nil, biome, rock, forest, moist, temp, flags}`；
  - 10 元组（编码为 `.vxat` v2，12 B/点）：在 8 元组后追加 `mineral_pack` 与 `subsurface_pack`。
  """
  @spec write_from_sampler(String.t(), keyword(), (integer(), integer() -> tuple())) :: {:ok, t()}
  def write_from_sampler(dir, opts, sample_fn) when is_function(sample_fn, 2) do
    tile_size_m = Keyword.get(opts, :tile_size_m, 1024)
    grid_step_m = Keyword.get(opts, :grid_step_m, 8)
    true = rem(tile_size_m, grid_step_m) == 0
    side = div(tile_size_m, grid_step_m) + 1
    sea_level_m = Keyword.get(opts, :sea_level_m, 64)
    atlas_id = Keyword.get(opts, :atlas_id, "sekai-custom")
    {tx_min, tz_min, tx_max, tz_max} = Keyword.fetch!(opts, :tile_grid)
    compression_level = Keyword.get(opts, :compression_level, 6)

    probe = sample_fn.(tx_min * tile_size_m, tz_min * tile_size_m)
    tile_version = if tuple_size(probe) == 10, do: 2, else: 1

    tiles =
      for tz <- tz_min..tz_max, tx <- tx_min..tx_max do
        raw = build_raw_tile(tx, tz, tile_size_m, grid_step_m, side, tile_version, sample_fn)

        vxat =
          encode_tile({tx, tz}, grid_step_m, side, raw,
            version: tile_version,
            compression_level: compression_level
          )

        {{tx, tz}, vxat}
      end

    write_tiles(dir, tiles,
      atlas_id: atlas_id,
      tile_version: tile_version,
      tile_size_m: tile_size_m,
      grid_step_m: grid_step_m,
      sea_level_m: sea_level_m,
      tile_grid: {tx_min, tz_min, tx_max, tz_max},
      coordinate_frame: Keyword.get(opts, :coordinate_frame, "+x_east_+z_south"),
      heading_deg: Keyword.get(opts, :heading_deg, 0.0),
      ram_limit_bytes: Keyword.get(opts, :ram_limit_bytes)
    )
  end

  @doc """
  将 Sekai 仓库 `export_vxatlas` 导出的原始目录（支持 v1 10 B/点 与 v2 12 B/点 + 矢量/放置分桶）
  压缩并打包为 `8×8` `.vxatlas` 分片图集目录（SSOT 归本模块，不让 Sekai 复制压缩与容器代码）。
  """
  @spec pack_raw_export(String.t(), String.t(), keyword()) :: {:ok, t()}
  def pack_raw_export(raw_dir, out_dir, opts \\ []) do
    meta = raw_dir |> Path.join("export_meta.json") |> File.read!() |> Jason.decode!()
    schema = Map.fetch!(meta, "schema")

    tile_version =
      case schema do
        "voxim-sekai-raw-export-v1" -> 1
        "voxim-sekai-raw-export-v2" -> Map.get(meta, "tile_version", 2)
        other -> raise ArgumentError, "unsupported raw export schema: #{inspect(other)}"
      end

    tile_size_m = Map.fetch!(meta, "tile_size_m")
    grid_step_m = Map.fetch!(meta, "grid_step_m")
    side = Map.fetch!(meta, "samples_per_side")
    true = side == div(tile_size_m, grid_step_m) + 1
    sea_level_m = Map.fetch!(meta, "sea_level_m")
    atlas_id = Map.fetch!(meta, "atlas_id")
    [tx_min, tz_min, tx_max, tz_max] = Map.fetch!(meta, "tile_grid")
    compression_level = Keyword.get(opts, :compression_level, 6)
    concurrency = Keyword.get(opts, :concurrency, System.schedulers_online())
    tiles_dir = Path.join(raw_dir, "tiles")

    coords = for tz <- tz_min..tz_max, tx <- tx_min..tx_max, do: {tx, tz}

    tiles =
      coords
      |> Task.async_stream(
        fn {tx, tz} ->
          raw = tiles_dir |> Path.join("t_#{tx}_#{tz}.vxatraw") |> File.read!()

          vxat =
            encode_tile({tx, tz}, grid_step_m, side, raw,
              version: tile_version,
              compression_level: compression_level
            )

          {{tx, tz}, vxat}
        end,
        max_concurrency: concurrency,
        ordered: false,
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, item} -> item end)

    vector_blobs =
      pack_bucket_dir(
        Path.join(raw_dir, "vectors"),
        Path.join(out_dir, "vectors"),
        @vector_magic,
        ".vxv",
        compression_level
      )

    placement_blobs =
      pack_bucket_dir(
        Path.join(raw_dir, "placements"),
        Path.join(out_dir, "placements"),
        @placement_magic,
        ".vxp",
        compression_level
      )

    write_tiles(out_dir, tiles,
      atlas_id: atlas_id,
      tile_version: tile_version,
      tile_size_m: tile_size_m,
      grid_step_m: grid_step_m,
      sea_level_m: sea_level_m,
      tile_grid: {tx_min, tz_min, tx_max, tz_max},
      coordinate_frame: Map.get(meta, "coordinate_frame", "+x_east_+z_south"),
      source_fingerprint_hex: Map.get(meta, "source_fingerprint_hex"),
      anchor_lat_deg: Map.get(meta, "anchor_lat_deg"),
      anchor_lon_deg: Map.get(meta, "anchor_lon_deg"),
      heading_deg: Map.get(meta, "heading_deg", 0.0),
      horizontal_scale: Map.get(meta, "horizontal_scale", 1.0),
      vertical_scale: Map.get(meta, "vertical_scale", 1.0),
      micro_detail_enabled: Map.get(meta, "micro_detail_enabled", false),
      hydro_refinement_enabled: Map.get(meta, "hydro_refinement_enabled", false),
      human_enabled: Map.get(meta, "human_enabled", false),
      minerals_enabled: Map.get(meta, "minerals_enabled", false),
      vector_bucket_m: Map.get(meta, "vector_bucket_m", @default_vector_bucket_m),
      extra_fingerprints: vector_blobs ++ placement_blobs,
      ram_limit_bytes: Keyword.get(opts, :ram_limit_bytes)
    )
  end

  @doc "将已编码的 `{{tx, tz}, vxat_binary}` 集合按 `8×8` 分片写入目录并生成 `manifest.json`。"
  @spec write_tiles(String.t(), [{{integer(), integer()}, binary()}], keyword()) :: {:ok, t()}
  def write_tiles(dir, encoded_tiles, opts) do
    tile_size_m = Keyword.fetch!(opts, :tile_size_m)
    grid_step_m = Keyword.fetch!(opts, :grid_step_m)
    side = div(tile_size_m, grid_step_m) + 1
    sea_level_m = Keyword.get(opts, :sea_level_m, 64)
    atlas_id = Keyword.get(opts, :atlas_id, "sekai-custom")
    tile_version = Keyword.get(opts, :tile_version, infer_tile_version(encoded_tiles))
    bps = bytes_per_sample_for_version(tile_version)
    schema = if tile_version == 2, do: @schema_v2, else: @schema_v1
    {tx_min, tz_min, tx_max, tz_max} = Keyword.fetch!(opts, :tile_grid)
    extra_fingerprints = Keyword.get(opts, :extra_fingerprints, [])

    shards_dir = Path.join(dir, "shards")
    File.mkdir_p!(shards_dir)

    sorted_tiles = Enum.sort_by(encoded_tiles, fn {{tx, tz}, _} -> {tz, tx} end)

    # 确定性计算整个图集的 SHA-256 指纹（元数据 + 全部瓦片 + 矢量/放置分桶摘要）。
    hash_ctx =
      :crypto.hash_init(:sha256)
      |> :crypto.hash_update(schema)
      |> :crypto.hash_update(
        <<tile_version::16-little, tile_size_m::32-little, grid_step_m::32-little,
          sea_level_m::32-little-signed>>
      )
      |> :crypto.hash_update(
        <<tx_min::32-little-signed, tz_min::32-little-signed, tx_max::32-little-signed,
          tz_max::32-little-signed>>
      )

    hash_ctx =
      Enum.reduce(sorted_tiles, hash_ctx, fn {{tx, tz}, vxat}, acc ->
        acc
        |> :crypto.hash_update(
          <<tx::32-little-signed, tz::32-little-signed, byte_size(vxat)::32-little>>
        )
        |> :crypto.hash_update(vxat)
      end)

    fingerprint =
      extra_fingerprints
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.reduce(hash_ctx, fn {rel_name, digest}, acc ->
        acc
        |> :crypto.hash_update(rel_name)
        |> :crypto.hash_update(<<0>>)
        |> :crypto.hash_update(digest)
      end)
      |> :crypto.hash_final()
      |> Base.encode16(case: :lower)

    # 按 8x8 瓦片组写入 .vxatlas 分片（原子 tmp -> rename）。
    sorted_tiles
    |> Enum.group_by(fn {{tx, tz}, _} -> shard_of(tx, tz) end)
    |> Enum.each(fn {{sx, sz}, group} ->
      entries =
        group
        |> Enum.sort_by(fn {{tx, tz}, _} -> {tz, tx} end)
        |> Enum.map(fn {{tx, tz}, vxat} -> %{local_coord: {tx, 0, tz}, payload: vxat} end)

      {:ok, blob} = WorldPackShard.encode(entries)
      target = shard_path(dir, sx, sz)
      tmp = "#{target}.tmp.#{System.unique_integer([:positive])}"
      File.write!(tmp, blob)
      File.rename!(tmp, target)
    end)

    manifest = %{
      "schema" => schema,
      "version" => tile_version,
      "bytes_per_sample" => bps,
      "atlas_id" => atlas_id,
      "fingerprint" => fingerprint,
      "coordinate_frame" => Keyword.get(opts, :coordinate_frame, "+x_east_+z_south"),
      "source_fingerprint_hex" => Keyword.get(opts, :source_fingerprint_hex),
      "anchor_lat_deg" => Keyword.get(opts, :anchor_lat_deg),
      "anchor_lon_deg" => Keyword.get(opts, :anchor_lon_deg),
      "heading_deg" => Keyword.get(opts, :heading_deg, 0.0) * 1.0,
      "horizontal_scale" => Keyword.get(opts, :horizontal_scale, 1.0) * 1.0,
      "vertical_scale" => Keyword.get(opts, :vertical_scale, 1.0) * 1.0,
      "micro_detail_enabled" => Keyword.get(opts, :micro_detail_enabled, tile_version == 2),
      "hydro_refinement_enabled" =>
        Keyword.get(opts, :hydro_refinement_enabled, tile_version == 2),
      "human_enabled" => Keyword.get(opts, :human_enabled, false),
      "minerals_enabled" => Keyword.get(opts, :minerals_enabled, false),
      "vector_bucket_m" => Keyword.get(opts, :vector_bucket_m, @default_vector_bucket_m),
      "tile_size_m" => tile_size_m,
      "grid_step_m" => grid_step_m,
      "samples_per_side" => side,
      "sea_level_m" => sea_level_m,
      "tile_grid" => [tx_min, tz_min, tx_max, tz_max]
    }

    manifest_path = Path.join(dir, "manifest.json")
    tmp_manifest = "#{manifest_path}.tmp.#{System.unique_integer([:positive])}"
    File.write!(tmp_manifest, Jason.encode!(manifest, pretty: true))
    File.rename!(tmp_manifest, manifest_path)

    open(dir, ram_limit_bytes: Keyword.get(opts, :ram_limit_bytes))
  end

  @doc "打开一个 `.vxatlas` 图集目录（兼容 v1 与 v2），读取并校验 `manifest.json`。"
  @spec open(String.t(), keyword()) :: {:ok, t()} | {:error, term()}
  def open(dir, opts \\ []) do
    manifest_path = Path.join(dir, "manifest.json")

    with {:ok, raw} <- File.read(manifest_path),
         {:ok, m} <- Jason.decode(raw),
         schema when schema in [@schema_v1, @schema_v2] <- Map.get(m, "schema"),
         version when version in [1, 2] <- Map.get(m, "version"),
         tile_size_m when is_integer(tile_size_m) and tile_size_m > 0 <- Map.get(m, "tile_size_m"),
         grid_step_m when is_integer(grid_step_m) and grid_step_m > 0 <- Map.get(m, "grid_step_m"),
         0 <- rem(tile_size_m, grid_step_m),
         [tx_min, tz_min, tx_max, tz_max]
         when is_integer(tx_min) and is_integer(tz_min) and is_integer(tx_max) and
                is_integer(tz_max) and tx_min <= tx_max and tz_min <= tz_max <-
           Map.get(m, "tile_grid"),
         fingerprint when is_binary(fingerprint) and byte_size(fingerprint) > 0 <-
           Map.get(m, "fingerprint") do
      ensure_tables()

      ram_limit =
        case Keyword.get(opts, :ram_limit_bytes) do
          nil -> Application.get_env(:voxel_region, :sekai_atlas_ram_bytes, @default_ram_bytes)
          value when is_integer(value) and value > 0 -> value
        end

      side = div(tile_size_m, grid_step_m) + 1
      bps = bytes_per_sample_for_version(version)
      # counters: 1=hits, 2=misses, 3=evictions, 4=access_seq
      counters = :counters.new(4, [:atomics])

      {:ok,
       %__MODULE__{
         dir: Path.expand(dir),
         atlas_id: Map.get(m, "atlas_id", "sekai"),
         fingerprint: fingerprint,
         tile_version: version,
         bytes_per_sample: bps,
         coordinate_frame: Map.get(m, "coordinate_frame", "+x_east_+z_south"),
         source_fingerprint_hex: Map.get(m, "source_fingerprint_hex"),
         anchor_lat_deg: to_opt_float(Map.get(m, "anchor_lat_deg")),
         anchor_lon_deg: to_opt_float(Map.get(m, "anchor_lon_deg")),
         heading_deg: to_float(Map.get(m, "heading_deg"), 0.0),
         horizontal_scale: to_float(Map.get(m, "horizontal_scale"), 1.0),
         vertical_scale: to_float(Map.get(m, "vertical_scale"), 1.0),
         tile_size_m: tile_size_m,
         grid_step_m: grid_step_m,
         samples_per_side: side,
         sea_level_m: Map.get(m, "sea_level_m", 64),
         tile_min_x: tx_min,
         tile_min_z: tz_min,
         tile_max_x: tx_max,
         tile_max_z: tz_max,
         vector_bucket_m: Map.get(m, "vector_bucket_m", @default_vector_bucket_m),
         ram_limit_bytes: ram_limit,
         counters: counters
       }}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_atlas_manifest}
    end
  end

  @doc "按图集边界将任意世界米范围 `(min_x..max_x, min_z..max_z)` 涉及的全部瓦片从有界 RAM LRU 取出。"
  @spec fetch_tiles_for_box(t(), {integer(), integer()}, {integer(), integer()}) ::
          {:ok, [{{integer(), integer()}, binary()}]} | {:error, term()}
  def fetch_tiles_for_box(%__MODULE__{} = atlas, {min_x, max_x}, {min_z, max_z}) do
    ts = atlas.tile_size_m

    tx_lo = clamp(Integer.floor_div(min_x, ts), atlas.tile_min_x, atlas.tile_max_x)
    tx_hi = clamp(Integer.floor_div(max_x, ts), atlas.tile_min_x, atlas.tile_max_x)
    tz_lo = clamp(Integer.floor_div(min_z, ts), atlas.tile_min_z, atlas.tile_max_z)
    tz_hi = clamp(Integer.floor_div(max_z, ts), atlas.tile_min_z, atlas.tile_max_z)

    coords = for tz <- tz_lo..tz_hi, tx <- tx_lo..tx_hi, do: {tx, tz}
    protected = MapSet.new(coords)

    Enum.reduce_while(coords, {:ok, []}, fn coord, {:ok, acc} ->
      case fetch_tile(atlas, coord, protected) do
        {:ok, raw} -> {:cont, {:ok, [{coord, raw} | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      {:error, _} = err -> err
    end
  end

  @doc "取单块已解压瓦片（优先命中 ETS 有界 RAM LRU，未命中则 `pread` 分片并写入 LRU）。"
  @spec fetch_tile(t(), {integer(), integer()}, MapSet.t()) :: {:ok, binary()} | {:error, term()}
  def fetch_tile(%__MODULE__{} = atlas, {_tx, _tz} = coord, protected \\ MapSet.new()) do
    ensure_tables()
    key = {atlas.dir, coord}

    case :ets.lookup(@lru_table, key) do
      [{^key, raw, _size, _seq}] ->
        seq = next_seq(atlas)
        :counters.add(atlas.counters, 1, 1)
        :ets.update_element(@lru_table, key, {4, seq})
        {:ok, raw}

      [] ->
        :counters.add(atlas.counters, 2, 1)

        with {:ok, raw} <- load_tile_from_disk(atlas, coord) do
          put_in_lru(atlas, coord, raw, MapSet.put(protected, coord))
          {:ok, raw}
        end
    end
  end

  @doc "读取指定空间桶 `{bx, bz}` 的矢量数据（河网/溪涧/官道/湖泊）；缺桶返回 `{:ok, nil}`，损坏显式报错。"
  @spec fetch_vector_bucket(t(), {integer(), integer()}) :: {:ok, map() | nil} | {:error, term()}
  def fetch_vector_bucket(%__MODULE__{} = atlas, {bx, bz})
      when is_integer(bx) and is_integer(bz) do
    read_bucket_file(Path.join([atlas.dir, "vectors", "v_#{bx}_#{bz}.vxv"]), @vector_magic)
  end

  @doc "读取覆盖世界米范围 `(min_x..max_x, min_z..max_z)` 的全部空间矢量桶。"
  @spec fetch_vectors_for_box(t(), {integer(), integer()}, {integer(), integer()}) ::
          {:ok, [map()]} | {:error, term()}
  def fetch_vectors_for_box(%__MODULE__{} = atlas, {min_x, max_x}, {min_z, max_z}) do
    fetch_buckets_for_box(atlas, {min_x, max_x}, {min_z, max_z}, &fetch_vector_bucket/2)
  end

  @doc "读取指定空间桶 `{bx, bz}` 的放置清单（聚落/山口/矿床热点）；缺桶返回 `{:ok, nil}`，损坏显式报错。"
  @spec fetch_placement_bucket(t(), {integer(), integer()}) ::
          {:ok, map() | nil} | {:error, term()}
  def fetch_placement_bucket(%__MODULE__{} = atlas, {bx, bz})
      when is_integer(bx) and is_integer(bz) do
    read_bucket_file(Path.join([atlas.dir, "placements", "p_#{bx}_#{bz}.vxp"]), @placement_magic)
  end

  @doc "读取覆盖世界米范围 `(min_x..max_x, min_z..max_z)` 的全部空间放置清单桶。"
  @spec fetch_placements_for_box(t(), {integer(), integer()}, {integer(), integer()}) ::
          {:ok, [map()]} | {:error, term()}
  def fetch_placements_for_box(%__MODULE__{} = atlas, {min_x, max_x}, {min_z, max_z}) do
    fetch_buckets_for_box(atlas, {min_x, max_x}, {min_z, max_z}, &fetch_placement_bucket/2)
  end

  @doc "查询当前图集在内存 LRU 中的占用、命中与淘汰统计。"
  @spec ram_stats(t()) :: map()
  def ram_stats(%__MODULE__{} = atlas) do
    ensure_tables()
    entries = list_atlas_entries(atlas.dir)
    bytes = Enum.reduce(entries, 0, fn {_coord, size, _seq}, acc -> acc + size end)

    %{
      tiles: length(entries),
      bytes: bytes,
      limit_bytes: atlas.ram_limit_bytes,
      hits: :counters.get(atlas.counters, 1),
      misses: :counters.get(atlas.counters, 2),
      evictions: :counters.get(atlas.counters, 3)
    }
  end

  @doc "清空指定图集在 ETS 中的全部内存缓存（用于冷重启或测试隔离）。"
  @spec reset_ram_cache(t() | String.t()) :: :ok
  def reset_ram_cache(%__MODULE__{dir: dir}), do: reset_ram_cache(dir)

  def reset_ram_cache(dir) when is_binary(dir) do
    ensure_tables()
    expanded = Path.expand(dir)

    with_lock(expanded, fn ->
      :ets.select_delete(@lru_table, [{{{expanded, :_}, :_, :_, :_}, [], [true]}])
      :ets.delete(@meta_table, {:bytes, expanded})
      :ok
    end)
  end

  @doc "瓦片所在 `8×8` 分片坐标。"
  @spec shard_of(integer(), integer()) :: {integer(), integer()}
  def shard_of(tx, tz),
    do: {Integer.floor_div(tx, @shard_span), Integer.floor_div(tz, @shard_span)}

  @doc "分片文件路径。"
  @spec shard_path(String.t(), integer(), integer()) :: String.t()
  def shard_path(dir, sx, sz), do: Path.join([dir, "shards", "a_#{sx}_#{sz}.vxatlas"])

  @doc "松散瓦片回退路径。"
  @spec loose_tile_path(String.t(), integer(), integer()) :: String.t()
  def loose_tile_path(dir, tx, tz), do: Path.join([dir, "tiles", "t_#{tx}_#{tz}.vxat"])

  @doc "编码单份矢量或放置桶（魔数 + `:zstd` + 64 位 SHA-256 校验）。"
  @spec encode_bucket_blob(binary(), binary(), integer()) :: binary()
  def encode_bucket_blob(magic, json_bytes, compression_level \\ 6)
      when byte_size(magic) == 4 and is_binary(json_bytes) do
    hash64 = hash64(json_bytes)
    body = IO.iodata_to_binary(:zstd.compress(json_bytes, %{compressionLevel: compression_level}))

    <<magic::binary-size(4), byte_size(json_bytes)::32-little, byte_size(body)::32-little,
      hash64::64-little, body::binary>>
  end

  @doc "解码并校验单份矢量或放置桶。"
  @spec decode_bucket_blob(binary(), binary()) :: {:ok, map()} | {:error, term()}
  def decode_bucket_blob(
        <<magic::binary-size(4), raw_bytes::32-little, body_bytes::32-little,
          expected_hash::64-little, body::binary>>,
        expected_magic
      )
      when magic == expected_magic and byte_size(body) == body_bytes do
    with {:ok, raw} <- decompress_tile_body(@flag_zstd, body, raw_bytes),
         true <- hash64(raw) == expected_hash || {:error, :bucket_checksum_mismatch},
         {:ok, decoded} <- Jason.decode(raw) do
      {:ok, decoded}
    else
      {:error, _} = err -> err
      _ -> {:error, :invalid_bucket_json}
    end
  end

  def decode_bucket_blob(bin, _expected_magic)
      when is_binary(bin) and byte_size(bin) < @bucket_header_bytes,
      do: {:error, :truncated_bucket}

  def decode_bucket_blob(_, _), do: {:error, :invalid_bucket_format}

  # ---------------------------------------------------------------------------
  # 内部实现
  # ---------------------------------------------------------------------------

  defp fetch_buckets_for_box(%__MODULE__{} = atlas, {min_x, max_x}, {min_z, max_z}, fetch_fn) do
    bs = atlas.vector_bucket_m
    bx_lo = Integer.floor_div(min_x, bs)
    bx_hi = Integer.floor_div(max_x, bs)
    bz_lo = Integer.floor_div(min_z, bs)
    bz_hi = Integer.floor_div(max_z, bs)

    coords = for bz <- bz_lo..bz_hi, bx <- bx_lo..bx_hi, do: {bx, bz}

    Enum.reduce_while(coords, {:ok, []}, fn coord, {:ok, acc} ->
      case fetch_fn.(atlas, coord) do
        {:ok, nil} -> {:cont, {:ok, acc}}
        {:ok, payload} -> {:cont, {:ok, [payload | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      {:error, _} = err -> err
    end
  end

  defp pack_bucket_dir(src_dir, dst_dir, magic, ext, compression_level) do
    if File.dir?(src_dir) do
      files = src_dir |> Path.join("*.json") |> Path.wildcard() |> Enum.sort()

      if files != [] do
        File.mkdir_p!(dst_dir)
      end

      Enum.map(files, fn src_path ->
        raw = File.read!(src_path)
        blob = encode_bucket_blob(magic, raw, compression_level)
        base = Path.basename(src_path, ".json") <> ext
        target = Path.join(dst_dir, base)
        tmp = "#{target}.tmp.#{System.unique_integer([:positive])}"
        File.write!(tmp, blob)
        File.rename!(tmp, target)
        {Path.basename(dst_dir) <> "/" <> base, :crypto.hash(:sha256, blob)}
      end)
    else
      []
    end
  end

  defp read_bucket_file(path, expected_magic) do
    case File.read(path) do
      {:ok, bin} -> decode_bucket_blob(bin, expected_magic)
      {:error, :enoent} -> {:ok, nil}
      {:error, reason} -> {:error, {:bucket_read_failed, path, reason}}
    end
  end

  defp infer_tile_version([{_coord, <<@tile_magic, ver::16-little, _::binary>>} | _])
       when ver in [1, 2],
       do: ver

  defp infer_tile_version(_), do: 1

  defp to_opt_float(nil), do: nil
  defp to_opt_float(v) when is_number(v), do: v * 1.0
  defp to_opt_float(_), do: nil

  defp to_float(v, _default) when is_number(v), do: v * 1.0
  defp to_float(_, default), do: default

  defp load_tile_from_disk(%__MODULE__{} = atlas, {tx, tz}) do
    {sx, sz} = shard_of(tx, tz)
    spath = shard_path(atlas.dir, sx, sz)

    bytes_result =
      case WorldPackShard.fetch_file(spath, {tx, 0, tz}) do
        {:ok, bytes} ->
          {:ok, bytes}

        {:error, reason} when reason in [:enoent, :not_found] ->
          case File.read(loose_tile_path(atlas.dir, tx, tz)) do
            {:ok, bytes} -> {:ok, bytes}
            {:error, :enoent} -> {:error, {:tile_missing, {tx, tz}}}
            {:error, other} -> {:error, {:tile_read_failed, other}}
          end

        {:error, reason} ->
          {:error, {:invalid_atlas_shard, spath, reason}}
      end

    with {:ok, bytes} <- bytes_result,
         {:ok, decoded} <- decode_tile(bytes),
         true <-
           (decoded.version == atlas.tile_version and
              decoded.tx == tx and decoded.tz == tz and
              decoded.grid_step_m == atlas.grid_step_m and
              decoded.samples_per_side == atlas.samples_per_side) ||
             {:error, :tile_metadata_mismatch} do
      {:ok, decoded.raw}
    end
  end

  defp put_in_lru(%__MODULE__{} = atlas, coord, raw, protected) do
    size = byte_size(raw)
    seq = next_seq(atlas)
    key = {atlas.dir, coord}

    with_lock(atlas.dir, fn ->
      prev_size =
        case :ets.lookup(@lru_table, key) do
          [{^key, _old, old_size, _old_seq}] -> old_size
          [] -> 0
        end

      :ets.insert(@lru_table, {key, raw, size, seq})

      total =
        case :ets.lookup(@meta_table, {:bytes, atlas.dir}) do
          [{{:bytes, _}, current}] -> current - prev_size + size
          [] -> size
        end

      final_total =
        if total > atlas.ram_limit_bytes do
          target = max(div(atlas.ram_limit_bytes * @hysteresis_num, @hysteresis_den), size)
          evict_coldest(atlas, total, target, protected)
        else
          total
        end

      :ets.insert(@meta_table, {{:bytes, atlas.dir}, max(final_total, 0)})
      :ok
    end)
  end

  defp evict_coldest(%__MODULE__{} = atlas, total, target, protected) do
    atlas.dir
    |> list_atlas_entries()
    |> Enum.reject(fn {coord, _size, _seq} -> MapSet.member?(protected, coord) end)
    |> Enum.sort_by(fn {_coord, _size, seq} -> seq end)
    |> Enum.reduce_while(total, fn {coord, size, _seq}, acc ->
      if acc <= target do
        {:halt, acc}
      else
        :ets.delete(@lru_table, {atlas.dir, coord})
        :counters.add(atlas.counters, 3, 1)
        {:cont, acc - size}
      end
    end)
  end

  defp list_atlas_entries(dir) do
    :ets.select(@lru_table, [
      {{{dir, :"$1"}, :_, :"$2", :"$3"}, [], [{{:"$1", :"$2", :"$3"}}]}
    ])
  end

  defp build_raw_tile(tx, tz, tile_size_m, grid_step_m, side, tile_version, sample_fn) do
    n = side * side
    heights = :array.new(n, default: 0)
    waters = :array.new(n, default: @no_water_q4)
    biomes = :array.new(n, default: 0)
    rocks = :array.new(n, default: 11)
    forests = :array.new(n, default: 0)
    moistures = :array.new(n, default: 128)
    temps = :array.new(n, default: 12)
    flags = :array.new(n, default: 0)
    minerals = :array.new(n, default: 0)
    subsurfaces = :array.new(n, default: 0)

    {heights, waters, biomes, rocks, forests, moistures, temps, flags, minerals, subsurfaces} =
      Enum.reduce(
        0..(side - 1),
        {heights, waters, biomes, rocks, forests, moistures, temps, flags, minerals, subsurfaces},
        fn gz, acc_z ->
          wz = tz * tile_size_m + gz * grid_step_m

          Enum.reduce(
            0..(side - 1),
            acc_z,
            fn gx, {h_a, w_a, b_a, r_a, f_a, m_a, t_a, fl_a, min_a, sub_a} ->
              wx = tx * tile_size_m + gx * grid_step_m
              idx = gz * side + gx

              {h_m, w_m, bio, rock, forest, moist, temp, fl, min_p, sub_p} =
                case sample_fn.(wx, wz) do
                  {h_m, w_m, bio, rock, forest, moist, temp, fl} ->
                    {h_m, w_m, bio, rock, forest, moist, temp, fl, 0, 0}

                  {h_m, w_m, bio, rock, forest, moist, temp, fl, min_p, sub_p} ->
                    {h_m, w_m, bio, rock, forest, moist, temp, fl, min_p, sub_p}
                end

              hq = clamp(round(h_m * 16.0), -32_767, 32_767)

              wq =
                case w_m do
                  nil -> @no_water_q4
                  val -> clamp(round(val * 16.0), -32_767, 32_767)
                end

              {
                :array.set(idx, hq, h_a),
                :array.set(idx, wq, w_a),
                :array.set(idx, clamp(bio, 0, 255), b_a),
                :array.set(idx, clamp(rock, 0, 255), r_a),
                :array.set(idx, clamp(forest, 0, 255), f_a),
                :array.set(idx, clamp(moist, 0, 255), m_a),
                :array.set(idx, clamp(temp, -128, 127), t_a),
                :array.set(idx, clamp(fl, 0, 255), fl_a),
                :array.set(idx, clamp(min_p, 0, 255), min_a),
                :array.set(idx, clamp(sub_p, 0, 255), sub_a)
              }
            end
          )
        end
      )

    h_bin = for i <- 0..(n - 1), into: <<>>, do: <<:array.get(i, heights)::16-little-signed>>
    w_bin = for i <- 0..(n - 1), into: <<>>, do: <<:array.get(i, waters)::16-little-signed>>
    b_bin = for i <- 0..(n - 1), into: <<>>, do: <<:array.get(i, biomes)::8>>
    r_bin = for i <- 0..(n - 1), into: <<>>, do: <<:array.get(i, rocks)::8>>
    f_bin = for i <- 0..(n - 1), into: <<>>, do: <<:array.get(i, forests)::8>>
    m_bin = for i <- 0..(n - 1), into: <<>>, do: <<:array.get(i, moistures)::8>>
    t_bin = for i <- 0..(n - 1), into: <<>>, do: <<:array.get(i, temps)::8-signed>>
    fl_bin = for i <- 0..(n - 1), into: <<>>, do: <<:array.get(i, flags)::8>>

    base =
      <<h_bin::binary, w_bin::binary, b_bin::binary, r_bin::binary, f_bin::binary, m_bin::binary,
        t_bin::binary, fl_bin::binary>>

    if tile_version == 2 do
      min_bin = for i <- 0..(n - 1), into: <<>>, do: <<:array.get(i, minerals)::8>>
      sub_bin = for i <- 0..(n - 1), into: <<>>, do: <<:array.get(i, subsurfaces)::8>>
      <<base::binary, min_bin::binary, sub_bin::binary>>
    else
      base
    end
  end

  defp decompress_tile_body(0, body, raw_bytes) when byte_size(body) == raw_bytes, do: {:ok, body}
  defp decompress_tile_body(0, _body, _raw_bytes), do: {:error, :raw_size_mismatch}

  defp decompress_tile_body(@flag_zstd, body, raw_bytes) do
    try do
      raw = IO.iodata_to_binary(:zstd.decompress(body))
      if byte_size(raw) == raw_bytes, do: {:ok, raw}, else: {:error, :decompressed_size_mismatch}
    rescue
      _ -> {:error, :zstd_decompress_failed}
    catch
      _, _ -> {:error, :zstd_decompress_failed}
    end
  end

  defp decompress_tile_body(_, _, _), do: {:error, :unsupported_tile_flags}

  defp hash64(raw) do
    <<h::64-little, _::binary>> = :crypto.hash(:sha256, raw)
    h
  end

  defp next_seq(%__MODULE__{counters: counters}) do
    :counters.add(counters, 4, 1)
    :counters.get(counters, 4)
  end

  defp clamp(v, lo, hi), do: v |> max(lo) |> min(hi)

  @doc "确保图集 ETS 缓存与锁表已创建；建议由长生命周期监督进程调用，避免短命任务退出销毁表。"
  @spec ensure_tables() :: :ok
  def ensure_tables do
    Enum.each(
      [
        {@lru_table, [:named_table, :set, :public, {:read_concurrency, true}]},
        {@meta_table, [:named_table, :set, :public, {:read_concurrency, true}]},
        {@lock_table, [:named_table, :set, :public]}
      ],
      fn {table, opts} ->
        if :ets.whereis(table) == :undefined do
          try do
            :ets.new(table, opts)
          rescue
            ArgumentError -> :ok
          end
        end
      end
    )

    :ok
  end

  defp with_lock(dir, fun) do
    if :ets.insert_new(@lock_table, {dir, self()}) do
      try do
        fun.()
      after
        :ets.delete(@lock_table, dir)
      end
    else
      Process.sleep(1)
      with_lock(dir, fun)
    end
  end
end
