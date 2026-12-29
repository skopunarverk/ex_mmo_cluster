defmodule MmoContracts.MovableParts do
  @moduledoc "VXPD 13 关节段与可动件可靠意图。"
  @doc "VXPD 单叶微格上限，也是缺口短索引的排他上界。"
  def micro_limit, do: 32_768
  @doc "VXPD 单叶宏格上限；扩展差异序列按微格后接宏格排列。"
  def macro_limit, do: 1_048_576

  @modes [:public, :org_members, :org_permission, :locked]
  @doc "线上锁档顺序。"
  def mode(i), do: Enum.fetch!(@modes, i)
  @doc "锁档对应线号。"
  def index(mode), do: Enum.find_index(@modes, &(&1 == mode))

  @doc "解析严格升序且无尾字节的关节。"
  def decode_section(<<count, rest::binary>>) when count in 1..16 do
    try do
      {rows, <<>>} =
        Enum.map_reduce(1..count, rest, fn _,
                                           <<slot::little-32, k, t, g, d::little-16,
                                             x::signed-little-32, y::signed-little-32,
                                             z::signed-little-32, tail::binary>>
                                           when t < 2 and d in 250..2000 ->
          {spec, tail} =
            case {k, tail} do
              {0, <<axis, r::binary>>} when axis < 6 ->
                {%{kind: :revolute, pivot_micro: {x, y, z}, axis_step: axis}, r}

              {1, r} ->
                [value] = Enum.reject([x, y, z], &(&1 == 0))
                true = abs(value) <= 64
                {%{kind: :linear, delta_micro: {x, y, z}}, r}
            end

          <<n, label::binary-size(n), more::binary>> = tail
          true = n <= 24 and String.valid?(label) and not Regex.match?(~r/\p{Cc}/u, label)

          {Map.merge(spec, %{
             child_slot: slot,
             trigger_mode: if(t == 0, do: :manual, else: :signal_only),
             group_id: g,
             duration_ms: d,
             label: label
           }), more}
        end)

      true = valid_groups?(rows)

      {:ok, rows}
    rescue
      _ in [FunctionClauseError, MatchError, CaseClauseError] -> {:error, :invalid_definition}
    end
  end

  def decode_section(_), do: {:error, :invalid_definition}

  @doc "编码关节；拒绝截断及非法字段。"
  def encode_section(js) do
    bytes =
      for j <- js, into: <<length(js)>> do
        {k, {x, y, z}, axis} =
          case j.kind do
            :linear -> {1, j.delta_micro, <<>>}
            :revolute -> {0, j.pivot_micro, <<j.axis_step>>}
          end

        <<j.child_slot::little-32, k, if(j.trigger_mode == :manual, do: 0, else: 1), j.group_id,
          j.duration_ms::little-16, x::signed-little-32, y::signed-little-32, z::signed-little-32,
          axis::binary, byte_size(j.label), j.label::binary>>
      end

    if decode_section(bytes) != {:ok, js}, do: raise(ArgumentError, "非法关节表")
    bytes
  end

  @doc "检查动作与参数配对。"
  def intent?(%{parent_id: {b, o}, child_slot: s, action: a, param: p}),
    do:
      b in 1..0xFFFFFFFFFFFFFFFF and o in 0..0xFFFFFFFF and s in 0..0xFFFFFFFF and
        ((a in 0..2 and p == 0) or (a == 3 and p in 0..3))

  def intent?(_), do: false

  @doc "上行完整帧。"
  def encode_intent(
        %{request_id: r, client_intent_seq: i, logical_scene_id: l, parent_id: {b, o}} = msg
      )
      when r in 0..0xFFFFFFFFFFFFFFFF and i in 0..0xFFFFFFFF and l in 0..0xFFFFFFFFFFFFFFFF do
    if intent?(msg),
      do:
        {:ok,
         <<0x8B, r::64, i::32, l::64, b::64, o::32, msg.child_slot::32, msg.action, msg.param>>},
      else: {:error, :invalid_message}
  end

  def encode_intent(_), do: {:error, :invalid_message}

  @doc "解码上行意图。"
  def decode_intent(<<0x8B, r::64, i::32, l::64, b::64, o::32, s::32, a, p>>) do
    msg = %{
      request_id: r,
      client_intent_seq: i,
      logical_scene_id: l,
      parent_id: {b, o},
      child_slot: s,
      action: a,
      param: p
    }

    if intent?(msg),
      do: {:ok, {:voxel_movable_part_intent, msg}},
      else: {:error, :invalid_message}
  end

  def decode_intent(_), do: {:error, :invalid_message}
  @doc "关节表槽序和同组触发约束，供二进制与作者定义共用。"
  def valid_groups?(rows) do
    slots = Enum.map(rows, & &1.child_slot)

    length(rows) in 1..16 and slots == Enum.sort(Enum.uniq(slots)) and
      Enum.all?(Enum.group_by(rows, & &1.group_id), fn {id, group} ->
        id == 0 or length(Enum.uniq_by(group, & &1.trigger_mode)) == 1
      end)
  end
end
