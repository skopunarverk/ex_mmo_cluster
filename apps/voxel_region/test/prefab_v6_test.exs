defmodule VoxelRegion.PrefabV6Test do
  use ExUnit.Case, async: true
  @moduletag :t0
  alias VoxelRegion.Prefab

  # 单微格动件。同格的耦合与发光各占一个挂点，面号紧跟各自的 auto。
  @head <<"VXPD", 6::little-32, 1::little-32, 0::96, 19::little-16, 0::128, 1, 1, "D", 1, 1, 0>>
  @coupling <<1, "A", 0, 1, 0::96, 0, 8000::little-32, -8260::signed-little-32, 2127::little-16,
              65::little-16, 0::32, 1>>
  @glow <<1, "L", 0, 1, 0::96, 1, 3000::little-32, 0::64, 100::little-32, 0>>

  test "面号逐条保存，全部复位格心恢复 v5 字节" do
    gold = @head <> <<2>> <> @coupling <> <<0>> <> @glow <> <<4>>
    assert {:ok, draft} = Prefab.decode(gold)

    assert [%{face: 0, auto_trimmed: true}, %{face: 4, auto_trimmed: false}] =
             draft.mechanism.mounts

    assert Prefab.encode(draft) == gold

    <<"VXPD", 6::little-32, body::binary>> = @head
    center = put_in(draft, [:mechanism, :mounts, Access.at(1), :face], 0)

    assert Prefab.encode(center) ==
             <<"VXPD", 5::little-32, body::binary, 2>> <> @coupling <> @glow

    assert_raise ArgumentError, fn ->
      put_in(draft, [:mechanism, :mounts, Access.at(1), :face], 260) |> Prefab.encode()
    end
  end

  test "拒绝全零面、非法面、耦合选面、同格重复灯和不完整尾段" do
    <<1, "L", glow::binary>> = @glow

    for tail <- [
          <<0>>,
          <<1, @glow::binary, 0>>,
          <<1, @glow::binary, 7>>,
          <<1, @coupling::binary, 1>>,
          <<2, @glow::binary, 1, 1, "M", glow::binary, 2>>,
          <<1, @glow::binary>>,
          <<1, @glow::binary, 1, 0>>
        ] do
      assert {:error, :invalid_definition} = Prefab.decode(@head <> tail)
    end
  end

  test "局部六面逐向检查，跨件正对遮挡，反向外露" do
    for {face, opposite, neighbor} <- [
          {1, 2, {-1, 0, 0}},
          {2, 1, {1, 0, 0}},
          {3, 4, {0, -1, 0}},
          {4, 3, {0, 1, 0}},
          {5, 6, {0, 0, -1}},
          {6, 5, {0, 0, 1}}
        ] do
      host = {:micro, {0, 0, 0}}
      other = {:micro, neighbor}
      assert {:error, :invalid_definition} = Prefab.decode(pair(host, other, face))
      assert {:ok, _} = Prefab.decode(pair(host, other, opposite))
    end
  end

  test "负坐标宏格面任一微格遮挡即拒绝，边接触或隔空放行" do
    macro = {:macro, {-1, 0, 0}}
    corner = {:micro, {0, 7, 7}}
    assert {:error, :invalid_definition} = Prefab.decode(pair(macro, corner, 2))
    assert {:error, :invalid_definition} = Prefab.decode(pair(corner, macro, 1))
    assert {:error, :invalid_definition} = Prefab.decode(pair(macro, {:macro, {0, 0, 0}}, 2))
    assert {:ok, _} = Prefab.decode(pair(macro, {:micro, {0, 8, 7}}, 2))
    assert {:ok, _} = Prefab.decode(pair(macro, {:micro, {1, 7, 7}}, 2))
  end

  test "固定件发光挂点仅允许原格心" do
    host = {:micro, {0, 0, 0}}
    other = {:micro, {0, 1, 0}}
    assert {:ok, _} = Prefab.decode(pair(host, other, 0, :fixed))
    assert {:error, :invalid_definition} = Prefab.decode(pair(host, other, 2, :fixed))
  end

  defp pair(host, neighbor, face, role \\ :dynamic) do
    Prefab.encode(%{
      children: [],
      cells: for({:micro, p} <- [host, neighbor], do: {p, 19}),
      macro_cells: for({:macro, p} <- [host, neighbor], do: {p, 11}),
      mechanism: %{
        parts: [
          %{id: "A", role: role, cells: [host]},
          %{id: "B", role: :dynamic, cells: [neighbor]}
        ],
        mounts: [%{id: "L", part: "A", cell: host, face: face, program: {:glow, 100, 3000}}]
      }
    })
  end
end
