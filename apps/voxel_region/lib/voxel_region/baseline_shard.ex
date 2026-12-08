defmodule VoxelRegion.BaselineShard do
  @moduledoc """
  分类：全局系统功能。服务端远景只读基线（默认 `L3–L5`）的 `8×8` XZ 线性分片容器（切片 S3）。

  复用 `MmoContracts.WorldPackShard` 的 `"VXFT"` footer-table 格式（DRY）：
  - 按 `sx = floor_div(rx, 8)`、`sz = floor_div(rz, 8)` 将最多 `8×8` 列的所有 mixed `ry` 归并入单个 `.vxshard` 文件；
  - 16 km 世界 `L3–L5` 从数千个零碎 `.vxr` 收敛为约 20 个分片，64 km 世界从百万文件收敛为 ~270 个分片；
  - 载荷字节保持冻结 VXR4 逐字节不变，客户端线协议零改动；
  - 写入使用同目录临时文件 + `File.rename!/2` 原子发布；读取仅读尾部 footer 并单次 `pread` 命中段；
    坏分片显式返回错误，不静默忽略或降级。
  """

  alias MmoContracts.WorldPackShard

  @shard_span 8

  @type coord :: {integer(), integer(), integer()}
  @type shard_coord :: {integer(), integer()}

  @doc "单个分片覆盖的 XZ region 边长（8×8）。"
  @spec shard_span() :: pos_integer()
  def shard_span, do: @shard_span

  @doc "region 坐标所属的 `8×8` XZ 分片坐标 `{sx, sz}`。"
  @spec shard_coord(coord()) :: shard_coord()
  def shard_coord({rx, _ry, rz}),
    do: {Integer.floor_div(rx, @shard_span), Integer.floor_div(rz, @shard_span)}

  @doc "某 level 的分片目录路径。"
  @spec shard_dir(Path.t(), non_neg_integer()) :: Path.t()
  def shard_dir(world_dir, level),
    do: Path.join([world_dir, "baseline", "shards", "L#{level}"])

  @doc "某分片文件的完整路径。"
  @spec shard_path_for(Path.t(), non_neg_integer(), shard_coord()) :: Path.t()
  def shard_path_for(world_dir, level, {sx, sz}),
    do: Path.join(shard_dir(world_dir, level), "s_#{sx}_#{sz}.vxshard")

  @doc "某 region 所在分片文件的完整路径。"
  @spec shard_path(Path.t(), non_neg_integer(), coord()) :: Path.t()
  def shard_path(world_dir, level, region),
    do: shard_path_for(world_dir, level, shard_coord(region))

  @doc "列出某 level 已落盘的所有 `.vxshard` 文件路径（升序）。"
  @spec shard_files(Path.t(), non_neg_integer()) :: [Path.t()]
  def shard_files(world_dir, level) do
    dir = shard_dir(world_dir, level)

    case File.ls(dir) do
      {:ok, names} ->
        names
        |> Enum.filter(&String.ends_with?(&1, ".vxshard"))
        |> Enum.sort()
        |> Enum.map(&Path.join(dir, &1))

      {:error, :enoent} ->
        []
    end
  end

  @doc """
  从分片中按 region 坐标随机读取 VXR4 载荷字节。

  - 分片文件不存在返回 `{:error, :enoent}`；
  - 分片存在但不含该 region 返回 `{:error, :not_found}`；
  - 分片 footer 或偏移损坏显式返回 `{:error, {:corrupt_shard, reason}}`。
  """
  @spec read_region(Path.t(), non_neg_integer(), coord()) ::
          {:ok, binary()} | {:error, :enoent | :not_found | {:corrupt_shard, term()}}
  def read_region(world_dir, level, region) do
    path = shard_path(world_dir, level, region)

    case WorldPackShard.fetch_file(path, region) do
      {:ok, bytes} -> {:ok, bytes}
      {:error, :enoent} -> {:error, :enoent}
      {:error, :not_found} -> {:error, :not_found}
      {:error, reason} -> {:error, {:corrupt_shard, reason}}
    end
  end

  @doc "仅读某 level 所有分片文件的 footer，汇总已存在的 region 坐标集合；发现损坏分片显式报错。"
  @spec present_coords(Path.t(), non_neg_integer()) ::
          {:ok, MapSet.t(coord())} | {:error, {:corrupt_shard, Path.t(), term()}}
  def present_coords(world_dir, level) do
    world_dir
    |> shard_files(level)
    |> Enum.reduce_while({:ok, MapSet.new()}, fn path, {:ok, acc} ->
      case WorldPackShard.footer_summary_file(path) do
        {:ok, %{local_coords: coords}} ->
          {:cont, {:ok, MapSet.union(acc, coords)}}

        {:error, reason} ->
          {:halt, {:error, {:corrupt_shard, path, reason}}}
      end
    end)
  end

  @doc """
  原子写入或合并发布一个 `.vxshard` 文件。

  若目标分片已存在，先保留其中未被 `new_entries` 覆盖的既有条目，再与 `new_entries` 按坐标升序打包，
  通过临时文件 + `File.rename!/2` 原子替换。
  """
  @spec upsert_shard(Path.t(), [{coord(), binary()}]) :: :ok
  def upsert_shard(path, new_entries) when is_list(new_entries) and new_entries != [] do
    new_map = Map.new(new_entries)

    merged =
      case read_existing_entries(path) do
        {:ok, existing} ->
          existing
          |> Enum.reject(fn {coord, _} -> Map.has_key?(new_map, coord) end)
          |> Kernel.++(Map.to_list(new_map))

        {:error, :enoent} ->
          Map.to_list(new_map)
      end

    entries =
      merged
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {coord, payload} -> %{local_coord: coord, payload: payload} end)

    {:ok, blob} = WorldPackShard.encode(entries)
    File.mkdir_p!(Path.dirname(path))
    tmp = path <> ".#{System.pid()}.#{System.unique_integer([:positive, :monotonic])}.tmp"
    File.write!(tmp, blob)
    File.rename!(tmp, path)
    :ok
  end

  defp read_existing_entries(path) do
    case WorldPackShard.footer_summary_file(path) do
      {:ok, %{local_coords: coords}} ->
        entries =
          Enum.map(coords, fn coord ->
            {:ok, payload} = WorldPackShard.fetch_file(path, coord)
            {coord, payload}
          end)

        {:ok, entries}

      {:error, :enoent} ->
        {:error, :enoent}

      {:error, reason} ->
        raise "corrupt baseline shard #{path}: #{inspect(reason)}"
    end
  end
end
