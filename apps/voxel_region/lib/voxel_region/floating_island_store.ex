defmodule VoxelRegion.FloatingIslandStore do
  @moduledoc """
  分类：全局系统功能。大规模浮空岛独立 `VoxelRegion.World` 的显式在线生成基底来源。

  遵循与 `VoxelRegion.GeneratedStore` 完全相同的 `World` `source` 契约：
  - `open/1`、`content_version/1`、`world_dir/1`、`read/3`、`ensure/3`、`generated/1`；
  - 岛外与高空/深空纯空气 region 以及内部纯岩带 region 由 `FloatingIslandNative.classify_region/4`
    在 O(1) 内证明均匀并合成常量载荷，绝不落盘；
  - 仅跨越地表/倒锥界面的 `:mixed` region 生成并落盘 VXR4 磁盘缓存，按需生成 L0（亦支持 `bake/2` 预烘 L1–L5）。
  """

  import Bitwise
  alias MmoContracts.Voxel.Codec
  alias VoxelRegion.FloatingIslandNative, as: Native

  @identity_schema "voxim-floating-island-content-version-md5-64-v1"
  @lock_table :voxel_region_floating_island_generation
  @bounds_table :voxel_region_floating_island_bounds
  @max_bounds_entries 16_384

  @default_config %{
    seed: 20_261_207,
    radius_m: 2_500,
    citadel_radius_m: 560,
    surface_y: 0,
    max_depth_m: 520,
    top_amplitude: 42.0,
    bottom_roughness: 120.0,
    soil_depth: 4
  }

  @doc "返回 Galaxia 5 km 浮空岛默认生成参数。"
  @spec default_config() :: map()
  def default_config, do: @default_config

  @doc """
  打开浮空岛生成基底存储。

  必填选项：`:root`（存储根目录）；
  可选选项：`:island_config`（参数 map，缺省合并 `default_config/0`）、`:extent`（半边长米，缺省按 `radius_m + 256` 推导）。
  """
  @spec open(keyword()) :: {:ok, map()}
  def open(opts) when is_list(opts) do
    root = Keyword.fetch!(opts, :root)
    raw = Map.merge(@default_config, Keyword.get(opts, :island_config, %{}))
    config = to_tuple!(raw)
    radius_m = elem(config, 1)
    extent = Keyword.get(opts, :extent, radius_m + 256)
    true = is_integer(extent) and extent > 0

    kernel = Native.kernel_identity()
    version = content_version(kernel, config)
    world_dir = Path.join(root, hex(version))
    File.mkdir_p!(world_dir)
    ensure_tables()

    {:ok,
     %{
       root: root,
       content_version: version,
       world_dir: world_dir,
       config: config,
       extent: extent,
       generations: :counters.new(1, [])
     }}
  end

  @doc "计算浮空岛独立世界的确定性 64 位内容版本（与主世界规则正交，绝不撞号）。"
  @spec content_version(binary(), Native.config()) :: non_neg_integer()
  def content_version(
        kernel,
        {seed, radius, citadel, surface_y, max_depth, top_amp, bottom_rough, soil}
      ) do
    bytes =
      IO.iodata_to_binary([
        @identity_schema,
        <<0>>,
        kernel,
        <<0>>,
        <<seed::64-little-signed, radius::32-little-signed, citadel::32-little-signed,
          surface_y::32-little-signed, max_depth::32-little-signed, top_amp::float-64-little,
          bottom_rough::float-64-little, soil::32-little-signed>>
      ])

    <<version::64-little, _::binary>> = :crypto.hash(:md5, bytes)
    version
  end

  @doc "返回 `store` 的内容版本号。"
  def content_version(store), do: store.content_version

  @doc "返回本浮空岛世界版本目录。"
  def world_dir(store), do: store.world_dir

  @doc "本 store 打开以来实际调用 NIF 生成非均匀 region 的次数。"
  def generated(store), do: :counters.get(store.generations, 1)

  @doc "十六进制 16 字符版本号。"
  def hex(version), do: Base.encode16(<<version::64>>, case: :lower)

  @doc "读取任意层（L0..L5）region 的 VXR4 载荷：均匀 region 零磁盘合成，mixed region 读缓存或按需生成。"
  def read(store, level, {_, _, _} = region) do
    case classify(store, level, region) do
      {:uniform, material} ->
        {raw_bytes, hash, compressed} = uniform_encoded(level, material)

        bytes =
          Codec.pack_encoded_payload(
            level,
            region,
            0,
            store.content_version,
            4,
            raw_bytes,
            hash,
            compressed
          )

        {:ok, header} = Codec.decode_payload_header(bytes)
        {:ok, bytes, header}

      :mixed ->
        path = path(store, level, region)

        case File.read(path) do
          {:ok, bytes} -> read_cached(bytes, store.content_version, level, region)
          {:error, :enoent} -> generate(store, path, level, region)
          {:error, reason} -> {:error, {:cache_read_failed, reason}}
        end
    end
  end

  @doc "预备 region（uniform 立即 `:ok`，mixed 缺缓存则生成落盘）。"
  def ensure(store, level, {_, _, _} = region) do
    case classify(store, level, region) do
      {:uniform, _} ->
        :ok

      :mixed ->
        path = path(store, level, region)

        if File.exists?(path) do
          :ok
        else
          with {:ok, _bytes, _header} <- generate(store, path, level, region), do: :ok
        end
    end
  end

  @doc "按折叠列边界分类 `{:uniform, material} | :mixed`。"
  def classify(store, level, {rx, ry, rz}),
    do: Native.classify_region(level, ry, bounds(store, level, {rx, rz}), store.config)

  @doc "某 level 上落在浮空岛外接范围内的全部 XZ 列。"
  def columns(store, level) do
    size = VoxelRegion.Spatial.region_size() <<< level
    lo = Integer.floor_div(-store.extent, size)
    hi = Integer.floor_div(store.extent - 1, size)
    for rx <- lo..hi, rz <- lo..hi, do: {rx, rz}
  end

  @doc "并行预烘指定粗层（默认 L1..L5）的全部 `:mixed` region，跳过岛外纯空列与纯均匀区域。"
  def bake(store, opts \\ []) do
    levels = Keyword.get(opts, :levels, 1..5)
    concurrency = Keyword.get(opts, :concurrency, System.schedulers_online())
    started = System.monotonic_time(:millisecond)
    before = generated(store)

    mixed =
      for level <- levels,
          {rx, rz} <- columns(store, level),
          ry <- Native.mixed_rows(level, bounds(store, level, {rx, rz}), store.config),
          do: {level, {rx, ry, rz}}

    mixed
    |> Task.async_stream(
      fn {level, region} -> :ok = ensure(store, level, region) end,
      max_concurrency: concurrency,
      ordered: false,
      timeout: :infinity
    )
    |> Stream.run()

    {:ok, store,
     %{
       mixed: length(mixed),
       generated: generated(store) - before,
       elapsed_ms: System.monotonic_time(:millisecond) - started
     }}
  end

  @doc "确保共享列边界与并发生成锁 ETS 表存在。"
  def ensure_tables do
    Enum.each([@bounds_table, @lock_table], fn table ->
      if :ets.whereis(table) == :undefined do
        try do
          :ets.new(table, [:named_table, :public, :set, read_concurrency: true])
        rescue
          ArgumentError -> :ok
        end
      end
    end)

    :ok
  end

  defp uniform_encoded(level, material) do
    key = {__MODULE__, :uniform_encoded, level, material}

    case :persistent_term.get(key, nil) do
      nil ->
        raw = Native.uniform_body(level, material)
        val = {byte_size(raw), Codec.body_hash(raw), :zlib.compress(raw)}
        :persistent_term.put(key, val)
        val

      val ->
        val
    end
  end

  # 与 island.rs `rect_outside_island/5` 同一几何判据：完全落在群岛外接圆之外的列直接返回空边界，避免无谓占用 DirtyCpu 或污染 ETS。
  defp outside_island?(level, {rx, rz}, config) do
    scale = 1 <<< level
    min_x = (rx * 64 - 1) * scale
    min_z = (rz * 64 - 1) * scale
    span = 66 <<< level
    max_x = min_x + span - 1
    max_z = min_z + span - 1

    nearest_x = cond do
      max_x < 0 -> max_x * 1.0
      min_x > 0 -> min_x * 1.0
      true -> 0.0
    end

    nearest_z = cond do
      max_z < 0 -> max_z * 1.0
      min_z > 0 -> min_z * 1.0
      true -> 0.0
    end

    r = elem(config, 1) * 1.02 + 6.0
    nearest_x * nearest_x + nearest_z * nearest_z > r * r
  end

  defp bounds(store, level, {rx, rz}) do
    if outside_island?(level, {rx, rz}, store.config) do
      {2_147_483_647, -2_147_483_648, 2_147_483_647, -2_147_483_648}
    else
      key = {store.world_dir, level, rx, rz}

      case :ets.lookup(@bounds_table, key) do
        [{_, b}] ->
          b

        [] ->
          b = Native.column_bounds(level, {rx, rz}, store.config)

          if :ets.info(@bounds_table, :size) < @max_bounds_entries do
            :ets.insert(@bounds_table, {key, b})
          end

          b
      end
    end
  end

  # 同一 BEAM 内同一 region 同时只有一个生成者（同 GeneratedStore）；其余等待锁释放后直接读取发布文件。
  defp generate(store, path, level, region) do
    ensure_tables()
    key = {store.world_dir, level, region}

    if :ets.insert_new(@lock_table, {key, self()}) do
      try do
        case File.read(path) do
          {:ok, existing} ->
            case read_cached(existing, store.content_version, level, region) do
              {:ok, _, _} = ok -> ok
              {:error, _} -> generate_locked(store, path, level, region)
            end

          {:error, _} ->
            generate_locked(store, path, level, region)
        end
      after
        :ets.delete(@lock_table, key)
      end
    else
      await_generation(key)
      read(store, level, region)
    end
  end

  defp await_generation(key) do
    case :ets.lookup(@lock_table, key) do
      [] ->
        :ok

      [{_, pid}] ->
        if Process.alive?(pid) do
          receive do
          after
            25 -> :ok
          end
        else
          :ets.delete_object(@lock_table, {key, pid})
        end

        await_generation(key)
    end
  end

  defp generate_locked(store, path, level, region) do
    :counters.add(store.generations, 1, 1)

    bytes =
      VoxelRegion.ServeGate.run(fn ->
        raw = Native.generate_region(level, region, store.config)
        Codec.encode_payload(level, region, 0, store.content_version, raw)
      end)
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

  defp path(store, level, {x, y, z}),
    do: Path.join([store.world_dir, "baseline", "L#{level}", "r_#{x}_#{y}_#{z}.vxr"])

  defp to_tuple!(raw) do
    seed = Map.fetch!(raw, :seed)
    radius = Map.fetch!(raw, :radius_m)
    citadel = Map.fetch!(raw, :citadel_radius_m)
    surface_y = Map.fetch!(raw, :surface_y)
    max_depth = Map.fetch!(raw, :max_depth_m)
    top_amp = Map.fetch!(raw, :top_amplitude) * 1.0
    bottom_rough = Map.fetch!(raw, :bottom_roughness) * 1.0
    soil = Map.fetch!(raw, :soil_depth)

    true = is_integer(seed) and is_integer(radius) and radius > 0
    true = is_integer(citadel) and citadel >= 0 and is_integer(surface_y)
    true = is_integer(max_depth) and max_depth > 4 and is_integer(soil) and soil >= 0
    true = top_amp >= 0.0 and bottom_rough >= 0.0

    {seed, radius, citadel, surface_y, max_depth, top_amp, bottom_rough, soil}
  end
end
