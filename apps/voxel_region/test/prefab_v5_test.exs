defmodule VoxelRegion.PrefabV5Test do
  use ExUnit.Case, async: true
  @moduletag :t0
  alias VoxelRegion.Prefab

  @base <<1::little-32, 0::96, 19::little-16, 0::64, 1::little-32, -1::signed-little-32, 0::64,
          11::little-16>>
  @bindings <<1::little-32, 11::little-16, 3::little-16>>
  @part <<2, 1, "F", 0, 1, 1, 1, "D", 1, 1, 0>>
  @drive <<1, 1, "A", 1, 1, 0::96, 0, 8000::little-32, -8260::signed-little-32, 2127::little-16,
           65::little-16, 0::32, 1>>
  @head <<"VXPD", 5::little-32, @base::binary, @bindings::binary>>
  @definition %{
    cells: [{{0, 0, 0}, 19}],
    macro_cells: [{{-1, 0, 0}, 11}],
    children: [],
    attachments: []
  }

  test "从混合格及显式绑定冻结三版字节，含有符号吸引场" do
    assert Prefab.encode(Map.put(@definition, :mechanism, nil)) ==
             <<"VXPD", 3::little-32, @base::binary>>

    d = Map.put(@definition, :presentation_bindings, %{11 => 3})
    assert Prefab.encode(d) == <<"VXPD", 4::little-32, @base::binary, @bindings::binary>>
    cell = {:micro, {0, 0, 0}}

    meta = %{
      parts: [
        %{id: "F", role: :fixed, cells: [{:macro, {-1, 0, 0}}]},
        %{id: "D", role: :dynamic, cells: [cell]}
      ],
      mounts: [
        %{
          id: "A",
          part: "D",
          cell: cell,
          program: {:coupling, [q_j_kg: -8.26, b_per_s: 21.27, radius_m: 0.65, energy_j: 8000]},
          auto_trimmed: true
        }
      ]
    }

    draft = Map.put(d, :mechanism, meta)
    gold = @head <> @part <> @drive
    assert Prefab.encode(draft) == gold
    assert {:ok, ^draft} = Prefab.decode(gold)
    assert {:ok, id, c} = Prefab.compile(gold, %{})
    assert id == :crypto.hash(:sha256, gold)
    assert c.material_counts.micro == %{19 => 1} and c.material_counts.macro == %{11 => 1}

    nested =
      Prefab.encode(%{
        children: [%{slot: 0, definition_id: id, anchor: {0, 0, 0}, orientation: 0}],
        cells: []
      })

    assert {:error, :nested_mechanism} = Prefab.compile(nested, %{id => c})
  end

  test "禁止遗漏、重复格、无动件、错误引用、挂点错件、无效标志与多余字节" do
    <<prefix::binary-size(3), _, rest::binary>> = @drive

    for tail <- [
          <<1, 1, "D", 1, 1, 0, 0>>,
          <<2, 1, "F", 0, 1, 0, 1, "D", 1, 1, 0, 0>>,
          <<2, 1, "F", 0, 1, 1, 1, "D", 0, 1, 0, 0>>,
          <<2, 1, "F", 0, 1, 2, 1, "D", 1, 1, 0, 0>>,
          @part <> prefix <> <<0>> <> rest,
          @part <> prefix <> <<2>> <> rest,
          @part <> binary_part(@drive, 0, byte_size(@drive) - 1) <> <<2>>,
          @part <> @drive <> <<1>>,
          @part <> <<7>>,
          @part <> prefix
        ] do
      assert {:error, :invalid_definition} = Prefab.decode(@head <> tail)
      assert {:error, :invalid_definition} = Prefab.compile(@head <> tail, %{})
    end
  end
end
