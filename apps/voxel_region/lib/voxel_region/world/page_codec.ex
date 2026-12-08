defmodule VoxelRegion.World.PageCodec do
  @moduledoc """
  全局系统功能：PG 页存储 `@page_format 3` 的紧凑二进制编解码（切片 S1）。

  所有新写入行均以 `"VXP3"` 魔数 + 1 字节类型码 + OTP 29 原生 `:zstd`（level 6）封装：
  - `kind 0`：通用 ETF 项（`globals`、`activity`、`overlay`、`damage`、`identity` 等）；
  - `kind 1`：紧凑 `16³` `refined` 子块（每子块共享 `owner_table` + `mat_table`，去重 12 B owner 头且零中间 Elixir Map）；
  - `kind 2`：紧凑 `16³` `epochs` 子块（直接存 `EpochChunk.data` 10 B/条有序记录，零中间 Map）；
  - `kind 3`：紧凑 `base` 地形页（直接存 `Payload.encode_terrain_body/1` 的 VXR4 正文，零 `SkinField.to_map` 展开）。

  读取侧同时前向兼容旧 `@page_format 2` 的 zlib ETF 行（首字节 `131`），支持现有线上数据库零停机平滑升级；
  非法魔数、损坏流、坐标错配或越界字段在信任边界一次性显式抛出 `ArgumentError`。
  """

  alias MmoContracts.Voxel.Payload
  alias VoxelRegion.{CollisionSource, EpochChunk, OverlayLog, RefinedSlots}

  @magic "VXP3"
  @kind_term 0
  @kind_refined 1
  @kind_epochs 2
  @kind_base 3
  @zstd_opts %{compressionLevel: 6}
  @edge VoxelRegion.Spatial.chunk_size()
  @max_chunk_cells @edge * @edge * @edge

  @doc "编码通用页段或全局行（ETF → Zstd-6）。"
  @spec encode_term(term()) :: binary()
  def encode_term(value) do
    raw = :erlang.term_to_binary(%{format: 1, value: value})
    compress(@kind_term, raw)
  end

  @doc "编码 `16³` `refined` 子块：子块级 `owner_table` + `mat_table` 去重，避免展开回旧 Elixir Map。"
  @spec encode_refined({integer(), integer(), integer()}, map()) :: binary()
  def encode_refined({cx, cy, cz} = chunk, cells) when is_map(cells) do
    sorted_cells =
      cells
      |> Enum.map(fn {cell, slots} ->
        if CollisionSource.chunk_coord(cell) != chunk do
          raise ArgumentError, "refined cell #{inspect(cell)} outside chunk #{inspect(chunk)}"
        end

        {local_cell_index(cell, chunk), RefinedSlots.new(slots)}
      end)
      |> Enum.reject(fn {_local, slots} -> RefinedSlots.size(slots) == 0 end)
      |> Enum.sort_by(&elem(&1, 0))

    {owners_rev, owner_map, mats_rev, mat_map} =
      Enum.reduce(sorted_cells, {[], %{}, [], %{}}, fn {_local, slots}, acc ->
        collect_tables(RefinedSlots.sorted_records(slots), acc)
      end)

    owners = Enum.reverse(owners_rev)
    mats = Enum.reverse(mats_rev)
    owner_count = length(owners)
    mat_count = length(mats)
    owner_width = index_width(owner_count)
    mat_width = index_width(mat_count)

    raw =
      IO.iodata_to_binary([
        <<cx::signed-little-32, cy::signed-little-32, cz::signed-little-32,
          owner_count::32-little>>,
        for({birth, occ} <- owners, do: <<birth::64-little, occ::32-little>>),
        <<mat_count::16-little>>,
        for(mat <- mats, do: <<mat::16-little>>),
        <<owner_width::8, mat_width::8, length(sorted_cells)::16-little>>,
        for {local, slots} <- sorted_cells do
          [
            <<local::16-little, RefinedSlots.size(slots)::16-little>>,
            pack_refined_slots(
              RefinedSlots.sorted_records(slots),
              mat_map,
              owner_map,
              mat_width,
              owner_width
            )
          ]
        end
      ])

    compress(@kind_refined, raw)
  end

  @doc "编码 `16³` `epochs` 子块：直接压缩 `EpochChunk.data` 有序二进制。"
  @spec encode_epochs({integer(), integer(), integer()}, EpochChunk.t()) :: binary()
  def encode_epochs({cx, cy, cz} = chunk, %EpochChunk{coord: coord, data: data}) do
    if coord != chunk do
      raise ArgumentError, "epoch chunk coord #{inspect(coord)} != unit #{inspect(chunk)}"
    end

    compress(
      @kind_epochs,
      <<cx::signed-little-32, cy::signed-little-32, cz::signed-little-32, data::binary>>
    )
  end

  @doc "编码 `base` 地形页：直接压缩规范 VXR4 地形正文（零 `SkinField.to_map` 展开）。"
  @spec encode_base({non_neg_integer(), {integer(), integer(), integer()}}, Payload.t()) ::
          binary()
  def encode_base(
        {level, {rx, ry, rz}} = key,
        %Payload{level: p_level, region: p_region} = payload
      ) do
    if {p_level, p_region} != key do
      raise ArgumentError,
            "base payload key #{inspect({p_level, p_region})} != unit #{inspect(key)}"
    end

    body = Payload.encode_terrain_body(payload)

    compress(
      @kind_base,
      <<level::8, rx::signed-little-32, ry::signed-little-32, rz::signed-little-32, body::binary>>
    )
  end

  @doc "解码通用载荷（`VXP3` kind 0 或旧 format 2 ETF），供 `globals` 与 `activity` 读取。"
  @spec decode_term(binary()) :: term()
  def decode_term(<<@magic, @kind_term::8, compressed::binary>>) do
    compressed
    |> decompress!()
    |> OverlayLog.term()
    |> unwrap_term!()
  end

  def decode_term(<<131, _::binary>> = legacy) do
    legacy |> OverlayLog.term() |> unwrap_term!()
  end

  def decode_term(other),
    do:
      raise(
        ArgumentError,
        "unsupported page term payload: #{inspect(binary_part(other, 0, min(8, byte_size(other))))}"
      )

  @doc "按单元类型解码存储行载荷，同时前向兼容旧 format 2 ETF 行。"
  @spec decode_unit(tuple(), binary()) :: term()
  def decode_unit({:chunk, :refined, chunk}, <<@magic, @kind_refined::8, compressed::binary>>) do
    compressed |> decompress!() |> decode_refined_raw(chunk)
  end

  def decode_unit({:chunk, :epochs, chunk}, <<@magic, @kind_epochs::8, compressed::binary>>) do
    compressed |> decompress!() |> decode_epochs_raw(chunk)
  end

  def decode_unit({:page, :base, key}, <<@magic, @kind_base::8, compressed::binary>>) do
    compressed |> decompress!() |> decode_base_raw(key)
  end

  def decode_unit({:page, :base, _key}, <<@magic, @kind_term::8, _::binary>> = payload) do
    case decode_term(payload) do
      nil -> nil
      %Payload{} = p -> Payload.admit(p)
      other -> raise ArgumentError, "unexpected base term payload: #{inspect(other)}"
    end
  end

  def decode_unit(unit, <<@magic, @kind_term::8, _::binary>> = payload) do
    value = decode_term(payload)
    admit_legacy(unit, value)
  end

  def decode_unit(unit, <<131, _::binary>> = legacy) do
    value = decode_term(legacy)
    admit_legacy(unit, value)
  end

  def decode_unit(unit, other) do
    raise ArgumentError,
          "invalid page payload for #{inspect(unit)}: #{inspect(binary_part(other, 0, min(8, byte_size(other))))}"
  end

  # ---- 内部编解码实现

  defp admit_legacy({:chunk, :refined, _}, value),
    do: Map.new(value, fn {cell, slots} -> {cell, RefinedSlots.from_map(slots)} end)

  defp admit_legacy({:chunk, :epochs, chunk}, value),
    do: EpochChunk.from_map(chunk, value)

  defp admit_legacy({:page, :base, _}, nil), do: nil
  defp admit_legacy({:page, :base, _}, value), do: Payload.admit(value)
  defp admit_legacy(_unit, value), do: value

  defp unwrap_term!(%{format: 1, value: value}), do: value

  defp unwrap_term!(other),
    do: raise(ArgumentError, "invalid page term envelope: #{inspect(other)}")

  defp compress(kind, raw) do
    compressed = :zstd.compress(raw, @zstd_opts) |> IO.iodata_to_binary()
    <<@magic, kind::8, compressed::binary>>
  end

  defp decompress!(compressed) do
    :zstd.decompress(compressed) |> IO.iodata_to_binary()
  rescue
    error -> raise ArgumentError, "corrupted VXP3 zstd stream: #{Exception.message(error)}"
  end

  defp collect_tables(<<>>, acc), do: acc

  defp collect_tables(
         <<_slot::16-little, mat::16-little, birth::64-little, occ::32-little, rest::binary>>,
         {owners_rev, owner_map, mats_rev, mat_map}
       ) do
    owner = {birth, occ}

    {owners_rev, owner_map} =
      case Map.fetch(owner_map, owner) do
        {:ok, _} -> {owners_rev, owner_map}
        :error -> {[owner | owners_rev], Map.put(owner_map, owner, map_size(owner_map))}
      end

    {mats_rev, mat_map} =
      case Map.fetch(mat_map, mat) do
        {:ok, _} -> {mats_rev, mat_map}
        :error -> {[mat | mats_rev], Map.put(mat_map, mat, map_size(mat_map))}
      end

    collect_tables(rest, {owners_rev, owner_map, mats_rev, mat_map})
  end

  defp index_width(count) when count <= 256, do: 1
  defp index_width(count) when count <= 65_536, do: 2
  defp index_width(_count), do: 4

  defp pack_refined_slots(<<>>, _mat_map, _owner_map, _mw, _ow), do: []

  defp pack_refined_slots(
         <<slot::16-little, mat::16-little, birth::64-little, occ::32-little, rest::binary>>,
         mat_map,
         owner_map,
         mw,
         ow
       ) do
    mi = Map.fetch!(mat_map, mat)
    oi = Map.fetch!(owner_map, {birth, occ})

    [
      <<slot::16-little, pack_uint(mi, mw)::binary, pack_uint(oi, ow)::binary>>
      | pack_refined_slots(rest, mat_map, owner_map, mw, ow)
    ]
  end

  defp pack_uint(v, 1), do: <<v::8>>
  defp pack_uint(v, 2), do: <<v::16-little>>
  defp pack_uint(v, 4), do: <<v::32-little>>

  defp decode_refined_raw(
         <<cx::signed-little-32, cy::signed-little-32, cz::signed-little-32,
           owner_count::32-little, owners_bin::binary-size(owner_count * 12),
           mat_count::16-little, mats_bin::binary-size(mat_count * 2), owner_width::8,
           mat_width::8, cell_count::16-little, body::binary>>,
         expected_chunk
       )
       when owner_width in [1, 2, 4] and mat_width in [1, 2] and cell_count <= @max_chunk_cells do
    if {cx, cy, cz} != expected_chunk do
      raise ArgumentError,
            "refined payload chunk #{inspect({cx, cy, cz})} != #{inspect(expected_chunk)}"
    end

    owners =
      owners_bin
      |> parse_owners()
      |> List.to_tuple()

    mats =
      mats_bin
      |> parse_mats()
      |> List.to_tuple()

    {cells, <<>>} =
      decode_refined_cells(
        body,
        cell_count,
        -1,
        expected_chunk,
        owners,
        mats,
        owner_width,
        mat_width,
        %{}
      )

    cells
  end

  defp decode_refined_raw(_, expected_chunk),
    do: raise(ArgumentError, "malformed VXP3 refined payload for #{inspect(expected_chunk)}")

  defp parse_owners(<<>>), do: []

  defp parse_owners(<<birth::64-little, occ::32-little, rest::binary>>),
    do: [{birth, occ} | parse_owners(rest)]

  defp parse_mats(<<>>), do: []

  defp parse_mats(<<mat::16-little, rest::binary>>) when mat >= 1,
    do: [mat | parse_mats(rest)]

  defp parse_mats(_), do: raise(ArgumentError, "invalid material id 0 in VXP3 refined palette")

  defp decode_refined_cells(rest, 0, _prev_local, _chunk, _owners, _mats, _ow, _mw, acc),
    do: {acc, rest}

  defp decode_refined_cells(
         <<local::16-little, slot_count::16-little, rest::binary>>,
         remaining,
         prev_local,
         chunk,
         owners,
         mats,
         ow,
         mw,
         acc
       )
       when local > prev_local and local < @max_chunk_cells and slot_count in 1..512 do
    entry_bytes = 2 + mw + ow
    need = slot_count * entry_bytes

    case rest do
      <<slots_bin::binary-size(^need), tail::binary>> ->
        records = unpack_refined_slots(slots_bin, owners, mats, ow, mw)
        cell = global_cell(chunk, local)
        slots = RefinedSlots.from_records(records)

        decode_refined_cells(
          tail,
          remaining - 1,
          local,
          chunk,
          owners,
          mats,
          ow,
          mw,
          Map.put(acc, cell, slots)
        )

      _ ->
        raise ArgumentError, "truncated VXP3 refined cell slots in #{inspect(chunk)}"
    end
  end

  defp decode_refined_cells(_, _, _, chunk, _, _, _, _, _),
    do: raise(ArgumentError, "invalid or unsorted VXP3 refined cell in #{inspect(chunk)}")

  defp unpack_refined_slots(bin, owners, mats, ow, mw) do
    unpack_refined_slots(bin, owners, mats, ow, mw, []) |> IO.iodata_to_binary()
  end

  defp unpack_refined_slots(<<>>, _owners, _mats, _ow, _mw, acc), do: Enum.reverse(acc)

  defp unpack_refined_slots(<<slot::16-little, rest::binary>>, owners, mats, ow, mw, acc) do
    {mi, rest} = read_uint(rest, mw)
    {oi, rest} = read_uint(rest, ow)

    if mi >= tuple_size(mats) or oi >= tuple_size(owners) do
      raise ArgumentError, "VXP3 refined palette index out of range"
    end

    mat = elem(mats, mi)
    {birth, occ} = elem(owners, oi)
    record = <<slot::16-little, mat::16-little, birth::64-little, occ::32-little>>
    unpack_refined_slots(rest, owners, mats, ow, mw, [record | acc])
  end

  defp read_uint(<<v::8, rest::binary>>, 1), do: {v, rest}
  defp read_uint(<<v::16-little, rest::binary>>, 2), do: {v, rest}
  defp read_uint(<<v::32-little, rest::binary>>, 4), do: {v, rest}

  defp decode_epochs_raw(
         <<cx::signed-little-32, cy::signed-little-32, cz::signed-little-32, data::binary>>,
         expected_chunk
       ) do
    if {cx, cy, cz} != expected_chunk do
      raise ArgumentError,
            "epochs payload chunk #{inspect({cx, cy, cz})} != #{inspect(expected_chunk)}"
    end

    EpochChunk.from_records(expected_chunk, data)
  end

  defp decode_epochs_raw(_, expected_chunk),
    do: raise(ArgumentError, "malformed VXP3 epochs payload for #{inspect(expected_chunk)}")

  defp decode_base_raw(
         <<level::8, rx::signed-little-32, ry::signed-little-32, rz::signed-little-32,
           body::binary>>,
         {expected_level, expected_region}
       ) do
    if level != expected_level or {rx, ry, rz} != expected_region do
      raise ArgumentError,
            "base payload key #{inspect({level, {rx, ry, rz}})} != #{inspect({expected_level, expected_region})}"
    end

    case Payload.decode_body(body, 4) do
      {:ok, payload} ->
        %{payload | level: level, region: {rx, ry, rz}}

      {:error, reason} ->
        raise ArgumentError, "invalid VXP3 base payload body: #{inspect(reason)}"
    end
  end

  defp decode_base_raw(_, key),
    do: raise(ArgumentError, "malformed VXP3 base payload for #{inspect(key)}")

  defp local_cell_index({x, y, z}, {cx, cy, cz}),
    do: x - cx * @edge + @edge * (y - cy * @edge + @edge * (z - cz * @edge))

  defp global_cell({cx, cy, cz}, local) do
    lx = rem(local, @edge)
    ly = rem(div(local, @edge), @edge)
    lz = div(local, @edge * @edge)
    {cx * @edge + lx, cy * @edge + ly, cz * @edge + lz}
  end
end
