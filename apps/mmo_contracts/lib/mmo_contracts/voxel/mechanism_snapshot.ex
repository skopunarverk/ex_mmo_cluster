defmodule MmoContracts.Voxel.MechanismSnapshot do
  @moduledoc "主动订阅的 M1 机构全量帧与 R6 交互。线上全为大端，位姿采用世界米与 wxyz。"
  alias MmoContracts.Session.Wire
  @enforce_keys [:identity, :frame, :instances]
  defstruct @enforce_keys
  @modes [:cut, :restore, :isolate]

  @doc "按动作决定参数长度，禁止尾随数据和非有限浮点。"
  def decode_intent(
        <<0x88, rid::64, seq::32, scene::64, birth::64, occ::32, index, tail::binary>>
      )
      when index < 8 do
    request = %{
      request_id: rid,
      client_intent_seq: seq,
      logical_scene_id: scene,
      instance_id: {birth, occ},
      part_index: index
    }

    case tail do
      <<action>> when action in [0, 4] and birth == 0 and occ == 0 and index == 0 ->
        %{action: if(action == 0, do: :subscribe, else: :unsubscribe)}

      <<1, x::float-64, y::float-64, z::float-64, a::float-64, b::float-64, c::float-64>> ->
        %{action: :kick, dv: {x, y, z}, dw: {a, b, c}}

      <<2, kg::float-64>> when kg >= 0 ->
        %{action: :set_load, kg: kg}

      <<3, mode>> when mode < 3 ->
        %{action: :set_power, mode: Enum.at(@modes, mode)}

      _ ->
        nil
    end
    |> case do
      nil -> {:error, :invalid_message}
      fields -> {:ok, {:voxel_mechanism_intent, Map.merge(request, fields)}}
    end
  end

  def decode_intent(_), do: {:error, :invalid_message}

  @doc "将交互编码为完整的上行体素帧。"
  def encode_intent(%{instance_id: {birth, occ}} = r) do
    tail =
      case r.action do
        :subscribe -> <<0>>
        :unsubscribe -> <<4>>
        :kick -> <<1>> <> floats(Tuple.to_list(r.dv) ++ Tuple.to_list(r.dw))
        :set_load -> <<2, r.kg::float-64>>
        :set_power -> <<3, Enum.find_index(@modes, &(&1 == r.mode))>>
      end

    {:ok,
     <<0x88, r.request_id::64, r.client_intent_seq::32, r.logical_scene_id::64, birth::64,
       occ::32, r.part_index, tail::binary>>}
  end

  defp floats(xs), do: for(x <- xs, into: <<>>, do: <<x::float-64>>)
  defp flag(true), do: 1
  defp flag(false), do: 0

  @doc "发送端一次编码完整帧。"
  def encode(msg) do
    id = Wire.encode_fields([identity: :identity], msg)
    rows = Enum.map_join(msg.instances, &encode_instance/1)
    body = <<id::binary, msg.frame::64, length(msg.instances)::16, rows::binary>>
    {:ok, <<255, 1::16, 3, 8, byte_size(body)::32, body::binary>>}
  end

  defp encode_instance(%{instance_id: {s, i}, anchor_micro: {x, y, z}} = r) do
    parts =
      for p <- r.parts, into: <<>> do
        <<p.part_index, floats(p.pose)::binary-size(56), p.clearance_m::float-64, flag(p.seated),
          p.light_w::float-64, p.active_units, p.energy_j::float-64, p.extra_load_kg::float-64>>
      end

    <<s::64, i::32, r.definition_id::binary-size(32), x::signed-64, y::signed-64, z::signed-64,
      r.orientation, flag(r.power_enabled), r.bank_j::float-64, length(r.parts), parts::binary>>
  end

  @doc "接收端只接纳完整快照。"
  def decode(body) do
    {identity, <<frame::64, n::16, rows::binary>>} = Wire.decode_field(:identity, body)

    {instances, <<>>} =
      Enum.map_reduce(1..n//1, rows, fn _, bytes ->
        <<s::64, i::32, id::binary-size(32), x::signed-64, y::signed-64, z::signed-64, o, on,
          bank::float-64, count, parts::binary-size(count * 91), tail::binary>> = bytes

        true = o < 24 and on in 0..1 and bank >= 0 and count in 1..8

        ps =
          for <<index, pose::binary-size(56), gap::float-64, seated, w::float-64, units,
                j::float-64, kg::float-64 <- parts>> do
            values = for <<f::float-64 <- pose>>, do: f

            true =
              length(values) == 7 and
                abs(Enum.sum_by(Enum.drop(values, 3), &(&1 * &1)) - 1) < 1.0e-6

            true = index < 8 and seated in 0..1 and units <= 6 and min(w, min(j, kg)) >= 0

            %{
              part_index: index,
              pose: values,
              clearance_m: gap,
              seated: seated == 1,
              light_w: w,
              active_units: units,
              energy_j: j,
              extra_load_kg: kg
            }
          end

        true = length(Enum.uniq_by(ps, & &1.part_index)) == count

        {%{
           instance_id: {s, i},
           definition_id: id,
           anchor_micro: {x, y, z},
           orientation: o,
           power_enabled: on == 1,
           bank_j: bank,
           parts: ps
         }, tail}
      end)

    true = length(Enum.uniq_by(instances, & &1.instance_id)) == n
    {:ok, %__MODULE__{identity: identity, frame: frame, instances: instances}}
  rescue
    _ in [MatchError, FunctionClauseError, ArgumentError] -> {:error, :invalid_m1_message}
  end
end
