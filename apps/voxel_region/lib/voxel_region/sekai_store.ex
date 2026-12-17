defmodule VoxelRegion.SekaiStore do
  @moduledoc """
  分类：全局系统功能。Sekai 宏观图集（`.vxatlas`）驱动的权威基底存储（切片 S5）。

  遵循与 `VoxelRegion.GeneratedStore` / `VoxelRegion.FloatingIslandStore` 完全一致的 `World` `source` 契约：
  - `open/1`、`content_version/1`、`world_dir/1`、`read/3`、`ensure/3`、`generated/1`、`classify/3`、`columns/2`、`bake/2`；
  - 宏观地形/水系/群落/岩带/林密/压平掩码全部来自 `VoxelRegion.SekaiAtlas`（ETS 有界内存 LRU，默认 `<= 128 MiB`）；
  - 局部体素与多层表皮归约由 `VoxelRegion.SekaiNative`（独立 `voxim_sekai_synth` NIF）确定性即时合成；
  - 复用切片 S3 的 `ColumnBoundsIndex`（`baseline/col_bounds.vxb`）、`BaselineShard`（`L3–L5` `8×8` `.vxshard`）与
    `BaselineCacheLru`（`L0–L2` 有界磁盘 LRU），并兼容 `VoxelRegion.AssetPack`。
  """

  import Bitwise
  alias MmoContracts.Voxel.{Codec, Payload}
  alias VoxelRegion.{BaselineCacheLru, BaselineShard, ColumnBoundsIndex, SekaiAtlas, Spatial}
  alias VoxelRegion.SekaiNative, as: Native

  @identity_schema "voxim-sekai-content-version-md5-64-v1"
  @lock_table :voxel_region_sekai_generation
  @bounds_table :voxel_region_sekai_column_bounds
  @default_bake_min_level 3

  @default_synth %{
    seed: 1337,
    soil_depth: 4,
    cave_max_depth: 96,
    micro_relief_m: 2.0
  }

  @doc """
  打开 Sekai 图集基底存储。

  必填选项：
  - `:root` — 基底与缓存根目录
  - `:atlas_dir` — `.vxatlas` 图集目录（含 `manifest.json` 与 `shards/a_*.vxatlas`）

  可选选项：
  - `:synth` — 合成参数覆盖（`%{seed, soil_depth, cave_max_depth, micro_relief_m}`）
  - `:extent` — 世界半边长（米）；缺省由图集 `tile_grid × tile_size_m` 推导
  - `:bake_min_level` — 强制预烘起始层（默认 `3`）
  - `:cache_max_bytes` — `level < bake_min_level` 有界磁盘 LRU 上限（字节；`nil` 表示沿用应用配置）
  - `:atlas_ram_bytes` — `.vxatlas` 瓦片内存 LRU 上限（字节；默认 `128 MiB`）
  """
  @spec open(keyword()) :: {:ok, map()} | {:error, term()}
  def open(opts) when is_list(opts) do
    root = Keyword.fetch!(opts, :root)
    atlas_dir = Keyword.fetch!(opts, :atlas_dir)

    with {:ok, atlas} <-
           SekaiAtlas.open(atlas_dir, ram_limit_bytes: Keyword.get(opts, :atlas_ram_bytes)) do
      raw_synth = Map.merge(@default_synth, Keyword.get(opts, :synth, %{}))
      config = to_tuple!(raw_synth, atlas)

      derived_extent =
        [
          abs(atlas.tile_min_x),
          abs(atlas.tile_min_z),
          abs(atlas.tile_max_x + 1),
          abs(atlas.tile_max_z + 1)
        ]
        |> Enum.max()
        |> Kernel.*(atlas.tile_size_m)
        |> max(Spatial.region_size())

      extent = Keyword.get(opts, :extent, derived_extent)
      true = is_integer(extent) and extent > 0

      bake_min_level =
        Keyword.get(
          opts,
          :bake_min_level,
          Application.get_env(:voxel_region, :bake_min_level, @default_bake_min_level)
        )

      true = is_integer(bake_min_level) and bake_min_level in 1..5

      cache_max_bytes =
        opts
        |> Keyword.get(
          :cache_max_bytes,
          Application.get_env(:voxel_region, :baseline_cache_bytes, nil)
        )
        |> normalize_cache_limit()

      kernel = Native.kernel_identity()
      version = content_version(kernel, atlas.fingerprint, config)
      world_dir = Path.join(root, hex(version))
      File.mkdir_p!(world_dir)
      ensure_tables()

      index_path = Path.join([world_dir, "baseline", "col_bounds.vxb"])

      index =
        case ColumnBoundsIndex.read_file(index_path) do
          {:ok, %ColumnBoundsIndex{extent: ^extent} = idx} -> idx
          _ -> nil
        end

      {:ok,
       %{
         root: root,
         atlas: atlas,
         content_version: version,
         world_dir: world_dir,
         config: config,
         extent: extent,
         bake_min_level: bake_min_level,
         cache_max_bytes: cache_max_bytes,
         index_path: index_path,
         index: index,
         generations: :counters.new(1, [])
       }}
    end
  end

  @doc "确定性计算 64 位内容版本（绑定 Sekai kernel、图集指纹与合成参数）。"
  @spec content_version(binary(), binary(), Native.config()) :: non_neg_integer()
  def content_version(
        kernel,
        atlas_fingerprint,
        {seed, sea_level, soil_depth, cave_max_depth, micro_relief_m, tile_size_m, grid_step_m}
      ) do
    bytes =
      IO.iodata_to_binary([
        @identity_schema,
        <<0>>,
        kernel,
        <<0>>,
        atlas_fingerprint,
        <<0>>,
        <<seed::64-little-signed, sea_level::32-little-signed, soil_depth::32-little-signed,
          cave_max_depth::32-little-signed, micro_relief_m::float-64-little,
          tile_size_m::32-little, grid_step_m::32-little>>
      ])

    <<version::64-little, _::binary>> = :crypto.hash(:md5, bytes)
    version
  end

  def content_version(store), do: store.content_version
  def world_dir(store), do: store.world_dir
  def generated(store), do: :counters.get(store.generations, 1)
  def hex(version), do: Base.encode16(<<version::64>>, case: :lower)

  @doc "某 level 上落在世界半边长 `[-extent, extent)` 内的全部 XZ 列（升序）。"
  def columns(store, level) do
    size = Spatial.region_size() <<< level
    lo = Integer.floor_div(-store.extent, size)
    hi = Integer.floor_div(store.extent - 1, size)
    for rx <- lo..hi, rz <- lo..hi, do: {rx, rz}
  end

  @doc "读取任意层（L0..L5）region 的 VXR4 载荷。"
  def read(store, level, {_, _, _} = region) do
    case classify(store, level, region) do
      {:uniform, material} ->
        bytes =
          Codec.encode_payload(
            level,
            region,
            0,
            store.content_version,
            Native.uniform_body(level, material)
          )

        {:ok, header} = Codec.decode_payload_header(bytes)
        {:ok, bytes, header}

      :mixed ->
        if level >= store.bake_min_level do
          read_baked(store, level, region)
        else
          read_cached_or_generate(store, level, region)
        end
    end
  end

  @doc "预备 region（uniform 立即 `:ok`；`level >= bake_min_level` 检查预烘分片；`level < bake_min_level` 按需生成入 LRU）。"
  def ensure(store, level, {_, _, _} = region) do
    case classify(store, level, region) do
      {:uniform, _} ->
        :ok

      :mixed ->
        if level >= store.bake_min_level do
          case read_baked(store, level, region) do
            {:ok, _bytes, _header} -> :ok
            {:error, _} = err -> err
          end
        else
          path = cache_path(store, level, region)

          if File.exists?(path) do
            size =
              case File.stat(path) do
                {:ok, %{size: s}} -> s
                _ -> 0
              end

            BaselineCacheLru.touch(store.world_dir, path, size, store.cache_max_bytes)
            :ok
          else
            with {:ok, _bytes, _header} <- generate_cached(store, path, level, region), do: :ok
          end
        end
    end
  end

  @doc "按列折叠边界分类 `{:uniform, material} | :mixed`。"
  def classify(store, level, {rx, ry, rz}) do
    Native.classify_region(level, ry, bounds(store, level, {rx, rz}), store.config)
  end

  @doc "预烘 `col_bounds.vxb`（L1–L5）与 `bake_min_level..5`（默认 L3–L5）的 `8×8` `.vxshard` 线性分片。"
  def bake(store, opts \\ []) do
    concurrency = Keyword.get(opts, :concurrency, System.schedulers_online())
    started = System.monotonic_time(:millisecond)

    {store, index_built} = ensure_index(store, concurrency)

    levels = store.bake_min_level..Spatial.max_level()

    missing_by_level =
      for level <- levels, into: %{} do
        expected =
          for {rx, rz} <- columns(store, level),
              ry <- Native.mixed_rows(level, bounds(store, level, {rx, rz}), store.config),
              do: {rx, ry, rz}

        {:ok, present} = BaselineShard.present_coords(store.world_dir, level)
        missing = Enum.reject(expected, &MapSet.member?(present, &1))
        {level, {length(expected), missing}}
      end

    shard_groups =
      for level <- levels,
          {_total, missing} <- [Map.fetch!(missing_by_level, level)],
          {shard_coord, regions} <- Enum.group_by(missing, &BaselineShard.shard_coord/1) do
        {level, shard_coord, regions}
      end

    generated_count =
      if length(shard_groups) >= concurrency do
        shard_groups
        |> Task.async_stream(
          fn {level, shard_coord, regions} ->
            entries =
              Enum.map(regions, fn region ->
                {region, encode_region(store, level, region)}
              end)

            :ok =
              BaselineShard.upsert_shard(
                BaselineShard.shard_path_for(store.world_dir, level, shard_coord),
                entries
              )

            length(entries)
          end,
          max_concurrency: concurrency,
          ordered: false,
          timeout: :infinity
        )
        |> Enum.reduce(0, fn {:ok, n}, acc -> acc + n end)
      else
        all_missing =
          for {level, shard_coord, regions} <- shard_groups, region <- regions do
            {level, shard_coord, region}
          end

        all_missing
        |> Task.async_stream(
          fn {level, shard_coord, region} ->
            {{level, shard_coord}, {region, encode_region(store, level, region)}}
          end,
          max_concurrency: concurrency,
          ordered: false,
          timeout: :infinity
        )
        |> Enum.group_by(fn {:ok, {shard_key, _}} -> shard_key end, fn {:ok, {_, entry}} ->
          entry
        end)
        |> Enum.reduce(0, fn {{level, shard_coord}, entries}, acc ->
          :ok =
            BaselineShard.upsert_shard(
              BaselineShard.shard_path_for(store.world_dir, level, shard_coord),
              entries
            )

          acc + length(entries)
        end)
      end

    {:ok, store,
     %{
       index_built: index_built,
       generated: generated_count,
       elapsed_ms: System.monotonic_time(:millisecond) - started
     }}
  end

  @doc "查询某层所有列的 `{coord, bounds}` 列表（兼容 `AssetPack`）。"
  def level_bounds(store, level) do
    case store.index do
      %ColumnBoundsIndex{} = idx ->
        for {rx, rz} = coord <- columns(store, level) do
          {:ok, b} = ColumnBoundsIndex.fetch(idx, level, rx, rz)
          {coord, b}
        end

      nil ->
        for coord <- columns(store, level), do: {coord, bounds(store, level, coord)}
    end
  end

  # ---------------------------------------------------------------------------
  # 内部实现
  # ---------------------------------------------------------------------------

  defp ensure_index(%{index: %ColumnBoundsIndex{}} = store, _concurrency), do: {store, false}

  defp ensure_index(store, concurrency) do
    level_specs =
      for level <- 1..Spatial.max_level() do
        size = Spatial.region_size() <<< level
        lo = Integer.floor_div(-store.extent, size)
        hi = Integer.floor_div(store.extent - 1, size)
        cols = for rx <- lo..hi, rz <- lo..hi, do: {rx, rz}

        bin =
          cols
          |> Task.async_stream(
            fn coord ->
              {a, b, c, d} = compute_column_bounds(store, level, coord)

              <<a::32-little-signed, b::32-little-signed, c::32-little-signed,
                d::32-little-signed>>
            end,
            max_concurrency: concurrency,
            ordered: true,
            timeout: :infinity
          )
          |> Enum.map(fn {:ok, b} -> b end)
          |> IO.iodata_to_binary()

        {level, lo, hi, bin}
      end

    index = ColumnBoundsIndex.from_level_binaries(store.extent, level_specs)
    :ok = ColumnBoundsIndex.write_file(index, store.index_path)
    {%{store | index: index}, true}
  end

  defp bounds(store, level, {rx, rz} = coord) do
    case store.index do
      %ColumnBoundsIndex{} = idx when level > 0 ->
        case ColumnBoundsIndex.fetch(idx, level, rx, rz) do
          {:ok, found} -> found
          :error -> cached_bounds(store, level, coord)
        end

      _ ->
        cached_bounds(store, level, coord)
    end
  end

  defp cached_bounds(store, level, coord) do
    key = {store.content_version, level, coord}

    case :ets.lookup(@bounds_table, key) do
      [{^key, value}] ->
        value

      [] ->
        value = compute_column_bounds(store, level, coord)
        :ets.insert(@bounds_table, {key, value})
        value
    end
  end

  defp compute_column_bounds(store, level, {rx, rz}) do
    {x_range, z_range} = region_column_world_box(level, rx, rz, store.atlas.grid_step_m)
    {:ok, tiles} = SekaiAtlas.fetch_tiles_for_box(store.atlas, x_range, z_range)
    Native.column_bounds(level, {rx, rz}, store.config, tiles)
  end

  defp read_baked(store, level, region) do
    case BaselineShard.read_region(store.world_dir, level, region) do
      {:ok, bytes} ->
        decode_cached(bytes, store.content_version, level, region)

      {:error, reason} when reason in [:enoent, :not_found] ->
        {:error, :not_baked}

      {:error, {:corrupt_shard, _}} ->
        {:error, :invalid_cache}
    end
  end

  defp read_cached_or_generate(store, level, region) do
    path = cache_path(store, level, region)

    case File.read(path) do
      {:ok, bytes} ->
        with {:ok, bytes, header} <- decode_cached(bytes, store.content_version, level, region) do
          BaselineCacheLru.touch(store.world_dir, path, byte_size(bytes), store.cache_max_bytes)
          {:ok, bytes, header}
        end

      {:error, :enoent} ->
        generate_cached(store, path, level, region)

      {:error, reason} ->
        {:error, {:cache_read_failed, reason}}
    end
  end

  defp generate_cached(store, path, level, region) do
    lock_key = {store.world_dir, level, region}

    if :ets.insert_new(@lock_table, {lock_key, self()}) do
      try do
        case File.read(path) do
          {:ok, bytes} ->
            decode_cached(bytes, store.content_version, level, region)

          {:error, :enoent} ->
            bytes = encode_region(store, level, region)
            publish_file(path, bytes)

            BaselineCacheLru.record_and_prune(
              store.world_dir,
              path,
              byte_size(bytes),
              store.bake_min_level,
              store.cache_max_bytes,
              @lock_table
            )

            {:ok, header} = Codec.decode_payload_header(bytes)
            {:ok, bytes, header}
        end
      after
        :ets.delete(@lock_table, lock_key)
      end
    else
      Process.sleep(1)
      read_cached_or_generate(store, level, region)
    end
  end

  defp encode_region(store, level, {rx, _ry, rz} = region) do
    :counters.add(store.generations, 1, 1)
    # 留出 16 m 坡度/树冠边距，确保跨瓦片边界树冠与坡度完全连续。
    {x_range, z_range} = region_column_world_box(level, rx, rz, store.atlas.grid_step_m + 16)
    {:ok, tiles} = SekaiAtlas.fetch_tiles_for_box(store.atlas, x_range, z_range)
    body = Native.generate_region(level, region, store.config, tiles)
    Codec.encode_payload(level, region, 0, store.content_version, body)
  end

  defp region_column_world_box(level, rx, rz, apron_m) do
    scale = 1 <<< level
    owned = Spatial.region_size()
    extent = owned + 2
    x0 = (rx * owned - 1) * scale - apron_m
    z0 = (rz * owned - 1) * scale - apron_m
    span = extent * scale
    {{x0, x0 + span + apron_m * 2}, {z0, z0 + span + apron_m * 2}}
  end

  defp publish_file(path, bytes) do
    File.mkdir_p!(Path.dirname(path))
    tmp = "#{path}.tmp.#{System.unique_integer([:positive])}"
    File.write!(tmp, bytes)

    case :file.make_link(tmp, path) do
      :ok -> File.rm(tmp)
      {:error, :eexist} -> File.rm(tmp)
      {:error, _} -> File.rename!(tmp, path)
    end
  end

  defp decode_cached(bytes, expected_version, level, region) do
    with {:ok, header} <- Codec.decode_payload_header(bytes),
         true <-
           header.content_version == expected_version and header.level == level and
             header.region == region,
         {:ok, _} <- Payload.decode(bytes) do
      {:ok, bytes, header}
    else
      _ -> {:error, :invalid_cache}
    end
  end

  defp cache_path(store, level, {rx, ry, rz}) do
    Path.join([store.world_dir, "baseline", "L#{level}", "r_#{rx}_#{ry}_#{rz}.vxr"])
  end

  defp to_tuple!(raw, %SekaiAtlas{} = atlas) do
    {
      Map.fetch!(raw, :seed),
      atlas.sea_level_m,
      Map.fetch!(raw, :soil_depth),
      Map.fetch!(raw, :cave_max_depth),
      Map.fetch!(raw, :micro_relief_m) * 1.0,
      atlas.tile_size_m,
      atlas.grid_step_m
    }
  end

  defp normalize_cache_limit(nil), do: nil
  defp normalize_cache_limit(0), do: nil
  defp normalize_cache_limit(bytes) when is_integer(bytes) and bytes > 0, do: bytes

  @doc "确保 SekaiStore 并发生成锁与列边界缓存表已创建；由应用启动进程持有，避免短命 Bake 任务退出销毁表。"
  @spec ensure_tables() :: :ok
  def ensure_tables do
    Enum.each(
      [
        {@lock_table, [:named_table, :set, :public]},
        {@bounds_table, [:named_table, :set, :public, {:read_concurrency, true}]}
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

    :ok = BaselineCacheLru.ensure_table()
    :ok
  end
end
