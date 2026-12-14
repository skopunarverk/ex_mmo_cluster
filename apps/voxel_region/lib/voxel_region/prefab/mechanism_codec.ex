defmodule VoxelRegion.Prefab.MechanismCodec do
  @moduledoc "VXPD v5 的有界尾段。格引用为已排序微格、宏格拼接表的零基序号。"
  alias VoxelRegion.{Assembly, Magic.CouplingProgram}

  defp keys(cells, macros) do
    Enum.map(cells, &{:micro, elem(&1, 0)}) ++ Enum.map(macros, &{:macro, elem(&1, 0)})
  end

  @doc "部件、挂点保留声明次序，单件内部按格序号规范化。"
  def encode(%{parts: parts, mounts: mounts}, cells, macros) do
    if length(parts) not in 1..8 or length(mounts) > 6 or length(cells) + length(macros) > 128,
      do: raise(ArgumentError, "机构数量超限")

    indices = keys(cells, macros) |> Enum.with_index() |> Map.new()
    ids = Map.new(Enum.with_index(parts), fn {p, i} -> {p.id, i} end)

    [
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

        {kind, j, q, b, r, w} =
          case m.program do
            {:coupling, o} ->
              {0, o[:energy_j], fixed(o[:q_j_kg], 1000), fixed(o[:b_per_s], 100),
               fixed(o[:radius_m], 100), 0}

            {:glow, w, j} ->
              {1, j, 0, 0, 0, w}
          end

        unless valid_id?(m.id) and q in -32_768_000..32_767_999 and b in 0..10000 and
                 r in 0..65535 and
                 j in 1..0xFFFFFFFF and w in 0..0xFFFFFFFF and
                 Enum.all?([x, y, z], &(&1 in -2_147_483_648..2_147_483_647)),
               do: raise(ArgumentError, "挂点无法编码")

        <<byte_size(m.id), m.id::binary, Map.fetch!(ids, m.part),
          Map.fetch!(%{macro: 0, micro: 1}, scale), x::signed-little-32, y::signed-little-32,
          z::signed-little-32, kind, j::little-32, q::signed-little-32, b::little-16,
          r::little-16, w::little-32, if(m[:auto_trimmed], do: 1, else: 0)>>
      end
    ]
  end

  defp fixed(v, n) do
    x = round(v * n)
    if x / n != v, do: raise(ArgumentError, "参数无法精确量化")
    x
  end

  @doc "严格检查完整覆盖、顺序、实体挂点、IR 及编译预算。"
  def decode(<<n, tail::binary>>, cells, macros) when n in 1..8 do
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

    true = Enum.uniq_by(parts, & &1.id) == parts and Enum.any?(parts, &(&1.role == :dynamic))
    true = Enum.sort(Enum.flat_map(parts, & &1.cells)) == Enum.sort(table)
    true = count <= 6
    catalog = CouplingProgram.catalog()

    {mounts, <<>>} =
      Enum.map_reduce(1..count//1, tail, fn i, bytes ->
        <<len, id::binary-size(len), index, scale, x::signed-little-32, y::signed-little-32,
          z::signed-little-32, kind, j::little-32, q::signed-little-32, b::little-16,
          r::little-16, w::little-32, auto, rest::binary>> = bytes

        true = valid_id?(id) and index < n and scale in 0..1 and auto in 0..1
        p = Enum.at(parts, index)
        key = {if(scale == 0, do: :macro, else: :micro), {x, y, z}}
        true = key in p.cells

        program =
          case kind do
            0 when w == 0 ->
              opts = [q_j_kg: q / 1000, b_per_s: b / 100, radius_m: r / 100, energy_j: j]
              {:ok, _} = CouplingProgram.mechanical(catalog, opts, {1, i})
              {:coupling, opts}

            1 when q == 0 and b == 0 and r == 0 ->
              {:ok, _} = CouplingProgram.glow(catalog, w, j, {1, i})
              {:glow, w, j}

            _ ->
              throw(:invalid_mount)
          end

        {%{id: id, part: p.id, cell: key, program: program, auto_trimmed: auto == 1}, rest}
      end)

    true =
      Enum.uniq_by(mounts, & &1.id) == mounts and
        Enum.uniq_by(mounts, &{&1.cell, elem(&1.program, 0)}) == mounts

    {:ok, %{parts: parts, mounts: mounts}}
  rescue
    MatchError -> {:error, :invalid_mechanism}
  catch
    :invalid_mount -> {:error, :invalid_mechanism}
  end

  def decode(_, _, _), do: {:error, :invalid_mechanism}
  defp valid_id?(s), do: byte_size(s) in 1..32 and String.valid?(s)
end
