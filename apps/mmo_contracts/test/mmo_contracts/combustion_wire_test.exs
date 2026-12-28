defmodule MmoContracts.CombustionWireTest do
  use ExUnit.Case, async: true
  @moduletag :t0
  alias MmoContracts.{Session, Voxel}

  # 只测试：与 Voxim ConfirmedCombustion 测试使用同一组目标、能量与温度。
  defp state do
    %{
      request_id: 0,
      seq: 7,
      micro: {336, 4112, 504},
      granularity: 0,
      incarnation: 2,
      owner: {0, 0},
      material: 19,
      hp: 90.0,
      max_hp: 100.0,
      defense: 0.0,
      digest: :binary.copy(<<0xA5>>, 32),
      flags: 0,
      temperature_kelvin: 307.0
    }
  end

  defp bytes(row) do
    {:ok, packet} = Voxel.Codec.encode({:voxel_property_state, row})
    IO.iodata_to_binary(packet)
  end

  test "供料预览只接受有请求号的普通格与预制件射线查询，旧查询不带预览" do
    query = fn id, action, granularity, beacon ->
      <<0x7D, id::64, 2::32, 3::64, action, 0.0::float-64, 1.0::float-64, 0.0::float-64,
        -8::signed-64, 16::64, 24::64, 23::64, 19::64, 7::32, 11::16, 1::16, granularity,
        byte_size(beacon), beacon::binary>>
    end

    for g <- [0, 2] do
      old = query.(1, 0, g, "")
      assert byte_size(old) == 96
      assert {:ok, {:voxel_tool_intent, plain}} = Voxel.Codec.decode(old)
      refute Map.has_key?(plain, :reaction_preview)
      assert {:ok, {:voxel_tool_intent, preview}} = Voxel.Codec.decode(old <> <<1>>)
      assert preview == Map.put(plain, :reaction_preview, true)
    end

    for invalid <- [
          query.(0, 0, 0, "") <> <<1>>,
          query.(1, 1, 0, "") <> <<1>>,
          query.(1, 0, 1, "") <> <<1>>,
          query.(1, 0, 3, "") <> <<1>>,
          query.(1, 0, 0, "a") <> <<1>>,
          query.(1, 0, 0, "") <> <<0>>,
          query.(1, 0, 0, "") <> <<1, 1>>
        ] do
      assert {:error, :invalid_message} = Voxel.Codec.decode(invalid)
    end
  end

  test "预览仅追加到单播属性末尾，方向固定五字节，不能混入复制或不合法的路径" do
    row = %{state() | request_id: 1}
    <<base::binary-size(120), 0, 307.0::float-64>> = bytes(row)
    preview = %{status: 2, temperature_kelvin: 400.0, extra_bp: 500, steps: [1, 3]}

    assert bytes(Map.put(row, :reaction_preview, preview)) ==
             <<base::binary, 32, 307.0::float-64, 2, 400.0::float-64, 500::16, 2, 1, 3, 0, 0, 0>>

    cold = %{preview | status: 3, extra_bp: 0, steps: [6, 5, 2, 1, 4]}
    leaf = %{row | granularity: 2} |> Map.delete(:temperature_kelvin)

    assert <<_::binary-size(120), 32, 3, 400.0::float-64, 0::16, 5, 6, 5, 2, 1, 4>> =
             bytes(Map.put(leaf, :reaction_preview, cold))

    for invalid <- [
          Map.put(state(), :reaction_preview, preview),
          Map.put(%{row | granularity: 1}, :reaction_preview, preview),
          Map.put(%{row | flags: 1}, :reaction_preview, preview),
          Map.put(row, :reaction_preview, %{preview | status: 0}),
          Map.put(row, :reaction_preview, %{preview | extra_bp: 2001}),
          Map.put(row, :reaction_preview, %{preview | steps: []}),
          Map.put(row, :reaction_preview, %{preview | steps: [1, 7]})
        ] do
      assert {:error, :invalid_message} = Voxel.Codec.encode({:voxel_property_state, invalid})
    end
  end

  test "Hello 71 接纳，旧 Hello 在线边界拒绝" do
    version = Session.Codec.protocol_version()

    hello = %Session.Hello{
      protocol_version: version,
      kernel_id: <<1::256>>,
      profile_id: <<2::256>>
    }

    {:ok, packet} = Session.Codec.encode(hello)
    assert {:ok, ^hello} = Session.Codec.decode(packet)
    <<prefix::binary-size(9), ^version::16, tail::binary>> = packet

    for version <- 1..22 do
      assert {:error, :invalid_m1_message} =
               Session.Codec.decode(prefix <> <<version::16>> <> tail)
    end
  end

  test "温度之后追加燃烧后缀，熄灭保留未耗燃料" do
    thermal = bytes(state())
    assert byte_size(thermal) == 129
    assert byte_size(bytes(Map.delete(state(), :temperature_kelvin))) == 121

    for {burning, flag, fuel, power} <- [
          {true, 1, 12345.0, 1000.0},
          {false, 0, 11000.0, 0.0},
          {false, 0, 0.0, 0.0}
        ] do
      packet =
        bytes(Map.merge(state(), %{burning: burning, remaining_fuel_j: fuel, power_w: power}))

      assert packet == thermal <> <<flag, fuel::float-64, power::float-64>>
      assert byte_size(packet) == 146
    end
  end

  test "完整属性快照与后续批次原样传输燃烧确认状态" do
    packet =
      bytes(Map.merge(state(), %{burning: true, remaining_fuel_j: 12345.0, power_w: 1000.0}))

    for complete <- [0, 1] do
      batch = %Voxel.PropertyBatch{
        identity: %Session.Identity{session_epoch: 1, scene_id: 2, scene_epoch: 3},
        transaction_seq: 7,
        l0_min: {0, 7, 0},
        l0_max_exclusive: {1, 9, 1},
        complete: complete,
        hp_enabled: 1,
        digest: state().digest,
        thermal_enabled: 1,
        ambient_kelvin: 293.15,
        epochs: <<>>,
        states: [packet]
      }

      assert {:ok, encoded} = Voxel.Codec.encode_m1(batch)
      assert {:ok, ^batch} = Voxel.Codec.decode_m1(encoded)
    end
  end
end
