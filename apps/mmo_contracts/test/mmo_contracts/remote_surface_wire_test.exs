defmodule MmoContracts.RemoteSurfaceWireTest do
  use ExUnit.Case, async: true
  @moduletag :t0
  alias MmoContracts.Session
  alias MmoContracts.Session.Codec

  @query Base.decode16!(
           "FF00010148000000390000000000000001000000000000000200000000000000030000000000000004013FF000000000000000000000000000000000000000000000"
         )
  @hit Base.decode16!(
         "FF000101490000009400000000000000010000000000000002000000000000000300000000000000040100026F6B000000000000002A00000000000009600000000000000010FFFFFFFFFFFFFFF800000B00000000000000050000000600000000000000074072C000000000004004000000000000BFE0000000000000BFF0000000000000000000000000000000000000000000004072C00000000000"
       )
  @miss Base.decode16!(
          "FF000101490000009B00000000000000010000000000000002000000000000000300000000000000040000096E6F5F746172676574000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000"
        )

  test "可靠首面查询、命中与落空逐字节对齐" do
    assert {:ok, %{purpose: 1, direction: {1.0, +0.0, +0.0}}} = Codec.decode(@query)

    assert {:ok, %{ok: 1, micro_z: -8, owner_occurrence: 6, distance_m: 300.0}} =
             Codec.decode(@hit)

    assert {:ok, %{ok: 0, reason: "no_target"}} = Codec.decode(@miss)

    for bytes <- [@query, @hit, @miss] do
      assert {:ok, frame} = Codec.decode(bytes)
      assert {:ok, ^bytes} = Codec.encode(frame)
    end
  end

  test "编码与解码都拒绝非法用途、向量、命中字段与脏拒绝载荷" do
    for {bytes, at, invalid, changes} <- [
          {@query, 33, <<0::64>>, request_id: 0},
          {@query, 41, <<2>>, purpose: 2},
          {@query, 42, <<0::64>>, direction: {0.0, 0.0, 0.0}},
          {@hit, 41, <<2>>, ok: 2},
          {@hit, 78, <<3>>, granularity: 3},
          {@hit, 125, <<0::64>>, hit_normal: {0.0, 0.0, 0.0}},
          {@hit, 149, <<-1.0::float-64>>, distance_m: -1.0},
          {@miss, 53, <<1::64>>, world_seq: 1}
        ] do
      assert {:ok, frame} = Codec.decode(bytes)
      assert {:error, :invalid_m1_message} = Codec.encode(struct!(frame, changes))
      len = byte_size(invalid)
      <<head::binary-size(^at), _::binary-size(^len), tail::binary>> = bytes
      assert {:error, :invalid_m1_message} = Codec.decode(head <> invalid <> tail)
    end
  end

  test "拒绝非有限命中坐标、超长和空原因" do
    <<prefix::binary-size(101), _::64, rest::binary>> = @hit

    assert {:error, :invalid_m1_message} =
             Codec.decode(prefix <> <<0x7FF0000000000000::64>> <> rest)

    {:ok, frame} = Codec.decode(@hit)

    for reason <- ["", String.duplicate("x", 65)] do
      assert {:error, :invalid_m1_message} = Codec.encode(%{frame | reason: reason})
    end
  end

  test "拒绝帧七个浮点位逐一拒绝负零" do
    {:ok, frame} = Codec.decode(@miss)

    for i <- 0..6 do
      offset = 108 + 8 * i
      <<head::binary-size(^offset), _::64, tail::binary>> = @miss
      assert {:error, :invalid_m1_message} = Codec.decode(head <> <<-0.0::float-64>> <> tail)

      bad =
        case i do
          6 -> %{frame | distance_m: -0.0}
          n when n < 3 -> %{frame | hit_point: put_elem(frame.hit_point, n, -0.0)}
          n -> %{frame | hit_normal: put_elem(frame.hit_normal, n - 3, -0.0)}
        end

      assert {:error, :invalid_m1_message} = Codec.encode(bad)
    end
  end

  test "首面原因与 MmoWire.ValidText 共用字符范围" do
    {:ok, frame} = Codec.decode(@miss)
    <<head::binary-size(44), "no_target", tail::binary>> = @miss

    for c <- [0xFFFE, 0xFFFF] do
      reason = <<c::utf8, "target">>
      assert {:error, :invalid_m1_message} = Codec.encode(%{frame | reason: reason})
      assert {:error, :invalid_m1_message} = Codec.decode(head <> reason <> tail)
    end
  end

  test "Hello 79 拒绝旧版 Hello 78 和 77" do
    assert Codec.protocol_version() == 79
    hello = %Session.Hello{protocol_version: 79, kernel_id: <<1::256>>, profile_id: <<2::256>>}
    assert {:ok, <<head::binary-size(9), 79::16, tail::binary>> = bytes} = Codec.encode(hello)
    assert {:ok, ^hello} = Codec.decode(bytes)
    assert {:error, :invalid_m1_message} = Codec.decode(head <> <<78::16>> <> tail)
    assert {:error, :invalid_m1_message} = Codec.decode(head <> <<77::16>> <> tail)
  end
end
