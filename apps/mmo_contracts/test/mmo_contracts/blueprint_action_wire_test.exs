defmodule MmoContracts.BlueprintActionWireTest do
  use ExUnit.Case, async: true

  alias MmoContracts.BlueprintActions
  alias MmoContracts.Voxel.Codec
  require Codec

  # 手算 36 B 大端黄金样本（与 UE 端 VoxelBlueprintActionWireTests.cpp 逐字节对齐）：
  # opcode 0x89 | rid=0x0102030405060708 | seq=0x0000002A | scene=0x0000000000000007 |
  # birth=0x00000000000003E8 (1000) | occ=0x00000002 | action_byte=0x03 (index=3, extinguish=0) | material=0x000F (15)
  @fill_golden <<0x89, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x00, 0x00, 0x00, 0x2A,
                 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x07, 0x00, 0x00, 0x00, 0x00, 0x00,
                 0x00, 0x03, 0xE8, 0x00, 0x00, 0x00, 0x02, 0x03, 0x00, 0x0F>>

  # 熄灭黄金样本：action_byte = 0x85 (bit7=1 extinguish, index=5), material = 0
  @extinguish_golden <<0x89, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x09, 0x00, 0x00, 0x00,
                       0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
                       0x00, 0x00, 0x00, 0x00, 0x10, 0x00, 0x00, 0x00, 0x00, 0x85, 0x00, 0x00>>

  test "0x89 36 B 固定大端编码与解码逐字节匹配，含显式熄灭位" do
    assert byte_size(@fill_golden) == 36
    assert Codec.is_opcode(0x89)

    assert {:ok, {:voxel_blueprint_action_intent, fill} = msg} = Codec.decode(@fill_golden)

    assert fill == %{
             request_id: 0x0102030405060708,
             client_intent_seq: 42,
             logical_scene_id: 7,
             instance_id: {1000, 2},
             action_index: 3,
             extinguish: false,
             material: 15
           }

    assert Codec.intent?(msg)
    assert {:ok, @fill_golden} == Codec.encode(msg)

    assert {:ok, {:voxel_blueprint_action_intent, ext} = ext_msg} =
             Codec.decode(@extinguish_golden)

    assert ext.action_index == 5
    assert ext.extinguish == true
    assert ext.material == 0
    assert Codec.intent?(ext_msg)
    assert {:ok, @extinguish_golden} == Codec.encode(ext_msg)
  end

  test "0x89 拒绝保留位非零、熄灭带非零材料、截断与尾随字节" do
    # 截断与尾随
    assert {:error, :invalid_message} == Codec.decode(binary_part(@fill_golden, 0, 35))
    assert {:error, :invalid_message} == Codec.decode(@fill_golden <> <<0>>)

    # bit 3..6 任一保留位非零必须拒绝
    prefix = binary_part(@fill_golden, 0, 33)

    for bad_byte <- [0x08, 0x10, 0x20, 0x40, 0x88, 0xFF] do
      assert {:error, :invalid_message} == Codec.decode(<<prefix::binary, bad_byte, 0::16>>)
    end

    # extinguish=1 时携带非零 material_id 必须拒绝
    assert {:error, :invalid_message} ==
             Codec.decode(<<prefix::binary, 0x81, 15::16-big>>)

    # 编码侧越界同样拒绝
    bad_idx = {:voxel_blueprint_action_intent,
               %{
                 request_id: 1,
                 client_intent_seq: 1,
                 logical_scene_id: 1,
                 instance_id: {1, 0},
                 action_index: 8,
                 extinguish: false,
                 material: 15
               }}

    refute Codec.intent?(bad_idx)
    assert {:error, :invalid_message} == Codec.encode(bad_idx)
  end

  test "属性轴谓词按目录字段派生，严格区分燃料、冶炼料、成品与冷却剂" do
    materials = %{
      11 => %{"tags" => ["material.rock"]},
      15 => %{
        "ignition_kelvin" => 673.15,
        "fuel_energy_per_macro_j" => 8.0e8,
        "burn_power_per_macro_w" => 4.0e5
      },
      16 => %{"transform_material_id" => 24, "transform_kelvin" => 1373.15},
      20 => %{"phase_peer_material_id" => 21, "tags" => ["material.ice"]},
      21 => %{"phase_peer_material_id" => 20, "tags" => ["material.water"]},
      22 => %{"phase_peer_material_id" => 13, "tags" => ["material.lava"]},
      24 => %{"tags" => ["material.metal"]}
    }

    assert BlueprintActions.matches_filter?(:fuel, 15, materials)
    refute BlueprintActions.matches_filter?(:fuel, 11, materials)
    assert BlueprintActions.matches_filter?(:smeltable, 16, materials)
    refute BlueprintActions.matches_filter?(:smeltable, 24, materials)
    assert BlueprintActions.matches_filter?(:smelt_product, 24, materials)
    refute BlueprintActions.matches_filter?(:smelt_product, 11, materials)
    assert BlueprintActions.matches_filter?(:coolant, 21, materials)
    assert BlueprintActions.matches_filter?(:coolant, 20, materials)
    refute BlueprintActions.matches_filter?(:coolant, 22, materials)
    assert BlueprintActions.matches_filter?({:exact, 16}, 16, materials)
    refute BlueprintActions.matches_filter?({:exact, 16}, 15, materials)
  end

  test "绑定校验拦截空触发/作用格表、重复格、超限、控制字符标签与非法 ignite 过滤" do
    valid = %{
      action: :fill,
      filter: :fuel,
      label: "加燃料",
      triggers: [{0, 0, 0}],
      cells: [{0, 1, 0}, {1, 1, 0}]
    }

    assert BlueprintActions.valid_bindings?([valid])
    refute BlueprintActions.valid_bindings?([])
    refute BlueprintActions.valid_bindings?(List.duplicate(valid, 9))
    refute BlueprintActions.valid_bindings?([%{valid | triggers: []}])
    refute BlueprintActions.valid_bindings?([%{valid | triggers: [{0, 0, 0}, {0, 0, 0}]}])
    refute BlueprintActions.valid_bindings?([%{valid | triggers: for(i <- 0..16, do: {i, 0, 0})}])
    refute BlueprintActions.valid_bindings?([Map.delete(valid, :triggers)])
    refute BlueprintActions.valid_bindings?([%{valid | cells: []}])
    refute BlueprintActions.valid_bindings?([%{valid | cells: [{0, 0, 0}, {0, 0, 0}]}])
    refute BlueprintActions.valid_bindings?([%{valid | cells: for(i <- 0..16, do: {i, 0, 0})}])
    refute BlueprintActions.valid_bindings?([%{valid | label: String.duplicate("炉", 9)}])
    refute BlueprintActions.valid_bindings?([%{valid | label: "a\nb"}])
    refute BlueprintActions.valid_bindings?([%{valid | filter: {:exact, 0}}])
    refute BlueprintActions.valid_bindings?([%{valid | action: :ignite, filter: :smeltable}])
    assert BlueprintActions.valid_bindings?([%{valid | action: :ignite, filter: :fuel}])
    assert BlueprintActions.valid_bindings?([%{valid | action: :ignite, filter: {:exact, 15}}])
  end

  test "Hello 71 接纳当前握手，拒绝旧版 Hello 70 与 69" do
    alias MmoContracts.Session
    assert Session.Codec.protocol_version() == 71

    hello = %Session.Hello{
      protocol_version: 71,
      kernel_id: <<1::256>>,
      profile_id: <<2::256>>
    }

    assert {:ok, packet} = Session.Codec.encode(hello)
    <<prefix::binary-size(9), 71::16, tail::binary>> = IO.iodata_to_binary(packet)
    assert {:ok, ^hello} = Session.Codec.decode(prefix <> <<71::16>> <> tail)
    assert {:error, :invalid_m1_message} = Session.Codec.decode(prefix <> <<70::16>> <> tail)
    assert {:error, :invalid_m1_message} = Session.Codec.decode(prefix <> <<69::16>> <> tail)
  end
end
