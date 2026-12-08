defmodule VoxelRegion.FloatingIslandSeam do
  @moduledoc """
  分类：全局系统功能（浮空岛接缝双域只读碰撞合并，切片 F6）。

  当角色沿大陆直达大桥进入浮空岛接缝碰撞带（`MmoContracts.FloatingIsland.seam_collision_query/5`
  返回 `{:inject, ...}`）时，将对面域的 `%ChunkOccupancy{}` 按 `16 m` 整除对齐的 `chunk_offset`
  平移并按格并集并入当前域快照，供 `SceneServer.Movement.CollisionUpdates` 与 Rapier 物理世界直接消费：

  - 保持绝对只读，绝不回写任一 `VoxelRegion.World`；
  - 坐标与 `origin_m` 按精确整数 chunk 偏移平移，零浮点拼接缝隙；
  - 合并结果按 `coord` 严格升序排列，满足原生碰撞 NIF 契约。
  """

  alias MmoContracts.Voxel.{CanonicalSnapshot, ChunkOccupancy}

  @doc "将对面域的单个 `%ChunkOccupancy{}` 按整数 `chunk_offset = {dx, dy, dz}` 平移到当前域坐标。"
  @spec shift_chunk(ChunkOccupancy.t(), {integer(), integer(), integer()}) :: ChunkOccupancy.t()
  def shift_chunk(
        %ChunkOccupancy{coord: {cx, cy, cz}, n: n, scale_m: scale, origin_m: {ox, oy, oz}} = chunk,
        {dx, dy, dz}
      )
      when is_integer(dx) and is_integer(dy) and is_integer(dz) do
    span = n * scale

    %{
      chunk
      | coord: {cx + dx, cy + dy, cz + dz},
        origin_m: {ox + dx * span, oy + dy * span, oz + dz * span}
    }
  end

  @doc """
  合并两份同维度 `cells` 占用字节（非零实心/水体取并集；主域非空优先）。
  若任一侧全零直接返回另一侧原二进制，避免不必要拷贝。
  """
  @spec merge_chunk_cells(binary(), binary()) :: binary()
  def merge_chunk_cells(primary, secondary)
      when is_binary(primary) and is_binary(secondary) and byte_size(primary) == byte_size(secondary) do
    cond do
      all_zero?(secondary) -> primary
      all_zero?(primary) -> secondary
      true -> do_merge_cells(primary, secondary, [])
    end
  end

  @doc """
  将 `secondary_chunks` 按 `chunk_offset` 平移后与 `primary_chunks` 按 `coord` 合并并升序排序。
  """
  @spec merge_seam_chunks(
          [ChunkOccupancy.t()],
          [ChunkOccupancy.t()],
          {integer(), integer(), integer()}
        ) :: [ChunkOccupancy.t()]
  def merge_seam_chunks(primary_chunks, secondary_chunks, {dx, dy, dz} = offset)
      when is_list(primary_chunks) and is_list(secondary_chunks) and
             is_integer(dx) and is_integer(dy) and is_integer(dz) do
    primary_map = Map.new(primary_chunks, &{&1.coord, &1})

    merged =
      Enum.reduce(secondary_chunks, primary_map, fn sec, acc ->
        shifted = shift_chunk(sec, offset)

        Map.update(acc, shifted.coord, shifted, fn existing ->
          %{existing | cells: merge_chunk_cells(existing.cells, shifted.cells)}
        end)
      end)

    merged
    |> Map.values()
    |> Enum.sort_by(& &1.coord)
  end

  @doc "将对面域接缝碰撞 chunk 注入 `%CanonicalSnapshot{}`（不改 `regions` 与 `transaction_seq`）。"
  @spec inject_into_snapshot(
          CanonicalSnapshot.t(),
          [ChunkOccupancy.t()],
          {integer(), integer(), integer()}
        ) :: CanonicalSnapshot.t()
  def inject_into_snapshot(%CanonicalSnapshot{} = snapshot, [], _offset), do: snapshot

  def inject_into_snapshot(%CanonicalSnapshot{chunks: primary} = snapshot, secondary, offset) do
    %{snapshot | chunks: merge_seam_chunks(primary, secondary, offset)}
  end

  defp all_zero?(<<>>), do: true
  defp all_zero?(<<0::64, rest::binary>>), do: all_zero?(rest)
  defp all_zero?(<<0, rest::binary>>), do: all_zero?(rest)
  defp all_zero?(_), do: false

  defp do_merge_cells(<<>>, <<>>, acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()

  defp do_merge_cells(<<0, rest_a::binary>>, <<b, rest_b::binary>>, acc),
    do: do_merge_cells(rest_a, rest_b, [b | acc])

  defp do_merge_cells(<<a, rest_a::binary>>, <<_b, rest_b::binary>>, acc),
    do: do_merge_cells(rest_a, rest_b, [a | acc])
end
