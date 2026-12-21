defmodule VoxelRegion.GeneratedStore do
  @moduledoc """
  Voxim region 的显式在线 baseline 来源。

  JSON manifest 指定 kernel、材质目录与完整八项生成配置。kernel identity 与八项配置的规范字节生成世界
  `content_version`；与 payload body hash 一样，MD5 前 64 bit 按小端解释。材质目录不参与版本：id 只追加、
  永不重编号，地形字节只由 kernel 决定，manifest 的 `materials` 只需是共享目录的非空前缀（Docs/R7.md §5.1）。
  v2 规则时代创建的世界用 manifest 的 `content_version` 钉住原版本：`{"identity": <当前规则算出的 hex>,
  "pinned": <原版本 hex>}`；identity 不等于当前算出的值（kernel 或配置变了）时拒绝启动，不把旧目录冒充新世界。

  ## 切片 S3 分层容器与有界缓存

  - **列边界索引**：`baseline/col_bounds.vxb`（`VoxelRegion.ColumnBoundsIndex`，每列 16 B 定长二进制，
    off-heap 零拷贝共享；同时前向兼容读取旧 `baseline/index.etf`）。
  - **远景只读基线（`level >= bake_min_level`，默认 `L3–L5`）**：由 `VoxelRegion.Bake` 预烘并按 `8×8` XZ
    归入 `baseline/shards/L<n>/s_<sx>_<sz>.vxshard` 线性分片容器（复用 `MmoContracts.WorldPackShard`，
    同时兼容读取历史散落 `.vxr` 文件）。缺块返回 `{:error, :not_baked}`，坏分片返回 `{:error, :invalid_cache}`。
  - **近中景合成热缓存（`level < bake_min_level`，默认 `L0–L2`）**：不再强制全图预烘，按需在线确定性生成并写入
    `baseline/L<n>/r_*.vxr`，受 `VoxelRegion.BaselineCacheLru` 有界磁盘 LRU 约束；淘汰后再次读取确定性重算且
    字节与 hash 严格一致。

  同一 BEAM 内对同一 region 的并发生成只跑一次：生成者在 ETS 锁表登记，其余请求者轮询到锁释放后读已发布的文件；
  跨 OS 进程（在线服务 ⊕ 独立预热）仍靠硬链接发布保证只发布一份完整文件。
  """

  import Bitwise
  alias VoxelRegion.{BaselineCacheLru, BaselineShard, ColumnBoundsIndex, Native}
  alias MmoContracts.Voxel.{Codec, Payload}
  alias MmoContracts.VoxelMaterialCatalog

  @schema "voxim-worldgen-v1"
  @identity_schema "voxim-content-version-md5-64-v3"
  @fields ~w(seed min_height sea_level max_height soil_depth lowland_amplitude mountain_amplitude cave_max_depth)
  @lock_table :voxel_region_generation
  @bounds_table :voxel_region_column_bounds
  @default_bake_min_level 3

  @spec open(keyword()) :: {:ok, map()}
  def open(opts) do
    root = Keyword.fetch!(opts, :root)
    manifest_path = Keyword.fetch!(opts, :manifest_path)
    manifest = manifest_path |> File.read!() |> Jason.decode!()
    @schema = Map.fetch!(manifest, "schema")

    config =
      manifest
      |> Map.take(@fields)
      |> then(fn values ->
        {
          Map.fetch!(values, "seed"),
          Map.fetch!(values, "min_height"),
          Map.fetch!(values, "sea_level"),
          Map.fetch!(values, "max_height"),
          Map.fetch!(values, "soil_depth"),
          Map.fetch!(values, "lowland_amplitude") * 1.0,
          Map.fetch!(values, "mountain_amplitude") * 1.0,
          Map.fetch!(values, "cave_max_depth")
        }
      end)

    extent = Map.fetch!(manifest, "world_half_extent_m")
    true = is_integer(extent) and extent > 0
    kernel_name = Map.fetch!(manifest, "kernel")
    kernel = Native.kernel_identity()
    true = String.starts_with?(kernel, kernel_name <> "+sha256:")
    materials = Map.fetch!(manifest, "materials")

    true =
      materials != [] and materials == Enum.take(VoxelMaterialCatalog.table(), length(materials))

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

    identity = content_version(kernel, config)

    version =
      case Map.fetch(manifest, "content_version") do
        :error ->
          identity

        {:ok, %{"identity" => expected, "pinned" => pinned}} ->
          true = expected == hex(identity)
          <<value::64>> = Base.decode16!(pinned, case: :lower)
          value
      end

    world_dir = Path.join(root, hex(version))
    File.mkdir_p!(world_dir)
    ensure_tables()
    index_path = Path.join([world_dir, "baseline", "col_bounds.vxb"])
    legacy_index_path = Path.join([world_dir, "baseline", "index.etf"])

    {:ok,
     %{
       root: root,
       content_version: version,
       world_dir: world_dir,
       config: config,
       extent: extent,
       bake_min_level: bake_min_level,
       cache_max_bytes: cache_max_bytes,
       index_path: index_path,
       legacy_index_path: legacy_index_path,
       index: load_index(index_path, legacy_index_path, extent),
       generations: :counters.new(1, [])
     }}
  end

  defp normalize_cache_limit(nil), do: nil
  defp normalize_cache_limit(0), do: nil

  defp normalize_cache_limit(bytes) when is_integer(bytes) and bytes > 0, do: bytes

  defp normalize_cache_limit(other) do
    raise ArgumentError, "invalid baseline cache_max_bytes: #{inspect(other)}"
  end

  defp load_index(vxb_path, etf_path, extent) do
    case ColumnBoundsIndex.read_file(vxb_path) do
      {:ok, %ColumnBoundsIndex{extent: ^extent} = index} ->
        index

      {:ok, %ColumnBoundsIndex{}} ->
        nil

      {:error, :enoent} ->
        load_legacy_index(etf_path, extent)

      {:error, reason} ->
        raise "corrupt column bounds index #{vxb_path}: #{inspect(reason)}"
    end
  end

  defp load_legacy_index(path, extent) do
    case File.read(path) do
      {:ok, bytes} ->
        case :erlang.binary_to_term(bytes, [:safe]) do
          %{extent: ^extent, bounds: bounds} when is_map(bounds) ->
            ColumnBoundsIndex.from_bounds_map(extent, bounds)

          _ ->
            nil
        end

      {:error, :enoent} ->
        nil
    end
  end

  @doc "列边界索引原子落盘为紧凑 `col_bounds.vxb`（兼容接收旧 `%{extent, bounds}` Map 并自动转换）。"
  def write_index(store) do
    index =
      case store.index do
        %ColumnBoundsIndex{} = idx ->
          idx

        %{extent: extent, bounds: bounds} when is_map(bounds) ->
          ColumnBoundsIndex.from_bounds_map(extent, bounds)
      end

    :ok = ColumnBoundsIndex.write_file(index, store.index_path)
    %{store | index: index}
  end

  @doc """
  仅投影本批区域键所需列的不可变视图（DRY/SSOT，供 `prepare`、`prepare_intent` 与 `WindowSnapshot` 共用）。

  - `ColumnBoundsIndex` 本身为单一 off-heap refc 二进制，跨进程零拷贝，直接 O(1) 原样返回；
  - 兼容历史 `%{extent, bounds}` Map 夹具，只保留请求涉及的列避免全图拷贝。
  """
  def project_view(%{index: %ColumnBoundsIndex{}} = store, _keys), do: store

  def project_view(%{index: %{bounds: bounds} = index} = store, keys) when is_list(keys) do
    columns = Enum.map(keys, fn {level, {x, _y, z}} -> {level, x, z} end)
    %{store | index: %{index | bounds: Map.take(bounds, columns)}}
  end

  def project_view(store, _keys), do: store

  @doc "level 上落在世界范围内的 XZ 列起止下标 `{lo, hi}`。"
  def column_range(store, level) do
    size = VoxelRegion.Spatial.region_size() <<< level
    {Integer.floor_div(-store.extent, size), Integer.floor_div(store.extent - 1, size)}
  end

  @doc "level 上落在世界范围内的所有 XZ 列 `{rx, rz}`（世界 = 以原点为中心、半边长 extent 米）。"
  def columns(store, level) do
    {lo, hi} = column_range(store, level)
    for rx <- lo..hi, rz <- lo..hi, do: {rx, rz}
  end

  @doc "返回索引中指定 level 的全部 `{{rx, rz}, bounds}` 条目。"
  def level_bounds(%{index: %ColumnBoundsIndex{} = idx}, level),
    do: ColumnBoundsIndex.level_entries(idx, level)

  def level_bounds(%{index: %{bounds: bounds}}, level) when is_map(bounds) do
    for {{^level, rx, rz}, b} <- bounds, do: {{rx, rz}, b}
  end

  def level_bounds(_store, _level), do: []

  @doc "返回当前已加载列边界索引覆盖的总列数。"
  def index_count(%{index: %ColumnBoundsIndex{} = idx}), do: ColumnBoundsIndex.count(idx)
  def index_count(%{index: %{bounds: bounds}}) when is_map(bounds), do: map_size(bounds)
  def index_count(_store), do: 0

  @doc "列的折叠边界：索引里有就用索引，否则现算（L0 与世界范围之外的列）并按世界目录缓存。"
  def bounds(store, level, {rx, rz}) do
    case fetch_indexed_bounds(store.index, level, rx, rz) do
      {:ok, bounds} -> bounds
      :error -> computed_bounds(store, level, {rx, rz})
    end
  end

  defp fetch_indexed_bounds(%ColumnBoundsIndex{} = idx, level, rx, rz),
    do: ColumnBoundsIndex.fetch(idx, level, rx, rz)

  defp fetch_indexed_bounds(%{bounds: bounds}, level, rx, rz) when is_map(bounds),
    do: Map.fetch(bounds, {level, rx, rz})

  defp fetch_indexed_bounds(_, _level, _rx, _rz), do: :error

  # 列边界缓存上限：覆盖常规近/远场探索列，防止多日长跑下 ETS 无上界累积。
  @max_bounds_entries 16_384

  # 同一列的每个 region、预备任务与 World 读取都要分类；dirty NIF（L5 列数秒）只算一次，否则排满 dirty CPU。
  defp computed_bounds(store, level, {rx, rz}) do
    key = {store.world_dir, level, rx, rz}

    case :ets.lookup(@bounds_table, key) do
      [{_, bounds}] ->
        bounds

      [] ->
        bounds = Native.column_bounds(level, {rx, rz}, store.config)

        if :ets.info(@bounds_table, :size) < @max_bounds_entries do
          :ets.insert(@bounds_table, {key, bounds})
        end

        bounds
    end
  end

  @doc "`{:uniform, material}` / `:mixed`。"
  def classify(store, level, {rx, ry, rz}),
    do: Native.classify_region(level, ry, bounds(store, level, {rx, rz}), store.config)

  @doc "本 store 打开以来实际执行的 NIF 生成次数。"
  def generated(store), do: :counters.get(store.generations, 1)

  def content_version(store), do: store.content_version
  def world_dir(store), do: store.world_dir

  @doc """
  读取 region 的 VXR4：
  - 均匀 region 合成常量载荷；
  - `level < bake_min_level`（默认 `L0–L2`）的 mixed 缺文件时按需在线生成并纳入有界磁盘 LRU；
  - `level >= bake_min_level`（默认 `L3–L5`）的 mixed 优先从 `8×8` 分片读取，回退历史散落 `.vxr`；
    均缺失时返回 `{:error, :not_baked}`，分片损坏时显式返回 `{:error, :invalid_cache}`。
  """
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
        if level < store.bake_min_level do
          read_on_demand(store, level, region)
        else
          read_baked(store, level, region)
        end
    end
  end

  defp read_on_demand(store, level, region) do
    path = path(store, level, region)

    case File.read(path) do
      {:ok, bytes} ->
        case read_cached(bytes, store.content_version, level, region) do
          {:ok, bytes, header} ->
            BaselineCacheLru.touch(store.world_dir, path, byte_size(bytes), store.cache_max_bytes)
            {:ok, bytes, header}

          {:error, reason} ->
            {:error, reason}
        end

      {:error, :enoent} ->
        generate(store, path, level, region)

      {:error, reason} ->
        {:error, {:cache_read_failed, reason}}
    end
  end

  defp read_baked(store, level, region) do
    case BaselineShard.read_region(store.world_dir, level, region) do
      {:ok, bytes} ->
        read_cached(bytes, store.content_version, level, region)

      {:error, {:corrupt_shard, _reason}} ->
        {:error, :invalid_cache}

      {:error, reason} when reason in [:enoent, :not_found] ->
        path = path(store, level, region)

        case File.read(path) do
          {:ok, bytes} -> read_cached(bytes, store.content_version, level, region)
          {:error, :enoent} -> {:error, :not_baked}
          {:error, reason} -> {:error, {:cache_read_failed, reason}}
        end
    end
  end

  @doc "只保证能读（按需层级缺则生成，预烘层级校验已落盘），不读回字节；World 之外的并发预备用它。"
  def ensure(store, level, {_, _, _} = region) do
    case classify(store, level, region) do
      {:uniform, _} ->
        :ok

      :mixed ->
        if level < store.bake_min_level do
          materialize(store, level, region, true)
        else
          ensure_baked(store, level, region)
        end
    end
  end

  defp ensure_baked(store, level, region) do
    case BaselineShard.read_region(store.world_dir, level, region) do
      {:ok, _bytes} ->
        :ok

      {:error, {:corrupt_shard, _reason}} ->
        {:error, :invalid_cache}

      {:error, reason} when reason in [:enoent, :not_found] ->
        if File.exists?(path(store, level, region)), do: :ok, else: {:error, :not_baked}
    end
  end

  @doc "单块预烘（兼容既有 fixture/测试入口）：已存在于分片或散落文件则跳过，否则生成并落盘。"
  def bake_region(store, level, {_, _, _} = region) do
    case ensure_baked(store, level, region) do
      :ok -> :ok
      {:error, :not_baked} -> materialize(store, level, region, true)
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "为 `Bake` 分片打包直接生成单块编码后的 VXR4 载荷（不写散落 `.vxr` 中间文件）。"
  def generate_encoded(store, level, {_, _, _} = region) do
    :counters.add(store.generations, 1, 1)
    raw = Native.generate_region(level, region, store.config)
    {:ok, _payload} = Payload.decode_body(raw)
    Codec.encode_payload(level, region, 0, store.content_version, raw)
  end

  defp materialize(store, level, region, generate?) do
    path = path(store, level, region)

    cond do
      File.exists?(path) ->
        if level < store.bake_min_level and store.cache_max_bytes != nil do
          case File.stat(path) do
            {:ok, %File.Stat{size: size}} ->
              BaselineCacheLru.touch(store.world_dir, path, size, store.cache_max_bytes)

            _ ->
              :ok
          end
        end

        :ok

      generate? ->
        with {:ok, _bytes, _header} <- generate(store, path, level, region), do: :ok

      true ->
        {:error, :not_baked}
    end
  end

  def path(store, level, region),
    do: Path.join([store.world_dir, "baseline", "L#{level}", file_name(region)])

  def file_name({x, y, z}), do: "r_#{x}_#{y}_#{z}.vxr"

  @doc "level 散落目录里已发布的 `.vxr` 文件名集合（一次 ls；目录不存在 = 空）。"
  def present(store, level) do
    case File.ls(Path.join([store.world_dir, "baseline", "L#{level}"])) do
      {:ok, names} -> names |> Enum.filter(&String.ends_with?(&1, ".vxr")) |> MapSet.new()
      {:error, :enoent} -> MapSet.new()
    end
  end

  @doc "汇总某 level 已发布的全部 region 坐标集合（分片 footer ∪ 历史散落 `.vxr`）；发现坏分片显式抛错。"
  def present_coords(store, level) do
    shard_coords =
      case BaselineShard.present_coords(store.world_dir, level) do
        {:ok, coords} ->
          coords

        {:error, {:corrupt_shard, path, reason}} ->
          raise "corrupt baseline shard #{path}: #{inspect(reason)}"
      end

    loose_coords =
      store
      |> present(level)
      |> Enum.reduce(MapSet.new(), fn name, acc ->
        case parse_file_name(name) do
          {:ok, coord} -> MapSet.put(acc, coord)
          :error -> acc
        end
      end)

    MapSet.union(shard_coords, loose_coords)
  end

  defp parse_file_name("r_" <> rest) do
    case String.split(String.trim_trailing(rest, ".vxr"), "_") do
      [xs, ys, zs] ->
        with {x, ""} <- Integer.parse(xs),
             {y, ""} <- Integer.parse(ys),
             {z, ""} <- Integer.parse(zs) do
          {:ok, {x, y, z}}
        else
          _ -> :error
        end

      _ ->
        :error
    end
  end

  defp parse_file_name(_), do: :error

  def hex(version), do: Base.encode16(<<version::64>>, case: :lower)

  @doc """
  MD5-64 v3 输入是规则名、kernel identity 两段，以 NUL 分隔，随后依次为：
  seed i64 LE；min/sea/max/soil i32 LE；lowland/mountain IEEE754 f64 LE；
  cave depth i32 LE。v2 曾把材质有序 pair JSON 作为第三段；追加材质不应换世界，故 v3 去掉它。
  """
  def content_version(kernel, {seed, min, sea, max, soil, lowland, mountain, cave}) do
    bytes =
      IO.iodata_to_binary([
        @identity_schema,
        <<0>>,
        kernel,
        <<0>>,
        <<seed::64-little-signed, min::32-little-signed, sea::32-little-signed,
          max::32-little-signed, soil::32-little-signed, lowland::float-64-little,
          mountain::float-64-little, cave::32-little-signed>>
      ])

    <<version::64-little, _::binary>> = :crypto.hash(:md5, bytes)
    version
  end

  @doc """
  建立全节点共享的具名 ETS 表（生成锁、列边界缓存、磁盘 LRU 元数据）；已存在则不动。表随创建它的进程消亡，
  所以正式启动时由 `VoxelRegion.Application` 在常驻的启动进程里先建好，`open/1` 再调用只是兜底（单测里由测试进程持有）。
  """
  def ensure_tables do
    for {table, options} <- [{@lock_table, []}, {@bounds_table, [read_concurrency: true]}],
        :ets.whereis(table) == :undefined do
      try do
        :ets.new(table, [:named_table, :public, :set | options])
      rescue
        ArgumentError -> :ok
      end
    end

    :ok = BaselineCacheLru.ensure_table()
    :ok
  end

  # 同一 region 同时只有一个生成者；其余轮询锁释放后读取发布结果。生成者被外部杀死时锁随其 pid 失效，由下一个请求者接手。
  defp generate(store, path, level, region) do
    key = {store.world_dir, level, region}

    if :ets.insert_new(@lock_table, {key, self()}) do
      try do
        generate_locked(store, path, level, region)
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

  defp generate_locked(store, path, level, region) do
    bytes = VoxelRegion.ServeGate.run(fn -> generate_encoded(store, level, region) end)
    File.mkdir_p!(Path.dirname(path))

    temporary =
      path <>
        ".#{System.pid()}.#{System.unique_integer([:positive, :monotonic])}.tmp"

    File.write!(temporary, bytes)

    case File.ln(temporary, path) do
      :ok ->
        File.rm!(temporary)

        if level < store.bake_min_level do
          BaselineCacheLru.record_and_prune(
            store.world_dir,
            path,
            byte_size(bytes),
            store.bake_min_level,
            store.cache_max_bytes,
            @lock_table
          )
        end

        {:ok, header} = Codec.decode_payload_header(bytes)
        {:ok, bytes, header}

      {:error, :eexist} ->
        File.rm!(temporary)

        case File.read(path) do
          {:ok, published} ->
            with {:ok, published, header} <-
                   read_cached(published, store.content_version, level, region) do
              if level < store.bake_min_level do
                BaselineCacheLru.touch(
                  store.world_dir,
                  path,
                  byte_size(published),
                  store.cache_max_bytes
                )
              end

              {:ok, published, header}
            end

          {:error, reason} ->
            {:error, {:cache_read_failed, reason}}
        end

      {:error, reason} ->
        File.rm(temporary)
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
end
