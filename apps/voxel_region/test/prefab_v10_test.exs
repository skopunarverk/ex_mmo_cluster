defmodule VoxelRegion.PrefabV10Test do
  use ExUnit.Case, async: true
  @moduletag :t0

  alias VoxelRegion.Prefab
  alias VoxelRegion.Prefab.{Catalog, DiskCodec}

  # 手算 VXPD v10 黄金字节（与 UE 端 VoxelBlueprintActionWireTests.cpp 逐字节对齐）：
  # 1 宏格 (0,0,0)=石头11，0 微格，0 子件，0 附件，0 呈现绑定 (v10 允许 b=0)，
  # 2 条动作绑定（每条先写 triggers 挂载实体格，再写 cells 作用格）：
  #   0: fill(1), fuel(1), mat=0, label="煤"(3 B: E7 85 A4), triggers=[(0,0,0)], cells=[(0,1,0), (-1,1,0)]
  #   1: take(2), exact(0), mat=24, label=""(0 B), triggers=[(0,0,0)], cells=[(1,1,0)]
  @label_coal "煤"
  @v10_golden <<"VXPD", 10::little-32, 0::little-32, 0::little-32, 0::little-32, 1::little-32,
                0::signed-little-32, 0::signed-little-32, 0::signed-little-32, 11::little-16,
                0::little-32, 2::8, 1::8, 1::8, 0::little-16, 3::8, @label_coal::binary, 1::8,
                0::signed-little-32, 0::signed-little-32, 0::signed-little-32, 2::8,
                0::signed-little-32, 1::signed-little-32, 0::signed-little-32,
                -1::signed-little-32, 1::signed-little-32, 0::signed-little-32, 2::8, 0::8,
                24::little-16, 0::8, 1::8, 0::signed-little-32, 0::signed-little-32,
                0::signed-little-32, 1::8, 1::signed-little-32, 1::signed-little-32,
                0::signed-little-32>>

  test "VXPD v10（含 b=0 无呈现绑定与 b>0 有呈现绑定）手算黄金字节逐字节一致且 VXPZ 无损还原" do
    assert {:ok, defn} = Prefab.decode(@v10_golden)

    assert defn.macro_cells == [{{0, 0, 0}, 11}]
    assert Map.get(defn, :presentation_bindings, %{}) == %{}

    assert defn.action_bindings == [
             %{
               action: :fill,
               filter: :fuel,
               label: "煤",
               triggers: [{0, 0, 0}],
               cells: [{0, 1, 0}, {-1, 1, 0}]
             },
             %{
               action: :take,
               filter: {:exact, 24},
               label: "",
               triggers: [{0, 0, 0}],
               cells: [{1, 1, 0}]
             }
           ]

    assert Prefab.encode(defn) == @v10_golden

    # VXPZ 压缩后解码逐字节等价且 SHA-256 不变
    assert {:ok, packed} = DiskCodec.encode(@v10_golden)
    assert <<"VXPZ", 1, _::binary>> = packed
    assert {:ok, @v10_golden} == DiskCodec.decode(packed)

    # 带呈现绑定 b=1 的 v10 同样往返无损
    with_pres = Map.put(defn, :presentation_bindings, %{11 => 3})
    bytes = Prefab.encode(with_pres)
    assert <<"VXPD", 10::little-32, _::binary>> = bytes
    assert {:ok, decoded} = Prefab.decode(bytes)
    assert decoded.presentation_bindings == %{11 => 3}
    assert decoded.action_bindings == defn.action_bindings
    assert {:ok, packed2} = DiskCodec.encode(bytes)
    assert {:ok, ^bytes} = DiskCodec.decode(packed2)
  end

  test "拒绝空动作表伪 v10、悬空触发块、越界/保留字段非法、v4 b=0、旧版尾随垃圾以及与机构混装" do
    # 1. action_count = 0 的伪 v10
    empty_v10 =
      <<"VXPD", 10::little-32, 0::little-32, 0::little-32, 0::little-32, 1::little-32,
        0::signed-little-32, 0::signed-little-32, 0::signed-little-32, 11::little-16,
        0::little-32, 0::8>>

    assert {:error, :invalid_definition} == Prefab.decode(empty_v10)

    # 2. v10 尾随垃圾与截断
    assert {:error, :invalid_definition} == Prefab.decode(@v10_golden <> <<0>>)

    assert {:error, :invalid_definition} ==
             Prefab.decode(binary_part(@v10_golden, 0, byte_size(@v10_golden) - 1))

    # 3. 通配 filter_kind != 0 却带非零 material_id
    bad_mat =
      <<"VXPD", 10::little-32, 0::little-32, 0::little-32, 0::little-32, 1::little-32,
        0::signed-little-32, 0::signed-little-32, 0::signed-little-32, 11::little-16,
        0::little-32, 1::8, 1::8, 1::8, 15::little-16, 0::8, 1::8, 0::signed-little-32,
        0::signed-little-32, 0::signed-little-32, 1::8, 0::signed-little-32, 1::signed-little-32,
        0::signed-little-32>>

    assert {:error, :invalid_definition} == Prefab.decode(bad_mat)

    # 4. 挂载块指向蓝图外空气格 (5,5,5) 必须拒绝（解码与编码均拒）
    air_trigger =
      <<"VXPD", 10::little-32, 0::little-32, 0::little-32, 0::little-32, 1::little-32,
        0::signed-little-32, 0::signed-little-32, 0::signed-little-32, 11::little-16,
        0::little-32, 1::8, 1::8, 1::8, 0::little-16, 0::8, 1::8, 5::signed-little-32,
        5::signed-little-32, 5::signed-little-32, 1::8, 0::signed-little-32, 1::signed-little-32,
        0::signed-little-32>>

    assert {:error, :invalid_definition} == Prefab.decode(air_trigger)

    assert_raise ArgumentError, fn ->
      Prefab.encode(%{
        cells: [],
        macro_cells: [{{0, 0, 0}, 11}],
        children: [],
        action_bindings: [
          %{action: :fill, filter: :fuel, label: "", triggers: [{5, 5, 5}], cells: [{0, 1, 0}]}
        ]
      })
    end

    # 5. v4 b=0 与 v3 尾随垃圾仍严格拒绝
    v4_zero =
      <<"VXPD", 4::little-32, 0::little-32, 0::little-32, 0::little-32, 1::little-32,
        0::signed-little-32, 0::signed-little-32, 0::signed-little-32, 11::little-16,
        0::little-32>>

    assert {:error, :invalid_definition} == Prefab.decode(v4_zero)

    v3_valid =
      Prefab.encode(%{cells: [], macro_cells: [{{0, 0, 0}, 11}], children: [], attachments: []})

    assert {:error, :invalid_definition} == Prefab.decode(v3_valid <> <<1, 0>>)

    # 6. 机构定义不可混装 action_bindings
    assert_raise ArgumentError, fn ->
      Prefab.encode(%{
        cells: [{{0, 0, 0}, 11}],
        macro_cells: [],
        children: [],
        mechanism: %{parts: [%{id: "p", role: :dynamic, cells: [{:micro, {0, 0, 0}}]}], mounts: []},
        action_bindings: [
          %{action: :fill, filter: :fuel, label: "", triggers: [{0, 0, 0}], cells: [{0, 1, 0}]}
        ]
      })
    end
  end

  test "单 occurrence 本地动作表、同一子件引用两次、纯微格带动作递归宏格对齐与 Descriptor 轻投影" do
    # 纯微格但带 action_bindings 的子定义（微格 (0,0,0) 占据宏格 {0,0,0}，可作挂载块）
    child_bytes =
      Prefab.encode(%{
        cells: [{{0, 0, 0}, 11}],
        macro_cells: [],
        children: [],
        action_bindings: [
          %{action: :fill, filter: :fuel, label: "炉口", triggers: [{0, 0, 0}], cells: [{0, 1, 0}]}
        ]
      })

    child_id = :crypto.hash(:sha256, child_bytes)
    {:ok, child_def} = Prefab.decode(child_bytes)

    # 父定义不直接含宏格，却引用了两次同一个带动作子件（锚点均 8 对齐）
    parent_aligned_bytes =
      Prefab.encode(%{
        cells: [{{0, 0, 0}, 11}],
        macro_cells: [],
        children: [
          %{slot: 1, definition_id: child_id, anchor: {16, 0, 0}, orientation: 0},
          %{slot: 2, definition_id: child_id, anchor: {32, 0, 0}, orientation: 1}
        ]
      })

    parent_id = :crypto.hash(:sha256, parent_aligned_bytes)
    {:ok, parent_def} = Prefab.decode(parent_aligned_bytes)

    assert {:ok, catalog} = Prefab.publish(%{child_id => child_def, parent_id => parent_def})
    # 递归透传宏格对齐需求：纯微格父件因含带动作子件必须宏格对齐
    assert catalog[child_id].has_macro_cells == true
    assert catalog[parent_id].has_macro_cells == true
    # 每个 occurrence 只保自身本地绑定，父件不跨子件扁平合并
    assert catalog[child_id].action_bindings == child_def.action_bindings
    assert catalog[parent_id].action_bindings == []

    # Descriptor 轻投影携带本定义 action_bindings
    desc = Catalog.descriptor(child_id, nil, byte_size(child_bytes), catalog[child_id])
    assert desc.action_bindings == child_def.action_bindings
    assert desc.has_macro_cells == true

    # 子件未按 8 微格对齐时，发布必须拒绝 :misaligned
    parent_misaligned_bytes =
      Prefab.encode(%{
        cells: [{{0, 0, 0}, 11}],
        macro_cells: [],
        children: [
          %{slot: 1, definition_id: child_id, anchor: {3, 0, 0}, orientation: 0}
        ]
      })

    bad_id = :crypto.hash(:sha256, parent_misaligned_bytes)
    {:ok, bad_def} = Prefab.decode(parent_misaligned_bytes)
    assert {:error, :misaligned} == Prefab.publish(%{child_id => child_def, bad_id => bad_def})
  end

  test "负坐标与 24 向旋转变换与宏格 footprint 逐格一致" do
    local = [{0, 1, 0}, {-1, 2, -2}]
    anchor = {-16, 8, -24}

    for orientation <- 0..23 do
      expected =
        Prefab.macro_footprint(
          %{nodes: [%{macro_cells: Enum.map(local, &{&1, 11})}]},
          anchor,
          orientation
        )
        |> Enum.map(&elem(&1, 0))

      assert Prefab.transform_macro_coords(local, anchor, orientation) == expected
    end
  end
end
