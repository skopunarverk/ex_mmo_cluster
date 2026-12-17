defmodule VoxelRegion.Prefab.MechanismCodec do
  @moduledoc "VXPD v5–v9 的有界尾段。格引用为已排序微格、宏格拼接表的零基序号。"
  alias VoxelRegion.{Assembly, Magic.CouplingProgram, Prefab}
  @max_ir VoxelRegion.Magic.Program.hard_limits().program_max_bytes

  defp keys(cells, macros) do
    Enum.map(cells, &{:micro, elem(&1, 0)}) ++ Enum.map(macros, &{:macro, elem(&1, 0)})
  end

  defp version(mounts) do
    cond do
      Enum.any?(mounts, &match?({:indicator, _, _}, &1.program)) -> 9
      Enum.any?(mounts, &match?({:thermal, _}, &1.program)) -> 8
      Enum.any?(mounts, &(not is_nil(&1[:source]))) -> 7
      Enum.any?(mounts, &(Map.get(&1, :face, 0) !== 0)) -> 6
      true -> 5
    end
  end

  # 格心定义沿用 v5，挂点记录没有面号字段。
  defp face_bits(5), do: 0
  defp face_bits(_), do: 8

  defp encode_source(7, nil), do: <<0::16>>

  defp encode_source(version, %{digest: digest, bytes: ir})
       when version in 7..9 and byte_size(digest) == 32 and byte_size(ir) in 1..@max_ir,
       do: <<byte_size(ir)::little-16, digest::binary, ir::binary>>

  defp encode_source(version, _) when version in 7..9,
    do: raise(ArgumentError, "术式字节或目录摘要无法编码")

  defp encode_source(_, _), do: <<>>

  @doc "返回 {版本, 尾段}。部件、挂点保留声明次序，单件内部按格序号规范化。"
  def encode(%{parts: parts, mounts: mounts}, cells, macros) do
    if length(parts) not in 1..8 or length(mounts) > 6 or length(cells) + length(macros) > 128,
      do: raise(ArgumentError, "机构数量超限")

    indices = keys(cells, macros) |> Enum.with_index() |> Map.new()
    ids = Map.new(Enum.with_index(parts), fn {p, i} -> {p.id, i} end)

    version = version(mounts)

    if version == 9 and
         (Enum.any?(parts, &(&1.role != :fixed)) or
            Enum.any?(mounts, &(not match?({:indicator, _, _}, &1.program)))) do
      raise ArgumentError, "固定指示面灯不得与动件或其他挂点混装"
    end

    face_bits = face_bits(version)

    tail = [
      <<length(parts)>>,
      for p <- parts do
        if not valid_id?(p.id) or length(p.cells) > 128, do: raise(ArgumentError, "部件无法编码")
        refs = Enum.map(p.cells, &Map.fetch!(indices, &1)) |> Enum.sort()
        role = Map.fetch!(%{fixed: 0, dynamic: 1}, p.role)
        [<<byte_size(p.id), p.id::binary, role, length(refs)>>, refs]
      end,
      <<length(mounts)>>,
      for m <- mounts do
        {scale, {x, y, z}} = m.cell
        face = Map.get(m, :face, 0)

        {kind, j, q, b, r, w} =
          case m.program do
            {:coupling, o} ->
              {0, o[:energy_j], fixed(o[:q_j_kg], 1000), fixed(o[:b_per_s], 100),
               fixed(o[:radius_m], 100), 0}

            {:glow, w, j} ->
              {1, j, 0, 0, 0, w}

            {:indicator, w, j} ->
              {3, j, 0, 0, 0, w}

            {:thermal, j} ->
              {2, j, 0, 0, 0, 0}
          end

        unless valid_id?(m.id) and face in 0..6 and q in -32_768_000..32_767_999 and b in 0..10000 and
                 r in 0..65535 and
                 j in 1..0xFFFFFFFF and w in 0..0xFFFFFFFF and
                 Enum.all?([x, y, z], &(&1 in -2_147_483_648..2_147_483_647)),
               do: raise(ArgumentError, "挂点无法编码")

        <<byte_size(m.id), m.id::binary, Map.fetch!(ids, m.part),
          Map.fetch!(%{macro: 0, micro: 1}, scale), x::signed-little-32, y::signed-little-32,
          z::signed-little-32, kind, j::little-32, q::signed-little-32, b::little-16,
          r::little-16, w::little-32, if(m[:auto_trimmed], do: 1, else: 0), face::size(face_bits),
          encode_source(version, m[:source])::binary>>
      end
    ]

    {version, tail}
  end

  defp fixed(v, n) do
    x = round(v * n)
    if x / n != v, do: raise(ArgumentError, "参数无法精确量化")
    x
  end

  @doc "严格检查完整覆盖、顺序、实体挂点、IR 及编译预算。"
  def decode(version, <<n, tail::binary>>, cells, macros) when version in 5..9 and n in 1..8 do
    face_bits = face_bits(version)
    table = keys(cells, macros)

    {parts, <<count, tail::binary>>} =
      Enum.map_reduce(1..n, tail, fn _, bytes ->
        <<len, id::binary-size(len), role, size, refs::binary-size(size), rest::binary>> = bytes
        true = valid_id?(id) and role in 0..1 and size > 0
        refs = :binary.bin_to_list(refs)
        true = Enum.sort(Enum.uniq(refs)) == refs and List.last(refs) < length(table)
        keys = Enum.map(refs, &Enum.at(table, &1))
        :ok = Assembly.connected(Enum.map(keys, &%{key: &1}))
        {%{id: id, role: if(role == 0, do: :fixed, else: :dynamic), cells: keys}, rest}
      end)

    true = Enum.uniq_by(parts, & &1.id) == parts
    true = Enum.sort(Enum.flat_map(parts, & &1.cells)) == Enum.sort(table)

    # 热板和指示灯全部固定，其他机构至少含一个动件。
    if version >= 8 do
      true =
        count in 1..if(version == 8, do: 1, else: 4) and Enum.all?(parts, &(&1.role == :fixed))
    else
      true = count <= 6 and Enum.any?(parts, &(&1.role == :dynamic))
    end

    catalog = if version < 8, do: CouplingProgram.catalog()
    # 首条玩家术式决定本定义的目录，后续挂点复用已验明的目录。
    {mounts, {<<>>, _}} =
      Enum.map_reduce(1..count//1, {tail, nil}, fn i, {bytes, magic} ->
        <<len, id::binary-size(len), index, scale, x::signed-little-32, y::signed-little-32,
          z::signed-little-32, kind, j::little-32, q::signed-little-32, b::little-16,
          r::little-16, w::little-32, auto, face::size(^face_bits), rest::binary>> = bytes

        true = valid_id?(id) and index < n and scale in 0..1 and auto in 0..1
        p = Enum.at(parts, index)
        key = {if(scale == 0, do: :macro, else: :micro), {x, y, z}}
        true = key in p.cells

        if version >= 8 do
          true =
            kind == if(version == 8, do: 2, else: 3) and auto == 0 and face in 1..6 and
              exposed?(table, key, face)
        else
          true =
            face == 0 or
              (face in 1..6 and kind == 1 and p.role == :dynamic and exposed?(table, key, face))
        end

        {source, rest, magic} =
          if version >= 7,
            do: decode_source(magic, rest, kind, face, w, j),
            else: {nil, rest, nil}

        program =
          case kind do
            0 when w == 0 ->
              opts = [q_j_kg: q / 1000, b_per_s: b / 100, radius_m: r / 100, energy_j: j]
              {:ok, _} = CouplingProgram.mechanical(catalog, opts, {1, i})
              {:coupling, opts}

            1 when q == 0 and b == 0 and r == 0 ->
              if is_nil(source), do: {:ok, _} = CouplingProgram.glow(catalog, w, j, {1, i})
              {:glow, w, j}

            2
            when version == 8 and not is_nil(source) and q == 0 and b == 0 and r == 0 and w == 0 ->
              {:thermal, j}

            3 when version == 9 and not is_nil(source) and q == 0 and b == 0 and r == 0 ->
              {:indicator, w, j}

            _ ->
              throw(:invalid_mount)
          end

        mount = %{id: id, part: p.id, cell: key, program: program, auto_trimmed: auto == 1}
        mount = if source, do: Map.put(mount, :source, source), else: mount
        {if(version >= 6, do: Map.put(mount, :face, face), else: mount), {rest, magic}}
      end)

    true =
      version(mounts) == version and Enum.uniq_by(mounts, & &1.id) == mounts and
        Enum.uniq_by(mounts, &{&1.cell, if(version == 9, do: &1.face, else: elem(&1.program, 0))}) ==
          mounts and
        (version != 7 or unambiguous_lights?(mounts))

    {:ok, %{parts: parts, mounts: mounts}}
  rescue
    MatchError -> {:error, :invalid_mechanism}
  catch
    :invalid_mount -> {:error, :invalid_mechanism}
  end

  def decode(_, _, _, _), do: {:error, :invalid_mechanism}

  defp decode_source(magic, <<0::16, rest::binary>>, _, _, _, _), do: {nil, rest, magic}

  defp decode_source(
         magic,
         <<len::little-16, digest::binary-size(32), ir::binary-size(len), rest::binary>>,
         kind,
         face,
         w,
         j
       )
       when len in 1..@max_ir and face != 0 and kind in [1, 2, 3] do
    {:ok, magic} =
      case magic do
        nil -> CouplingProgram.authored_catalog(digest)
        %{digest: ^digest} -> {:ok, magic}
        _ -> throw(:invalid_mount)
      end

    {:ok, source} =
      case kind do
        1 -> CouplingProgram.authored_glow(magic, ir, w, j)
        2 -> CouplingProgram.authored_thermal(magic, ir, j)
        3 -> CouplingProgram.authored_indicator(magic, ir, w, j)
      end

    {source, rest, magic}
  end

  defp decode_source(_, _, _, _, _, _), do: throw(:invalid_mount)

  # 快照只携带每件的出光总量。调光时该件的其他灯会让目标面功率无法还原。
  defp unambiguous_lights?(mounts) do
    lights = for %{program: {:glow, _, _}, part: id} <- mounts, do: id
    frequencies = Enum.frequencies(lights)

    Enum.all?(mounts, fn
      %{part: id, source: %{group: %{rules: [_]}}} -> frequencies[id] == 1
      _ -> true
    end)
  end

  # 完整格表已排除重叠。跨尺度只从微格一侧沿法向走一步，检查其宏格归属。
  defp exposed?(table, key, face) do
    axis = div(face - 1, 2)
    step = if rem(face, 2) == 0, do: 1, else: -1
    not Enum.any?(table, &blocks?(key, &1, axis, step))
  end

  defp blocks?({scale, p}, {scale, q}, axis, step), do: neighbor(p, axis, step) == q

  defp blocks?({:micro, p}, {:macro, q}, axis, step),
    do: elem(Prefab.macro_slot(neighbor(p, axis, step)), 0) == q

  defp blocks?({:macro, _} = host, {:micro, _} = other, axis, step),
    do: blocks?(other, host, axis, -step)

  defp neighbor(p, axis, step), do: put_elem(p, axis, elem(p, axis) + step)

  defp valid_id?(s), do: byte_size(s) in 1..32 and String.valid?(s)
end
