defmodule VoxelRegion.Bake do
  @moduledoc """
  就绪门（切片 S3 升级）：
  1. 构建紧凑二进制列边界索引 `baseline/col_bounds.vxb`（覆盖 `L1–L5` 全部世界列，零 Elixir Map 堆膨胀，
     令登录/重连期的全层级分类均为 `O(1)` 内存查表）；
  2. 仅强制预烘远景层级 `store.bake_min_level..5`（默认 **`L3–L5`**），按 `8×8` XZ 打包为线性分片容器
     `baseline/shards/L<n>/s_<sx>_<sz>.vxshard`，消灭十万/百万级散落 `.vxr` 小文件；
  3. `L0–L2`（`< bake_min_level`）退出强制全图预烘，改为按需合成 + `BaselineCacheLru` 有界磁盘缓存；
     需要兼容旧全量预烘时可显式传 `bake_min_level: 1`。

  同一 content_version 下 baseline 不可变；kernel 或配置一变，版本目录换新，这里重新烘一次。
  """

  require Logger
  alias VoxelRegion.{BaselineShard, ColumnBoundsIndex, GeneratedStore, Native}

  @bounds_levels 1..5
  @max_level 5

  @doc "烘焙或核对；返回 `{:ok, store, stats}`，`store` 带上紧凑列边界索引。"
  def run(store, opts \\ []) do
    concurrency = Keyword.get(opts, :concurrency, System.schedulers_online())
    started = System.monotonic_time(:millisecond)

    store =
      case store.index do
        nil ->
          level_binaries =
            for level <- @bounds_levels do
              {lo, hi} = GeneratedStore.column_range(store, level)
              cols = for rx <- lo..hi, rz <- lo..hi, do: {rx, rz}

              bin =
                cols
                |> Task.async_stream(
                  fn {rx, rz} ->
                    ColumnBoundsIndex.pack_bounds(
                      Native.column_bounds(level, {rx, rz}, store.config)
                    )
                  end,
                  max_concurrency: concurrency,
                  ordered: true,
                  timeout: :infinity
                )
                |> Enum.map(fn {:ok, packed} -> packed end)
                |> IO.iodata_to_binary()

              {level, lo, hi, bin}
            end

          index = ColumnBoundsIndex.from_level_binaries(store.extent, level_binaries)

          Logger.info(
            "voxel_region bake: #{ColumnBoundsIndex.count(index)} columns bounded into #{byte_size(index.data)} B in #{System.monotonic_time(:millisecond) - started} ms"
          )

          GeneratedStore.write_index(%{store | index: index})

        _ ->
          store
      end

    bake_levels = store.bake_min_level..@max_level

    mixed =
      for level <- bake_levels,
          {{rx, rz}, bounds} <- GeneratedStore.level_bounds(store, level),
          ry <- Native.mixed_rows(level, bounds, store.config),
          do: {level, {rx, ry, rz}}

    present =
      Map.new(bake_levels, fn level -> {level, GeneratedStore.present_coords(store, level)} end)

    missing = Enum.reject(mixed, fn {level, region} -> MapSet.member?(present[level], region) end)
    before = GeneratedStore.generated(store)
    total = length(missing)

    shard_groups =
      missing
      |> Enum.group_by(fn {level, region} -> {level, BaselineShard.shard_coord(region)} end)
      |> Enum.sort_by(&elem(&1, 0))

    bake_shard_groups(store, shard_groups, concurrency, total, started)

    shard_count =
      Enum.reduce(bake_levels, 0, fn level, acc ->
        acc + length(BaselineShard.shard_files(store.world_dir, level))
      end)

    stats = %{
      columns: GeneratedStore.index_count(store),
      bake_min_level: store.bake_min_level,
      mixed: length(mixed),
      missing: total,
      generated: GeneratedStore.generated(store) - before,
      shards: shard_count,
      elapsed_ms: System.monotonic_time(:millisecond) - started
    }

    Logger.info(
      "voxel_region bake ready #{GeneratedStore.hex(store.content_version)} extent=#{store.extent} bake_min_level=#{stats.bake_min_level} columns=#{stats.columns} mixed=#{stats.mixed} missing=#{stats.missing} generated=#{stats.generated} shards=#{stats.shards} elapsed_ms=#{stats.elapsed_ms} concurrency=#{concurrency}"
    )

    {:ok, store, stats}
  end

  defp bake_shard_groups(_store, [], _concurrency, _total, _started), do: :ok

  defp bake_shard_groups(store, shard_groups, concurrency, total, started)
       when length(shard_groups) >= concurrency do
    shard_groups
    |> Task.async_stream(
      fn {{level, sc}, items} ->
        entries =
          Enum.map(items, fn {^level, region} ->
            {region, GeneratedStore.generate_encoded(store, level, region)}
          end)

        path = BaselineShard.shard_path_for(store.world_dir, level, sc)
        :ok = BaselineShard.upsert_shard(path, entries)
        length(entries)
      end,
      max_concurrency: concurrency,
      ordered: false,
      timeout: :infinity
    )
    |> Enum.reduce(0, fn {:ok, count}, done ->
      next = done + count

      if div(next, 5000) > div(done, 5000) do
        Logger.info(
          "voxel_region bake: #{next}/#{total} missing regions packed, #{System.monotonic_time(:millisecond) - started} ms"
        )
      end

      next
    end)

    :ok
  end

  defp bake_shard_groups(store, shard_groups, concurrency, _total, _started) do
    # 分片数少于并发数时（如小世界或小增量补烘），把所有缺失 region 打平并行生成，再按分片原子落盘，避免串行等待最慢一层。
    flat_items = Enum.flat_map(shard_groups, fn {_key, items} -> items end)

    flat_items
    |> Task.async_stream(
      fn {level, region} ->
        {level, BaselineShard.shard_coord(region), region,
         GeneratedStore.generate_encoded(store, level, region)}
      end,
      max_concurrency: concurrency,
      ordered: false,
      timeout: :infinity
    )
    |> Enum.reduce(%{}, fn {:ok, {level, sc, region, bytes}}, acc ->
      Map.update(acc, {level, sc}, [{region, bytes}], &[{region, bytes} | &1])
    end)
    |> Enum.each(fn {{level, sc}, entries} ->
      path = BaselineShard.shard_path_for(store.world_dir, level, sc)
      :ok = BaselineShard.upsert_shard(path, entries)
    end)

    :ok
  end
end
