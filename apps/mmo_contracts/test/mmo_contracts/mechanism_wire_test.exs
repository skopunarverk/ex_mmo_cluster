defmodule MmoContracts.MechanismWireTest do
  use ExUnit.Case, async: true
  alias MmoContracts.Voxel.{Codec, MechanismSnapshot}
  alias MmoContracts.Session.Identity

  test "机构交互固定前缀及动作精确长度" do
    header = <<0x88, 1::64, 2::32, 3::64, 4::64, 5::32, 1>>

    for tail <- [<<1, 0.5::float-64, 0::320>>, <<2, 1.25::float-64>>, <<3, 2>>] do
      bytes = header <> tail
      assert {:ok, {:voxel_mechanism_intent, %{instance_id: {4, 5}}} = msg} = Codec.decode(bytes)
      assert {:ok, ^bytes} = Codec.encode(msg)
      assert {:error, :invalid_message} = Codec.decode(bytes <> <<0>>)
    end

    for tail <- [<<3, 3>>, <<1, 0::32>>, <<2, -1.0::float-64>>, <<2, 0x7FF8000000000000::64>>] do
      assert {:error, :invalid_message} = Codec.decode(header <> tail)
    end
  end

  test "M1 第八种快照与旧信封共存，严格核对长度和姿态" do
    identity = %Identity{session_epoch: 1, scene_id: 2, scene_epoch: 3}

    part = %{
      part_index: 1,
      pose: [1.0, 2.0, 3.0, 1.0, 0.0, 0.0, 0.0],
      clearance_m: 0.125,
      seated: false,
      light_w: 100.0,
      active_units: 2,
      energy_j: 500.0,
      extra_load_kg: 0.0
    }

    row = %{
      instance_id: {8, 0},
      definition_id: <<9::256>>,
      anchor_micro: {-1, 2, 3},
      orientation: 1,
      power_enabled: true,
      bank_j: 1200.0,
      parts: [part]
    }

    msg = %MechanismSnapshot{identity: identity, frame: 7, instances: [row]}

    gold =
      <<255, 1::16, 3, 8, 204::32, 1::64, 2::64, 3::64, 7::64, 1::16, 8::64, 0::32, 9::256,
        -1::signed-64, 2::64, 3::64, 1, 1, 1200.0::float-64, 1, 1, 1.0::float-64, 2.0::float-64,
        3.0::float-64, 1.0::float-64, 0::192, 0.125::float-64, 0, 100.0::float-64, 2,
        500.0::float-64, 0::64>>

    assert {:ok, ^gold} = Codec.encode_m1(msg)
    assert {:ok, ^msg} = Codec.decode_m1(gold)
    assert {:error, :invalid_m1_message} = Codec.decode_m1(gold <> <<0>>)
  end
end
