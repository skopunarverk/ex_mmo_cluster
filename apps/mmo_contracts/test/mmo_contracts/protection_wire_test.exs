defmodule MmoContracts.ProtectionWireTest do
  @moduledoc """
  只测试：协议 19 PropertyBatch 末尾的受保护区域记录（R8-03 增量 2）。

  样本字节手写（与 Voxim `Voxim.R8.Protection.Wire` 同一串十六进制），不由编码器生成：
  删除 {5,2}；角色 42 的区域 {7,1} 矩形 (-3,16)..(15,31)；保留区域 {7,2} 矩形 (100,-200)..(163,-137)。
  """
  use ExUnit.Case, async: true
  @moduletag :t0
  alias MmoContracts.{Session, Voxel}

  # 每条 37 B：id_seq:u64 id_n:u32 holder:u8 cid:u64 min_x:i32 min_z:i32 max_x:i32 max_z:i32（大端）。
  @sample Base.decode16!(
            "0000000000000005" <>
              "00000002" <>
              "00" <>
              "0000000000000000" <>
              "00000000" <>
              "00000000" <>
              "00000000" <>
              "00000000" <>
              "0000000000000007" <>
              "00000001" <>
              "02" <>
              "000000000000002A" <>
              "FFFFFFFD" <>
              "00000010" <>
              "0000000F" <>
              "0000001F" <>
              "0000000000000007" <>
              "00000002" <>
              "01" <>
              "0000000000000000" <>
              "00000064" <> "FFFFFF38" <> "000000A3" <> "FFFFFF77"
          )

  @delta %{
    {5, 2} => nil,
    {7, 1} => %{holder: {:character, 42}, min: {-3, 16}, max: {15, 31}},
    {7, 2} => %{holder: :reserved, min: {100, -200}, max: {163, -137}}
  }

  defp batch(complete, protection) do
    %Voxel.PropertyBatch{
      identity: %Session.Identity{session_epoch: 1, scene_id: 2, scene_epoch: 3},
      transaction_seq: 7,
      l0_min: {0, 0, 0},
      l0_max_exclusive: {1, 1, 1},
      complete: complete,
      hp_enabled: 1,
      digest: :binary.copy(<<0xA5>>, 32),
      thermal_enabled: 1,
      ambient_kelvin: 293.15,
      epochs: <<>>,
      states: [],
      protection: protection
    }
  end

  test "Hello 71：旧 Hello 在线边界拒绝" do
    version = Session.Codec.protocol_version()

    hello = %Session.Hello{
      protocol_version: version,
      kernel_id: <<1::256>>,
      profile_id: <<2::256>>
    }

    {:ok, packet} = Session.Codec.encode(hello)
    <<prefix::binary-size(9), ^version::16, tail::binary>> = packet
    assert {:error, :invalid_m1_message} = Session.Codec.decode(prefix <> <<20::16>> <> tail)
  end

  test "区域增量逐字节等于手写样本；存储字段（created_seq/created_by）不上线" do
    assert byte_size(@sample) == 3 * 37

    stored =
      Map.new(@delta, fn {id, r} -> {id, r && Map.merge(r, %{created_seq: 7, created_by: 42})} end)

    assert Voxel.Codec.encode_protection(stored) == @sample
    assert Voxel.Codec.decode_protection(@sample) == {:ok, @delta}
    assert Voxel.Codec.encode_protection(%{}) == <<>>
  end

  test "区域段附在属性批次末尾：增量可含删除，完整批次不能含删除" do
    {:ok, empty} = Voxel.Codec.encode_m1(batch(0, <<>>))
    {:ok, frame} = Voxel.Codec.encode_m1(batch(0, @sample))

    # 信封头 9 B（255, 版本 u16, 领域, kind, 长度 u32）；无区域时区域段是 0 长度，有区域时同一前缀后接 u32 长度与样本。
    # 区域段之后依次是结构段、施放段、结构状态增量段（Hello 46）、爆发段（Hello 49）与 shard_id:u32（Hello 73）。
    <<head::binary-size(5), size0::32, rest0::binary>> = empty
    <<^head::binary-size(5), size1::32, rest1::binary>> = frame
    assert size1 == size0 + 111

    assert binary_part(rest0, byte_size(rest0) - 28, 28) ==
             <<0::32, 0::32, 0::32, 0::32, 0::32, 0::32, 0::32>>

    assert rest1 ==
             binary_part(rest0, 0, byte_size(rest0) - 28) <>
               <<111::32>> <> @sample <> <<0::32, 0::32, 0::32, 0::32, 0::32, 0::32>>

    assert {:ok, decoded} = Voxel.Codec.decode_m1(frame)
    assert decoded.protection == @sample

    complete = Voxel.Codec.encode_protection(Map.delete(@delta, {5, 2}))

    assert {:ok, %{protection: ^complete}} =
             Voxel.Codec.decode_m1(elem(Voxel.Codec.encode_m1(batch(1, complete)), 1))

    assert {:error, :invalid_m1_message} =
             Voxel.Codec.decode_m1(elem(Voxel.Codec.encode_m1(batch(1, @sample)), 1))
  end

  test "反例：乱序、重复、未知持有者、保留区带 cid、角色 cid 0、反向矩形、删除带矩形、截断都拒绝" do
    <<first::binary-size(37), second::binary-size(37), third::binary-size(37)>> = @sample
    <<head::binary-size(12), _holder, _cid::64, rect::binary-size(16)>> = second
    <<rhead::binary-size(12), _, _::64, _::binary-size(16)>> = third

    for bad <- [
          second <> first,
          second <> second,
          head <> <<5, 42::64>> <> rect,
          head <> <<0x80, 0::64, 0::128>>,
          rhead <> <<1, 9::64>> <> binary_part(third, 21, 16),
          head <> <<2, 0::64>> <> rect,
          head <> <<3, 0::64>> <> rect,
          head <> <<4, 0::64>> <> rect,
          head <> <<2, 42::64, 15::signed-32, 16::signed-32, -3::signed-32, 31::signed-32>>,
          binary_part(first, 0, 21) <> <<1::32, 0::96>>,
          binary_part(@sample, 0, 110)
        ] do
      assert Voxel.Codec.decode_protection(bad) == {:error, :invalid_protection}

      assert {:error, :invalid_m1_message} =
               Voxel.Codec.decode_m1(elem(Voxel.Codec.encode_m1(batch(0, bad)), 1))
    end
  end

  test "Sov-1 扩展：支持公会 {:guild, id} (3)、公共行会 {:order, id} (4) 与冻结宽限标志位 0x80" do
    # 手写字节（与客户端 Voxim.R8.Protection.Wire 对齐）：
    # {8,1} 公会 77 活跃 (0x03) (0,0)..(31,31)；
    # {8,2} 行会 9 活跃 (0x04) (-16,-16)..(-1,-1)；
    # {8,3} 公会 77 冻结宽限 (0x83) (64,64)..(95,95)。
    ext_sample =
      Base.decode16!(
        "0000000000000008" <>
          "00000001" <>
          "03" <>
          "000000000000004D" <>
          "00000000" <>
          "00000000" <>
          "0000001F" <>
          "0000001F" <>
          "0000000000000008" <>
          "00000002" <>
          "04" <>
          "0000000000000009" <>
          "FFFFFFF0" <>
          "FFFFFFF0" <>
          "FFFFFFFF" <>
          "FFFFFFFF" <>
          "0000000000000008" <>
          "00000003" <>
          "83" <>
          "000000000000004D" <>
          "00000040" <>
          "00000040" <>
          "0000005F" <>
          "0000005F"
      )

    ext_delta = %{
      {8, 1} => %{holder: {:guild, 77}, min: {0, 0}, max: {31, 31}},
      {8, 2} => %{holder: {:order, 9}, min: {-16, -16}, max: {-1, -1}},
      {8, 3} => %{
        holder: {:guild, 77},
        min: {64, 64},
        max: {95, 95},
        lifecycle: :frozen_grace
      }
    }

    assert byte_size(ext_sample) == 3 * 37
    assert Voxel.Codec.encode_protection(ext_delta) == ext_sample
    assert Voxel.Codec.decode_protection(ext_sample) == {:ok, ext_delta}
    assert {:ok, frame} = Voxel.Codec.encode_m1(batch(1, ext_sample))
    assert {:ok, %{protection: ^ext_sample}} = Voxel.Codec.decode_m1(frame)
  end
end
