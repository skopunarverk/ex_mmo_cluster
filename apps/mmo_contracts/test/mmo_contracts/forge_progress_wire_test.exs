defmodule MmoContracts.ForgeProgressWireTest do
  @moduledoc "只测试：与 Voxim 共用手算大端样本，覆盖负坐标、工时和温度边界。"
  use ExUnit.Case, async: true
  @moduletag :t0
  alias MmoContracts.Session
  alias MmoContracts.Session.Codec

  @sample <<255, 1::16, 1, 71, 86::32, 1::64, 2::64, 3::64, 4::64, 2::16, -7::signed-32,
            8::signed-32, -9::signed-32, 1050.0::float-64, 1002.5::float-64, 1000.0::float-64,
            500::32, 4000::32, 42::64>>

  test "单件进度与两端约定的 95 字节样本一致" do
    assert {:ok, frame} = Codec.decode(@sample)

    assert frame ==
             struct!(Session.ForgeProgress,
               identity: %Session.Identity{session_epoch: 1, scene_id: 2, scene_epoch: 3},
               request_id: 4,
               item_id: 2,
               station_x: -7,
               station_y: 8,
               station_z: -9,
               station_kelvin: 1050.0,
               blank_kelvin: 1002.5,
               min_kelvin: 1000.0,
               work_ms: 500,
               required_ms: 4000,
               world_seq: 42
             )

    assert {:ok, @sample} = Codec.encode(frame)

    for work <- [0, 4000] do
      expected = %{frame | work_ms: work}
      assert {:ok, bytes} = Codec.encode(expected)
      assert {:ok, ^expected} = Codec.decode(bytes)
    end
  end

  test "进度截断、温度无效、工时矛盾或身份缺失均在解码时拒绝" do
    assert {:error, :invalid_m1_message} = Codec.decode(binary_part(@sample, 0, 94))

    for {at, invalid} <- [
          {33, <<0::64>>},
          {41, <<0::16>>},
          {55, <<0::64>>},
          {63, <<-1.0::float-64>>},
          {71, <<0x7FF0000000000000::64>>},
          {79, <<4001::32>>},
          {83, <<0::32>>},
          {87, <<0::64>>}
        ] do
      len = byte_size(invalid)
      <<head::binary-size(^at), _::binary-size(^len), rest::binary>> = @sample
      assert {:error, :invalid_m1_message} = Codec.decode(head <> invalid <> rest)
    end
  end

  test "上坯请求号不能与空闲制作槽的 0 混用" do
    bytes =
      <<255, 1::16, 1, 45, 56::32, 1::64, 2::64, 3::64, 0::64, 2::16, 7::16, "head=24", 1,
        -7::signed-32, 8::signed-32, -9::signed-32>>

    assert {:error, :invalid_m1_message} = Codec.decode(bytes)
  end

  test "Hello 76 拒绝未识别工件投影的 Hello 75" do
    assert Codec.protocol_version() == 76
    hello = %Session.Hello{protocol_version: 76, kernel_id: <<1::256>>, profile_id: <<2::256>>}
    assert {:ok, <<head::binary-size(9), 76::16, tail::binary>> = bytes} = Codec.encode(hello)
    assert {:ok, ^hello} = Codec.decode(bytes)
    assert {:error, :invalid_m1_message} = Codec.decode(head <> <<75::16>> <> tail)
  end
end
