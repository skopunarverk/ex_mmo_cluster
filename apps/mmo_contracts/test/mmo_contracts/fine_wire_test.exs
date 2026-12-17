defmodule MmoContracts.FineWireTest do
  use ExUnit.Case, async: true
  alias MmoContracts.{Session, Voxel.Codec, Voxel.Payload}
  @moduletag :t0
  @id Base.decode16!("CA1023213AED734D808997A12EFA4775123FEDE1B30E017AB9685BC17F29A36F")
  @mask <<1, 0::504>>
  @definition <<@id::binary, 1, @mask::binary, 1::16-little>>
  @row <<1::64-little, 0::32, 0::16, 0::192, 0>>
  @segment <<1, 1::16-little, @definition::binary, 1::16-little, @row::binary>>

  test "Hello 71 保留多格探矿且拒绝同号旧布局与旧 Hello" do
    assert Session.Codec.protocol_version() == 71
    for v <- [70,72] do
      assert {:error, :invalid_m1_message} = Session.Codec.decode(<<255, 1::16, 1, 1, 66::32, v::16, 0::512>>)
    end
  end

  defp base, do: %Payload{cells: :binary.copy(<<0,0>>, 66*66*66)}
  defp bytes(segment) do
    Codec.encode_payload(0, {0,0,0}, 1, 2, [Payload.encode_terrain_body(base()), <<4::32-little,0::32>>, segment],14)
  end

  test "手算单砖后像保留零槽根，末件移除恢复原编码" do
    inst = %{definition_id: @id, anchor: {0,0,0}, orientation: 0, parent_id: {0,0}, component_slot: 0,
      fine: %{mask: @mask, representatives: [1]}}
    payload = %{base() | instances: %{{1,0} => inst}}
    encoded = Payload.encode(payload,%{},1,2)
    assert <<"VXRE",14::32-little,_::binary>> = encoded
    assert encoded == bytes(@segment)
    assert {:ok, decoded} = Payload.decode(encoded)
    assert decoded.instances == payload.instances
    assert Payload.encode(%{decoded | instances: %{}},%{},2,2) == Payload.encode(base(),%{},2,2)
  end

  test "拒绝缺项、重复、坏引用、非法位置与非规范尾段" do
    for bad <- [binary_part(@segment,0,byte_size(@segment)-1), @segment <> <<0>>,
        <<1,2::16-little,@definition::binary,@definition::binary,1::16-little,@row::binary>>,
        <<1,1::16-little,@definition::binary,2::16-little,@row::binary,@row::binary>>] do
      assert {:error,:invalid_payload} = Payload.decode(bytes(bad))
    end
    for {at,value} <- [{35,2},{36,0},{100,0},{104,2},{116,1},{125,255},{119,2},{142,24}] do
      <<head::binary-size(^at),_,tail::binary>> = @segment
      assert {:error,:invalid_payload} = Payload.decode(bytes(<<head::binary,value,tail::binary>>))
    end
  end
end
