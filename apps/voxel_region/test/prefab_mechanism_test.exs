defmodule VoxelRegion.PrefabMechanismTest do
  @moduledoc "只测试：同一份发布几何的分区与单体边界。"
  use ExUnit.Case, async: true
  alias VoxelRegion.{Assembly, Damage, Prefab, PrefabMechanism}
  alias VoxelRegion.Prefab.Draft

  setup_all do
    path =
      hd(
        Path.wildcard("../../../Voxim/Content/Voxel/Properties/Playable/Published/d895178a*.json")
      )

    props = Damage.load(path)
    %{props: props}
  end

  test "十四微格能编译，单体仍拒绝断连，两件分别按石材积分", %{props: props} do
    cells = for y <- Enum.to_list(0..11) ++ [14, 15], do: {{0, y, 0}, 11}
    draft = %{Draft.new() | cells: cells}
    {:ok, _, compiled} = Prefab.compile(Prefab.encode(draft), %{})
    assert 14 == length(Prefab.footprint(compiled, {0, 0, 0}, 0))
    assert {:error, :disconnected} == Assembly.build(compiled, props)
    keys = for {p, _} <- cells, do: {:micro, p}
    {a, b} = Enum.split(keys, 12)
    base = %{id: "a", role: :fixed, cells: a}
    head = %{id: "b", role: :dynamic, cells: b}
    build = fn specs -> PrefabMechanism.build(compiled, props, specs) end
    assert {:ok, parts} = build.([base, head])
    assert parts["a"].body.mass_kg == 12 * 2650 / 512
    assert parts["b"].body.mass_kg == 2 * 2650 / 512
    assert {:error, :unassigned_cell} == build.([head])
    assert {:error, :unknown_cell} == build.([base, %{head | cells: [{:micro, {1, 1, 1}} | b]}])
    assert {:error, :duplicate_part} == build.([base, %{head | id: "a"}])
    assert {:error, :overlap} == build.([base, %{head | cells: [hd(a) | b]}])
    assert {:error, :empty_part} == build.([base, %{head | cells: []}])
    assert {:error, :disconnected} == build.([%{head | cells: keys}])
    assert {:error, {:missing_density, 11}} == PrefabMechanism.build(compiled, nil, [base, head])
  end

  test "宏微接面和点载荷，面附件拒绝", %{props: props} do
    draft = %{Draft.new() | macro_cells: [{{0, 0, 0}, 11}], cells: [{{8, 0, 0}, 19}]}
    {:ok, _, geometry} = Prefab.compile(Prefab.encode(draft), %{})

    part = %{
      id: 1,
      role: :dynamic,
      cells: [macro: {0, 0, 0}, micro: {8, 0, 0}],
      loads: [%{mass_kg: 5, position_m: {1, 1, 1}}]
    }

    assert {:ok, parts} = PrefabMechanism.build(geometry, props, [part])
    assert parts[1].body.mass_kg == 2655 + 750 / 512
    slot = %{slot: 1, kind: 0, axis: 0, anchor: {0, 0, 0}, size: 1, material: 19}
    attached = %{Draft.new() | cells: [{{0, 0, 0}, 11}], attachments: [slot]}
    {:ok, _, bad} = Prefab.compile(Prefab.encode(attached), %{})
    assert {:error, :unsupported_attachments} == PrefabMechanism.build(bad, props, [part])
  end
end
