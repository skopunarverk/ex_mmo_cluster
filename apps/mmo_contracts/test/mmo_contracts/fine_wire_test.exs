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
      fine: %{flags: 1, mask: @mask, representatives: [1]}}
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

  test "Phase 2 Solid 标志位、跨区覆盖与同类冲突校验" do
    # 跨 X=0 负轴双砖 Solid（brick (0,0,0) 与 (1,0,0)），anchor = {-1, 0, 0} 使 (0,0,0)->(-1,0,0) 落入 {-1,0,0} 区、(1,0,0)->(0,0,0) 落入 {0,0,0} 区
    two_mask = <<3, 0::504>>
    solid = %{
      definition_id: @id,
      anchor: {-1, 0, 0},
      orientation: 0,
      parent_id: {0, 0},
      component_slot: 0,
      fine: %{flags: 0, mask: two_mask, representatives: [11, 11]}
    }
    # 在 {0,0,0} 与 {-1,0,0} 两区均可合法编码与解码
    for region <- [{0, 0, 0}, {-1, 0, 0}] do
      p = %{base() | region: region, instances: %{{1, 0} => solid}}
      enc = Payload.encode(p, %{}, 1, 2)
      assert {:ok, dec} = Payload.decode(enc)
      assert dec.instances == p.instances
    end
    # 不相交的 {1,0,0} 区拒绝接纳
    bad_region = %{base() | region: {1, 0, 0}, instances: %{{1, 0} => solid}}
    assert {:error, :invalid_payload} = Payload.decode(Payload.encode(bad_region, %{}, 1, 2))
    # 两 Solid 共用同一宏格 (0,0,0) 拒绝，而 Solid + Decor 共用同一宏格允许
    solid2 = %{solid | anchor: {2, 0, 0}}
    assert {:error, :invalid_payload} =
             Payload.decode(Payload.encode(%{base() | instances: %{{1, 0} => solid, {2, 0} => solid2}}, %{}, 2, 2))
    decor_id = :crypto.hash(:sha256, "decor-coexist-same-macro")
    decor_same_macro = %{solid | definition_id: decor_id, anchor: {0, 0, 0}, fine: %{flags: 1, mask: @mask, representatives: [11]}}
    assert {:ok, dec} =
             Payload.decode(Payload.encode(%{base() | instances: %{{1, 0} => solid, {2, 0} => decor_same_macro}}, %{}, 2, 2))
    assert map_size(dec.instances) == 2
  end
end
