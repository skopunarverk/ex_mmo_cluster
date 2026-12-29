defmodule MmoContracts.MovablePartsTest do
  use ExUnit.Case, async: true
  alias MmoContracts.{MovableParts, Voxel.Codec}

  test "VXPD 13 双扇关节和严格长度" do
    a = <<1::little-32, 0, 1, 2, 500::little-16, -1::signed-little-32, 0::64, 2, 1, 65>>
    b = <<2::little-32, 1, 1, 2, 250::little-16, 0::64, 64::little-32, 0>>
    bytes = <<2>> <> a <> b

    assert {:ok, [%{label: "A", axis_step: 2}, %{delta_micro: {0, 0, 64}}] = js} =
             MovableParts.decode_section(bytes)

    assert MovableParts.encode_section(js) == bytes

    for bad <- [
          bytes <> <<0>>,
          <<2>> <> b <> a,
          <<2>> <> a <> a,
          <<1>> <> binary_part(a, 0, 23) <> <<255>>,
          <<1, 1::little-32, 1, 0, 0, 249::little-16, 1::little-32, 0::64, 0>>,
          <<1, 1::little-32, 1, 0, 0, 500::little-16, 0::96, 0>>,
          <<1, 1::little-32, 1, 0, 0, 500::little-16, 1::little-32, 1::little-32, 0::32, 0>>
        ] do
      assert {:error, :invalid_definition} = MovableParts.decode_section(bad)
    end
  end

  test "39 B 上行与 M1 下行" do
    for action <- 0..3 do
      bytes = <<0x8B, 1::64, 2::32, 3::64, 4::64, 5::32, 6::32, action, 0>>
      assert {:ok, {:voxel_movable_part_intent, _} = msg} = Codec.decode(bytes)
      assert {:ok, ^bytes} = Codec.encode(msg)
      assert {:error, _} = Codec.decode(bytes <> <<0>>)
    end

    assert {:error, _} = Codec.decode(<<0x8B, 0::288, 0, 1>>)

    body =
      <<1::64, 2::64, 3::64, 4::64, 1, 1::16, 5::64, 6::32, 7::32, 1, 3, 4, 1::16, 2, 5::64,
        6::32, 7::32, 5::64, 8::32, 9::64>>

    bytes = <<255, 1::16, 3, 9, byte_size(body)::32, body::binary>>
    assert {:ok, msg} = Codec.decode_m1(bytes)
    assert {:ok, ^bytes} = Codec.encode_m1(msg)

    assert {:error, _} =
             Codec.decode_m1(<<255, 1::16, 3, 9, byte_size(body) + 1::32, body::binary, 0>>)
  end

  test "过渡起帧两轨迹与两种缺口，任意截断拒收" do
    id = %MmoContracts.Session.Identity{session_epoch: 1, scene_id: 2, scene_epoch: 3}

    for {kind, motion, mask} <- [
          {1, [0.0, -2.0, 0.0], [0, 3, 7]},
          {2, [1.0, 1.0, 1.0, 0.0, 1.0, 0.0, -3.14], <<1::512>>}
        ] do
      row = %{
        phase: 1,
        key: {{4, 0}, 1},
        leaf_id: {4, 1},
        definition_id: <<2::256>>,
        start_seq: 5,
        anchor: {-5, 2, 3},
        orientation: 23,
        motion_kind: kind,
        t0_us: 1000,
        t1_us: 501_000,
        motion: motion,
        mask: mask
      }

      msg = %MmoContracts.Voxel.MovablePartSync{
        identity: id,
        frame: 1,
        full_replace: 0,
        transitions: [row]
      }

      assert {:ok, <<255, 1::16, 3, 9, n::32, body::binary>> = bytes} = Codec.encode_m1(msg)
      assert {:ok, ^msg} = Codec.decode_m1(bytes)

      for size <- 0..(n - 1) do
        assert {:error, :invalid_m1_message} =
                 Codec.decode_m1(
                   <<255, 1::16, 3, 9, size::32, binary_part(body, 0, size)::binary>>
                 )
      end
    end
  end

  require Codec

  test "独立黄金字节覆盖 VXPD 13、可靠操作与三阶段下行" do
    assert Codec.is_opcode(0x8B)

    vxpd =
      <<"VXPD", 13::little-32, 1::little-32, 0::96, 11::little-16, 1::little-32, 1::little-32,
        1::256, 0::96, 0, 0::96, 1, 1::little-32, 0, 0, 1, 500::little-16, 0::96, 0, 0>>

    <<"VXPD", 13::little-32, _::binary-size(83), section::binary>> = vxpd
    assert {:ok, [%{duration_ms: 500, axis_step: 0}]} = MovableParts.decode_section(section)

    assert {:ok, <<0x8B, 1::64, 2::32, 3::64, 4::64, 0::32, 1::32, 3, 3>>} =
             Codec.encode(
               {:voxel_movable_part_intent,
                %{
                  request_id: 1,
                  client_intent_seq: 2,
                  logical_scene_id: 3,
                  parent_id: {4, 0},
                  child_slot: 1,
                  action: 3,
                  param: 3
                }}
             )

    head = <<1::64, 2::64, 3::64, 4::64, 0>>
    lock = <<1::16, 4::64, 0::32, 1::32, 1, 3, 3>>
    ids = <<4::64, 0::32, 1::32, 4::64, 1::32>>

    start =
      <<1, ids::binary, 1::256, 5::64, -1::signed-64, 0::128, 0, 1, 1::64, 500_001::64,
        2.0::float-64, 0::128, 2, 65535::16, 1::32, 2::32, 19::16>>

    for {n, tail} <- [
          {56, <<lock::binary, 0::16>>},
          {185, <<0::16, 1::16, start::binary>>},
          {74, <<0::16, 1::16, 2, ids::binary, 6::64>>}
        ] do
      bytes = <<255, 1::16, 3, 9, n::32, head::binary, tail::binary>>
      assert {:ok, msg} = Codec.decode_m1(bytes)
      assert {:ok, ^bytes} = Codec.encode_m1(msg)
    end
  end

  test "计数、旋轴、稀疏索引边界" do
    alias MmoContracts.Voxel.MovablePartSync
    id = %MmoContracts.Session.Identity{session_epoch: 1, scene_id: 2, scene_epoch: 3}
    lock = %{key: {{4, 0}, 1}, present: 1, lock_mode: 0, flags: 1}

    assert {:error, :invalid_m1_message} =
             Codec.encode_m1(%MovablePartSync{
               identity: id,
               frame: 1,
               full_replace: 1,
               locks: List.duplicate(lock, 65536)
             })

    assert {:error, :invalid_m1_message} =
             Codec.encode_m1(%MovablePartSync{
               identity: id,
               frame: 1,
               full_replace: 1,
               transitions: List.duplicate(%{}, 65536)
             })

    for {axis, mask} <- [
          {0.0, <<0>>},
          {0.5, <<0>>},
          {1.0, <<2, 1::16, 0::8>>},
          {1.0, <<2, 2::16, 1::16, 1::16>>},
          {1.0, <<2, 2::16, 2::16, 1::16>>},
          {1.0, <<2, 1::16, 32768::16>>},
          {1.0, <<2, 65535::16, 1::32, 1_081_344::32, 1::16>>}
        ] do
      body =
        <<1::64, 2::64, 3::64, 4::64, 0, 0::16, 1::16, 1, 4::64, 0::32, 1::32, 4::64, 1::32,
          1::256, 5::64, 0::192, 0, 2, 1::64, 500_001::64, 0::192, axis::float-64, 0::128,
          3.14::float-64, mask::binary>>

      assert {:error, :invalid_m1_message} =
               Codec.decode_m1(<<255, 1::16, 3, 9, byte_size(body)::32, body::binary>>)

      <<prefix::binary-size(172), _::64, _::binary>> = body

      for special <- [0x7FF0000000000000, 0x7FF8000000000000] do
        invalid = <<prefix::binary, special::64, 0::128, 3.14::float-64, 0>>

        assert {:error, :invalid_m1_message} =
                 Codec.decode_m1(<<255, 1::16, 3, 9, byte_size(invalid)::32, invalid::binary>>)
      end
    end
  end

  test "锁字段不可截断，速度和角速度与碰撞契约同界" do
    alias MmoContracts.Voxel.MovablePartSync

    msg = %MovablePartSync{
      identity: %MmoContracts.Session.Identity{session_epoch: 1, scene_id: 2, scene_epoch: 3},
      frame: 1,
      full_replace: 0
    }

    for {k, v} <- [lock_mode: 256, present: 2, flags: 8] do
      row = Map.put(%{key: {{1, 0}, 1}, present: 1, lock_mode: 0, flags: 0}, k, v)
      assert {:error, :invalid_m1_message} = Codec.encode_m1(%{msg | locks: [row]})
    end

    for {kind, motion} <- [{1, [43.0, 43.0, 0.0]}, {2, [0.0, 0.0, 0.0, 0.0, 1.0, 0.0, -20.1]}] do
      row = %{
        phase: 1,
        key: {{4, 0}, 1},
        leaf_id: {4, 1},
        definition_id: <<2::256>>,
        start_seq: 5,
        anchor: {-5, 2, 3},
        orientation: 23,
        motion_kind: kind,
        t0_us: 1000,
        t1_us: 501_000,
        motion: motion,
        mask: nil
      }

      assert {:error, :invalid_m1_message} = Codec.encode_m1(%{msg | transitions: [row]})
      values = for x <- motion, into: <<>>, do: <<x::float-64>>

      body =
        <<1::64, 2::64, 3::64, 1::64, 0, 0::16, 1::16, 1, 4::64, 0::32, 1::32, 4::64, 1::32,
          2::256, 5::64, 0::192, 23, kind, 1000::64, 501_000::64, values::binary, 0>>

      assert {:error, :invalid_m1_message} =
               Codec.decode_m1(<<255, 1::16, 3, 9, byte_size(body)::32, body::binary>>)
    end
  end
end
