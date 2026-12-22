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
      when is_binary(primary) and is_binary(secondary) and
             byte_size(primary) == byte_size(secondary) do
    cond do
      ChunkOccupancy.all_zero?(secondary) -> primary
      ChunkOccupancy.all_zero?(primary) -> secondary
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
          merge_two_chunks(existing, shifted)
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

  @doc """
  判断主世界 L0 区域盒 `{l0_min, l0_max_exclusive}`（单位 64 m tile）是否与浮空岛三维包络相交。
  不重叠时主世界低空快照可 O(1) 跳过浮空岛读取，零额外开销。
  """
  @spec box_overlaps_island?(
          {{integer(), integer(), integer()}, {integer(), integer(), integer()}},
          MmoContracts.FloatingIsland.t(),
          {integer(), integer(), integer()}
        ) :: boolean()
  def box_overlaps_island?(
        {{tx0, ty0, tz0}, {tx1, ty1, tz1}},
        %MmoContracts.FloatingIsland{envelope: env},
        {ax, ay, az}
      ) do
    {bmin_x, bmin_y, bmin_z} = {tx0 * 64, ty0 * 64, tz0 * 64}
    {bmax_x, bmax_y, bmax_z} = {tx1 * 64, ty1 * 64, tz1 * 64}
    {imin_x, imax_x} = {ax - env.radius_m, ax + env.radius_m}
    {imin_y, imax_y} = {ay + env.min_y, ay + env.max_y}
    {imin_z, imax_z} = {az - env.radius_m, az + env.radius_m}

    bmax_x > imin_x and bmin_x < imax_x and
      bmax_y > imin_y and bmin_y < imax_y and
      bmax_z > imin_z and bmin_z < imax_z
  end

  @doc "将主世界 L0 区域盒（64 m tile）映射到覆盖同一空间范围的浮空岛局部 L0 区域盒。"
  @spec island_local_box(
          {{integer(), integer(), integer()}, {integer(), integer(), integer()}},
          {integer(), integer(), integer()}
        ) :: {{integer(), integer(), integer()}, {integer(), integer(), integer()}}
  def island_local_box({{tx0, ty0, tz0}, {tx1, ty1, tz1}}, {ax, ay, az}) do
    lmin_x = Integer.floor_div(tx0 * 64 - ax, 64)
    lmin_y = Integer.floor_div(ty0 * 64 - ay, 64)
    lmin_z = Integer.floor_div(tz0 * 64 - az, 64)
    lmax_x = ceil_div(tx1 * 64 - ax, 64)
    lmax_y = ceil_div(ty1 * 64 - ay, 64)
    lmax_z = ceil_div(tz1 * 64 - az, 64)
    {{lmin_x, lmin_y, lmin_z}, {lmax_x, lmax_y, lmax_z}}
  end

  @doc """
  将浮空岛局部 `%CanonicalSnapshot{}` 合并入主世界同窗 `%CanonicalSnapshot{}`：
  - 碰撞 `chunks` 按精确 16 m chunk 偏移 `{ax/16, ay/16, az/16}` 裁窗并集并入，供服务端 Rapier 物理使用；
  - 当 `anchor` 64 m 整除对齐时，同步将浮空岛 L0 区域载荷无损重标（coord / seq / cv）并替换主世界空域区域，
    使客户端 `FMmoCollisionHistory` 预测物理与服务端 100% 逐格一致。
  """
  @spec merge_with_island_snapshot(
          CanonicalSnapshot.t(),
          CanonicalSnapshot.t(),
          {integer(), integer(), integer()}
        ) :: CanonicalSnapshot.t() | {:error, :fine_unsupported}
  def merge_with_island_snapshot(main, island, anchor) do
    # 域重标只适用于旧载荷。绝不覆盖主域 Fine 或复用岛域的 birth_seq。
    if Enum.any?([main, island], fn snap ->
         Enum.any?(snap.regions, &match?({_, <<"VXR", v, _::binary>>} when v in [?E, ?F], &1))
       end), do: {:error, :fine_unsupported}, else: merge_ordinary(main, island, anchor)
  end

  defp merge_ordinary(
         %CanonicalSnapshot{
           l0_min: {tx0, ty0, tz0},
           l0_max_exclusive: {tx1, ty1, tz1},
           transaction_seq: seq,
           content_version: cv,
           regions: main_regions
         } = main_snap,
         %CanonicalSnapshot{chunks: island_chunks, regions: island_regions},
         {ax, ay, az}
       )
       when rem(ax, 16) == 0 and rem(ay, 16) == 0 and rem(az, 16) == 0 do
    chunk_offset = {div(ax, 16), div(ay, 16), div(az, 16)}
    {cdx, cdy, cdz} = chunk_offset
    {cmin_x, cmin_y, cmin_z} = {tx0 * 4, ty0 * 4, tz0 * 4}
    {cmax_x, cmax_y, cmax_z} = {tx1 * 4, ty1 * 4, tz1 * 4}

    in_window_chunks =
      Enum.filter(island_chunks, fn %ChunkOccupancy{coord: {cx, cy, cz}} ->
        sx = cx + cdx
        sy = cy + cdy
        sz = cz + cdz

        sx >= cmin_x and sx < cmax_x and
          sy >= cmin_y and sy < cmax_y and
          sz >= cmin_z and sz < cmax_z
      end)

    merged_chunks_snap = inject_into_snapshot(main_snap, in_window_chunks, chunk_offset)

    merged_regions =
      if rem(ax, 64) == 0 and rem(ay, 64) == 0 and rem(az, 64) == 0 do
        {rdx, rdy, rdz} = {div(ax, 64), div(ay, 64), div(az, 64)}

        island_by_main_coord =
          Map.new(island_regions, fn {{lx, ly, lz}, bytes} ->
            main_coord = {lx + rdx, ly + rdy, lz + rdz}
            {main_coord, MmoContracts.Voxel.Codec.restamp_payload(bytes, main_coord, seq, cv)}
          end)

        Enum.map(main_regions, fn {coord, main_bytes} ->
          case Map.fetch(island_by_main_coord, coord) do
            {:ok, island_bytes} -> {coord, island_bytes}
            :error -> {coord, main_bytes}
          end
        end)
      else
        main_regions
      end

    %{merged_chunks_snap | regions: merged_regions}
  end

  defp merge_two_chunks(
         %ChunkOccupancy{cells: a} = primary,
         %ChunkOccupancy{cells: b} = secondary
       ) do
    cond do
      ChunkOccupancy.all_zero?(b) ->
        primary

      ChunkOccupancy.all_zero?(a) ->
        secondary

      true ->
        dense_a = ChunkOccupancy.unpack_dense(a)
        dense_b = ChunkOccupancy.unpack_dense(b)

        cond do
          byte_size(dense_a) == byte_size(dense_b) and primary.n == secondary.n ->
            %{primary | cells: merge_chunk_cells(dense_a, dense_b)}

          primary.n < secondary.n and rem(secondary.n, primary.n) == 0 ->
            ratio = div(secondary.n, primary.n)
            upsampled = upsample_cells(dense_a, primary.n, ratio)
            %{secondary | cells: merge_chunk_cells(upsampled, dense_b)}

          secondary.n < primary.n and rem(primary.n, secondary.n) == 0 ->
            ratio = div(primary.n, secondary.n)
            upsampled = upsample_cells(dense_b, secondary.n, ratio)
            %{primary | cells: merge_chunk_cells(dense_a, upsampled)}
        end
    end
  end

  defp upsample_cells(cells, n, ratio) do
    for z <- 0..(n - 1),
        _rz <- 1..ratio,
        y <- 0..(n - 1),
        _ry <- 1..ratio,
        x <- 0..(n - 1),
        into: <<>> do
      v = :binary.at(cells, (z * n + y) * n + x)
      :binary.copy(<<v>>, ratio)
    end
  end

  defp ceil_div(a, b) when b > 0, do: -Integer.floor_div(-a, b)

  defp do_merge_cells(<<>>, <<>>, acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()

  defp do_merge_cells(<<0, rest_a::binary>>, <<b, rest_b::binary>>, acc),
    do: do_merge_cells(rest_a, rest_b, [b | acc])

  defp do_merge_cells(<<a, rest_a::binary>>, <<_b, rest_b::binary>>, acc),
    do: do_merge_cells(rest_a, rest_b, [a | acc])
end
