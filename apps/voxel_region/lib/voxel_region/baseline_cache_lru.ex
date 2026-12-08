defmodule VoxelRegion.BaselineCacheLru do
  @moduledoc """
  分类：全局系统功能。服务端按需生成基线（默认 `L0–L2`）的有界磁盘 LRU 淘汰器（切片 S3）。

  `L0–L2` 区域不再强制全图预烘，而是按需确定性合成并缓存在 `baseline/L<level>/r_*.vxr`；
  当某世界目录的缓存总字节超过 `cache_max_bytes` 时，按最近访问次序淘汰最冷文件（滞回至 90% 上限），
  被淘汰区域再次请求时由 `GeneratedStore` 确定性重算并产出逐字节一致的载荷与 hash。

  - 内存仅存轻量 ETS 元数据（路径、字节数、单调访问序号），表由 `VoxelRegion.Application` / `GeneratedStore.ensure_tables/0` 持有；
  - 首次写入或冷重启后按需从磁盘目录一次性回填既有文件大小与 `mtime`，确保跨重启仍严守磁盘上限；
  - 淘汰过程受 `lock_table` 上每个 `world_dir` 的单槽锁保护，绝不删除本次刚发布的文件。
  """

  @table :voxel_region_disk_lru

  @doc "确保共享 ETS 表存在（幂等）。"
  @spec ensure_table() :: :ok
  def ensure_table do
    if :ets.whereis(@table) == :undefined do
      try do
        :ets.new(@table, [:named_table, :public, :set, write_concurrency: true])
      rescue
        ArgumentError -> :ok
      end
    end

    :ok
  end

  @doc "命中磁盘缓存时刷新该条目的 LRU 访问序号；无预算限制时为空操作。"
  @spec touch(Path.t(), Path.t(), non_neg_integer(), pos_integer() | nil) :: :ok
  def touch(_world_dir, _path, _size, nil), do: :ok

  def touch(world_dir, path, size, cache_max_bytes)
      when is_integer(cache_max_bytes) and cache_max_bytes > 0 do
    ensure_table()
    seq = next_seq()
    key = {:entry, world_dir, path}

    if not :ets.update_element(@table, key, {3, seq}) do
      :ets.insert(@table, {key, size, seq})
      add_total(world_dir, size)
    end

    :ok
  end

  @doc "新发布一个按需缓存文件后登记体积，并在超预算时按 LRU 淘汰最冷条目。"
  @spec record_and_prune(
          Path.t(),
          Path.t(),
          non_neg_integer(),
          pos_integer(),
          pos_integer() | nil,
          atom()
        ) :: :ok
  def record_and_prune(_world_dir, _path, _size, _bake_min_level, nil, _lock_table), do: :ok

  def record_and_prune(world_dir, path, size, bake_min_level, cache_max_bytes, lock_table)
      when is_integer(cache_max_bytes) and cache_max_bytes > 0 do
    ensure_table()
    ensure_hydrated(world_dir, bake_min_level, lock_table)

    seq = next_seq()
    key = {:entry, world_dir, path}

    delta =
      case :ets.lookup(@table, key) do
        [{^key, old_size, _old_seq}] -> size - old_size
        [] -> size
      end

    :ets.insert(@table, {key, size, seq})
    total = add_total(world_dir, delta)

    if total > cache_max_bytes do
      prune_if_unlocked(world_dir, path, cache_max_bytes, lock_table)
    end

    :ok
  end

  @doc "当前 `world_dir` 在 ETS 中登记的按需磁盘缓存统计（供监控与测试观测）。"
  @spec stats(Path.t()) :: %{entries: non_neg_integer(), bytes: non_neg_integer()}
  def stats(world_dir) do
    ensure_table()

    entries =
      :ets.select(@table, [
        {{{:entry, world_dir, :"$1"}, :"$2", :_}, [], [:"$2"]}
      ])

    %{entries: length(entries), bytes: Enum.sum(entries)}
  end

  @doc "清理指定 `world_dir` 的内存追踪条目（测试隔离用）。"
  @spec reset(Path.t()) :: :ok
  def reset(world_dir) do
    ensure_table()
    :ets.match_delete(@table, {{:entry, world_dir, :_}, :_, :_})
    :ets.delete(@table, {:meta, world_dir})
    :ok
  end

  defp next_seq, do: System.unique_integer([:monotonic, :positive])

  defp add_total(world_dir, delta) do
    meta_key = {:meta, world_dir}

    try do
      :ets.update_counter(@table, meta_key, {2, delta})
    rescue
      ArgumentError ->
        :ets.insert_new(@table, {meta_key, max(delta, 0), false})

        case :ets.lookup(@table, meta_key) do
          [{^meta_key, total, _}] -> total
          [] -> max(delta, 0)
        end
    end
  end

  defp ensure_hydrated(world_dir, bake_min_level, lock_table) do
    meta_key = {:meta, world_dir}

    case :ets.lookup(@table, meta_key) do
      [{^meta_key, _total, true}] ->
        :ok

      _ ->
        lock_key = {:lru_hydrate, world_dir}

        if :ets.insert_new(lock_table, {lock_key, self()}) do
          try do
            hydrate_from_disk(world_dir, bake_min_level)
          after
            :ets.delete(lock_table, lock_key)
          end
        end

        :ok
    end
  end

  defp hydrate_from_disk(world_dir, bake_min_level) do
    max_level = max(bake_min_level - 1, 0)

    scanned =
      for level <- 0..max_level,
          dir = Path.join([world_dir, "baseline", "L#{level}"]),
          {:ok, names} <- [File.ls(dir)],
          name <- names,
          String.ends_with?(name, ".vxr"),
          path = Path.join(dir, name),
          {:ok, %File.Stat{size: size, mtime: mtime}} <- [File.stat(path, time: :posix)] do
        {path, size, mtime}
      end

    Enum.each(scanned, fn {path, size, mtime} ->
      # 用负的或较小 mtime 序号保证冷重启已有文件排在本次运行新访问文件之前。
      :ets.insert_new(@table, {{:entry, world_dir, path}, size, mtime - 1_000_000_000_000})
    end)

    total =
      :ets.select(@table, [
        {{{:entry, world_dir, :_}, :"$1", :_}, [], [:"$1"]}
      ])
      |> Enum.sum()

    :ets.insert(@table, {{:meta, world_dir}, total, true})
  end

  defp prune_if_unlocked(world_dir, protected_path, cache_max_bytes, lock_table) do
    lock_key = {:lru_prune, world_dir}

    if :ets.insert_new(lock_table, {lock_key, self()}) do
      try do
        do_prune(world_dir, protected_path, cache_max_bytes)
      after
        :ets.delete(lock_table, lock_key)
      end
    end
  end

  defp do_prune(world_dir, protected_path, cache_max_bytes) do
    entries =
      :ets.select(@table, [
        {{{:entry, world_dir, :"$1"}, :"$2", :"$3"}, [], [{{:"$3", :"$1", :"$2"}}]}
      ])

    total = Enum.reduce(entries, 0, fn {_seq, _path, size}, acc -> acc + size end)

    if total <= cache_max_bytes do
      :ets.insert(@table, {{:meta, world_dir}, total, true})
    else
      target = max(trunc(cache_max_bytes * 0.9), 0)

      {remaining, _evicted} =
        entries
        |> Enum.sort_by(&elem(&1, 0))
        |> Enum.reduce_while({total, 0}, fn {_seq, path, size}, {cur_total, evicted} ->
          cond do
            cur_total <= target ->
              {:halt, {cur_total, evicted}}

            path == protected_path ->
              {:cont, {cur_total, evicted}}

            true ->
              case File.rm(path) do
                :ok ->
                  :ets.delete(@table, {:entry, world_dir, path})
                  {:cont, {max(cur_total - size, 0), evicted + 1}}

                {:error, :enoent} ->
                  :ets.delete(@table, {:entry, world_dir, path})
                  {:cont, {max(cur_total - size, 0), evicted + 1}}

                {:error, _reason} ->
                  {:cont, {cur_total, evicted}}
              end
          end
        end)

      :ets.insert(@table, {{:meta, world_dir}, remaining, true})
    end
  end
end
