defmodule MmoContracts.Voxel.MovablePartSync do
  @moduledoc "域 3 类型 9，按会话下发锁态提示和运动交接序号。"
  alias MmoContracts.Session.Wire
  defstruct [:identity, :frame, :full_replace, locks: [], transitions: []]
  @max_micro MmoContracts.MovableParts.micro_limit()
  @max_cells @max_micro + MmoContracts.MovableParts.macro_limit()

  @doc "锁态与过渡独立计数，均为大端。"
  def encode(msg) when length(msg.locks) > 65535 or length(msg.transitions) > 65535,
    do: {:error, :invalid_m1_message}

  def encode(msg) do
    id = Wire.encode_fields([identity: :identity], msg)

    locks =
      Enum.map_join(msg.locks, fn %{key: {{b, o}, s}, present: p, lock_mode: m, flags: f}
                                  when p in 0..1 and m in 0..3 and f in 0..7 ->
        <<b::64, o::32, s::32, p, m, f>>
      end)

    rows = Enum.map_join(msg.transitions, &transition/1)

    body =
      <<id::binary, msg.frame::64, msg.full_replace, length(msg.locks)::16, locks::binary,
        length(msg.transitions)::16, rows::binary>>

    {:ok, <<255, 1::16, 3, 9, byte_size(body)::32, body::binary>>}
  rescue
    _ in [ArgumentError, MatchError, FunctionClauseError, CaseClauseError] ->
      {:error, :invalid_m1_message}
  end

  defp transition(%{key: {{b, o}, s}, leaf_id: {l, i}} = r) do
    <<r.phase, b::64, o::32, s::32, l::64, i::32, tail(r)::binary>>
  end

  defp tail(%{phase: 2, end_seq: seq}), do: <<seq::64>>

  defp tail(%{phase: 1, anchor: {x, y, z}} = r)
       when r.orientation in 0..23 and r.t1_us > r.t0_us and byte_size(r.definition_id) == 32 do
    mask =
      case r.mask do
        nil ->
          <<0>>

        <<m::binary-size(64)>> ->
          <<1, m::binary>>

        {:overrides, changes} when length(changes) in 1..@max_cells ->
          true = valid_overrides?(changes)

          <<2, 65535::16, length(changes)::32>> <>
            for({i, mat} <- changes, into: <<>>, do: <<i::32, mat::16>>)

        indices when length(indices) in 1..@max_micro ->
          true = ordered?(indices, @max_micro)
          <<2, length(indices)::16>> <> for(i <- indices, into: <<>>, do: <<i::16>>)
      end

    true = valid_motion?(r.motion_kind, r.motion)
    motion = for x <- r.motion, into: <<>>, do: <<x::float-64>>

    <<r.definition_id::binary-size(32), r.start_seq::64, x::signed-64, y::signed-64, z::signed-64,
      r.orientation, r.motion_kind, r.t0_us::64, r.t1_us::64, motion::binary, mask::binary>>
  end

  @doc "边界拒绝未知阶段、掩码、非法时窗或长度。"
  def decode(body) do
    {id, <<frame::64, full, n::16, rest::binary>>} = Wire.decode_field(:identity, body)
    true = full < 2

    {locks, <<count::16, rest::binary>>} =
      Enum.map_reduce(1..n//1, rest, fn _, <<b::64, o::32, s::32, p, m, f, r::binary>>
                                        when p < 2 and m < 4 and f < 8 ->
        {%{key: {{b, o}, s}, present: p, lock_mode: m, flags: f}, r}
      end)

    {rows, <<>>} =
      Enum.map_reduce(1..count//1, rest, fn _,
                                            <<phase, b::64, o::32, s::32, l::64, i::32,
                                              r::binary>> ->
        decode_tail(%{phase: phase, key: {{b, o}, s}, leaf_id: {l, i}}, r)
      end)

    {:ok,
     %__MODULE__{identity: id, frame: frame, full_replace: full, locks: locks, transitions: rows}}
  rescue
    _ in [FunctionClauseError, MatchError, CaseClauseError, ArgumentError] ->
      {:error, :invalid_m1_message}
  end

  defp decode_tail(%{phase: 2} = row, <<seq::64, r::binary>>),
    do: {Map.put(row, :end_seq, seq), r}

  defp decode_tail(
         %{phase: 1} = row,
         <<id::binary-size(32), seq::64, x::signed-64, y::signed-64, z::signed-64, o, k, t0::64,
           t1::64, r::binary>>
       )
       when o < 24 and k in [1, 2] and t1 > t0 do
    {motion, r} =
      Enum.map_reduce(1..if(k == 1, do: 3, else: 7), r, fn _, <<v::float-64, r::binary>> ->
        {v, r}
      end)

    true = valid_motion?(k, motion)

    {mask, r} =
      case r do
        <<0, r::binary>> ->
          {nil, r}

        <<1, m::binary-size(64), r::binary>> ->
          {m, r}

        <<2, 65535::16, n::32, m::binary-size(n * 6), r::binary>> when n in 1..@max_cells ->
          entries = for <<i::32, mat::16 <- m>>, do: {i, mat}
          true = valid_overrides?(entries)
          {{:overrides, entries}, r}

        <<2, n::16, m::binary-size(n * 2), r::binary>> when n in 1..@max_micro ->
          indices = for <<i::16 <- m>>, do: i
          true = ordered?(indices, @max_micro)
          {indices, r}
      end

    {Map.merge(row, %{
       definition_id: id,
       start_seq: seq,
       anchor: {x, y, z},
       orientation: o,
       motion_kind: k,
       t0_us: t0,
       t1_us: t1,
       motion: motion,
       mask: mask
     }), r}
  end

  defp ordered?(indices, limit), do: ordered?(indices, limit, -1)
  defp ordered?([], _, _), do: true

  defp ordered?([i | rest], limit, prev) when is_integer(i) and i > prev and i < limit,
    do: ordered?(rest, limit, i)

  defp ordered?(_, _, _), do: false

  defp valid_motion?(1, [x, y, z]), do: Wire.valid_linear_vel?({x, y, z})

  defp valid_motion?(2, [_, _, _, x, y, z, omega])
       when abs(x) <= 1.000001 and abs(y) <= 1.000001 and abs(z) <= 1.000001,
       do: Wire.valid_omega?(omega) and abs(x * x + y * y + z * z - 1.0) <= 1.0e-6

  defp valid_motion?(_, _), do: false

  defp valid_overrides?(entries) do
    ordered?(Enum.map(entries, &elem(&1, 0)), @max_cells) and
      Enum.all?(entries, fn {_, mat} ->
        mat == 0 or MmoContracts.VoxelMaterialCatalog.valid_id?(mat)
      end)
  end
end
