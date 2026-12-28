defmodule MmoContracts.FloatingIslandWireTest do
  @moduledoc """
  2.1 纯协议层测试：Hello 62 与 `Session.FloatingIslandState`（control 流 kind 37）的精确字节布局、
  负锚点往返、及信任边界一次性校验（空 island_id / 非 16 m 对齐锚点 / 非法 flags 显式拒绝）。
  """
  use ExUnit.Case, async: true

  alias MmoContracts.Session
  alias MmoContracts.Session.Codec

  @id %Session.Identity{session_epoch: 7, scene_id: 1, scene_epoch: 3}

  test "Hello 协议版本升至 66 且严格拒绝旧版本 63 / 61" do
    version = Codec.protocol_version()

    hello = %Session.Hello{
      protocol_version: version,
      kernel_id: <<1::256>>,
      profile_id: <<2::256>>
    }

    assert {:ok, packet} = Codec.encode(hello)
    bytes = IO.iodata_to_binary(packet)
    assert {:ok, ^hello} = Codec.decode(bytes)

    <<prefix::binary-size(9), ^version::16, tail::binary>> = bytes
    assert {:error, _} = Codec.decode(prefix <> <<63::16>> <> tail)
    assert {:error, _} = Codec.decode(prefix <> <<61::16>> <> tail)
  end

  test "FloatingIslandState (kind 37) 精确大端字节布局与负坐标往返" do
    msg = %Session.FloatingIslandState{
      identity: @id,
      island_id: "galaxia",
      active_step: 4,
      anchor_x: -512,
      anchor_y: 3008,
      anchor_z: 1024,
      next_move_at_us: 1_796_800_000_000_000,
      flags: 1
    }

    assert {:ok, packet} = Codec.encode(msg)
    bytes = IO.iodata_to_binary(packet)

    # 9 B envelope + 24 B identity + (2 + 7) B utf8 + 4 B step + 12 B anchor + 8 B next_move + 1 B flags = 67 B
    assert byte_size(bytes) == 67

    assert <<255, 1::16, 1, 37, 58::32, 7::64, 1::64, 3::64, 7::16, "galaxia", 4::32,
             -512::signed-32, 3008::signed-32, 1024::signed-32, 1_796_800_000_000_000::signed-64,
             1::8>> == bytes

    assert {:ok, ^msg} = Codec.decode(bytes)
  end

  test "FloatingIslandState 边界校验拒绝非 16 m 对齐锚点、空 island_id 与越界 flags" do
    bad_align =
      <<255, 1::16, 1, 37, 58::32, 7::64, 1::64, 3::64, 7::16, "galaxia", 0::32, 10::signed-32,
        3008::signed-32, 0::signed-32, 0::signed-64, 1::8>>

    assert {:error, _} = Codec.decode(bad_align)

    bad_empty_id =
      <<255, 1::16, 1, 37, 51::32, 7::64, 1::64, 3::64, 0::16, 0::32, 0::signed-32,
        3008::signed-32, 0::signed-32, 0::signed-64, 1::8>>

    assert {:error, _} = Codec.decode(bad_empty_id)

    bad_flags =
      <<255, 1::16, 1, 37, 58::32, 7::64, 1::64, 3::64, 7::16, "galaxia", 0::32, 0::signed-32,
        3008::signed-32, 0::signed-32, 0::signed-64, 2::8>>

    assert {:error, _} = Codec.decode(bad_flags)
  end

  test "restamp_payload/4 对 VXR5 精雕预制体区域平移实例锚点并保留微格碰撞" do
    alias MmoContracts.Voxel.{Codec, Payload}
    cells = :binary.copy(<<0::16-little>>, 66 * 66 * 66)
    idx = Payload.cell_index({10, 12, 14})

    orig = %Payload{
      level: 0,
      region: {0, 0, -3},
      seq: 1049,
      content_version: 111,
      cells: cells,
      refined: %{idx => %{0 => {14, {1, 0}}}},
      instances: %{
        {1, 0} => %{definition_id: <<7::256>>, anchor: {80, 160, -1400}, orientation: 0}
      }
    }

    raw = Payload.encode(orig, %{}, 1049, 111)
    restamped = Codec.restamp_payload(raw, {0, 47, -3}, 3, 222)
    assert {:ok, decoded} = Payload.decode(restamped)
    assert decoded.region == {0, 47, -3}
    assert decoded.seq == 3
    assert decoded.content_version == 222
    assert decoded.refined == orig.refined
    assert decoded.instances[{1, 0}].anchor == {80, 160 + 47 * 512, -1400}
  end
end
