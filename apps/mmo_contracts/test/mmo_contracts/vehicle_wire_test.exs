defmodule MmoContracts.VehicleWireTest do
  use ExUnit.Case, async: true
  @moduletag :t0
  alias MmoContracts.Session
  alias MmoContracts.Session.Codec

  @id %Session.Identity{session_epoch: 1, scene_id: 2, scene_epoch: 3}
  @action %Session.VehicleAction{
    identity: @id,
    request_id: 7,
    vehicle_id: 9,
    action_kind: 5,
    target_id: "helm",
    surge: 0.5,
    yaw: -0.25,
    heave: 0.75,
    value: 0.0,
    flags: 31
  }
  @result %Session.VehicleActionResult{
    identity: @id,
    request_id: 7,
    vehicle_id: 9,
    action_kind: 5,
    ok: 1,
    reason: "ok"
  }
  @cell %Session.VehicleCell{x: -32768, y: 1, z: 32767, material: 91, role: 25}
  @pose [
    identity: @id,
    vehicle_id: 9,
    server_tick: 60,
    pos: {1.0, -2.0, 3.0},
    vel: {4.0, 5.0, 6.0},
    yaw_rad: 0.5,
    pitch_rad: -0.25,
    roll_rad: 0.125,
    helm_holder_cid: 10,
    grounded: 1
  ]
  @enter struct!(
           Session.VehicleEnter,
           @pose ++ [spec_id: "test", name: "舟", vehicle_kind: 3, cells: [@cell]]
         )
  @state struct!(
           Session.VehicleState,
           @pose ++
             [
               flags: 11,
               port_rpm: 100.0,
               starboard_rpm: 200.0,
               lift_current_a: 3.0,
               repulsor_q: -0.5,
               repulsor_potential_j: -16.0,
               attraction_reserve_j: 16.0,
               substrate_kind: 1,
               rider_cids: [10, 20]
             ]
         )
  @leave %Session.VehicleLeave{identity: @id, vehicle_id: 9, reason: 2}

  # 按字段表用独立的 Python struct.pack 大端排列，含完整 M1 头。
  @golden ~w(
    FF00010126000000500000000000000001000000000000000200000000000000030000000000000007000000000000000905000468656C6D3FE0000000000000BFD00000000000003FE800000000000000000000000000001F
    FF000101270000002E00000000000000010000000000000002000000000000000300000000000000070000000000000009050100026F6B
    FF000101280000009000000000000000010000000000000002000000000000000300000000000000090004746573740003E8889F03000000000000003C3FF0000000000000C00000000000000040080000000000004010000000000000401400000000000040180000000000003FE0000000000000BFD00000000000003FC0000000000000000000000000000A010001800000017FFF005B19
    FF00010129000000BC0000000000000001000000000000000200000000000000030000000000000009000000000000003C3FF0000000000000C00000000000000040080000000000004010000000000000401400000000000040180000000000003FE0000000000000BFD00000000000003FC0000000000000000000000000000A010B405900000000000040690000000000004008000000000000BFE0000000000000C03000000000000040300000000000000102000000000000000A0000000000000014
    FF0001012A00000021000000000000000100000000000000020000000000000003000000000000000902
)

  test "Hello 71 新增五帧逐字节往返，拒绝截断" do
    assert Codec.protocol_version() == 75

    for {value, hex} <- Enum.zip([@action, @result, @enter, @state, @leave], @golden) do
      bytes = Base.decode16!(hex)
      assert {:ok, ^bytes} = Codec.encode(value)
      assert {:ok, ^value} = Codec.decode(bytes)

      assert {:error, :invalid_m1_message} =
               Codec.decode(binary_part(bytes, 0, byte_size(bytes) - 1))
    end
  end

  test "非法枚举、保留位、长度与身份引用在解码边界拒绝" do
    for value <- [
          %{@action | action_kind: 8},
          %{@action | flags: 32},
          %{@action | target_id: String.duplicate("a", 129)},
          %{@action | vehicle_id: 0},
          %{@action | action_kind: 0},
          %{@result | ok: 2},
          %{@result | action_kind: 8},
          %{@result | reason: ""},
          %{@enter | vehicle_kind: 4},
          %{@enter | grounded: 2},
          %{@enter | cells: List.duplicate(@cell, 2049)},
          %{@state | grounded: 2},
          %{@state | flags: 32},
          %{@state | substrate_kind: 3},
          %{@state | rider_cids: Enum.to_list(1..33)},
          %{@state | rider_cids: [10, 10]},
          %{@leave | reason: 3}
        ] do
      {:ok, bytes} = Codec.encode(value)
      assert {:error, :invalid_m1_message} = Codec.decode(bytes)
    end
  end

  test "拒绝非有限轴值" do
    <<head::binary-size(56), _::64, tail::binary>> = Base.decode16!(hd(@golden))

    for bits <- [0x7FF0000000000000, 0xFFF0000000000000, 0x7FF8000000000001] do
      assert {:error, :invalid_m1_message} =
               Codec.decode(<<head::binary, bits::64, tail::binary>>)
    end
  end
end
