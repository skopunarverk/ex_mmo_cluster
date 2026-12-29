defmodule VoxelRegion.MovablePartsTest do
  use ExUnit.Case, async: true
  alias VoxelRegion.{Access, Protection, Prefab}
  alias Prefab.Joints

  @joint %{
    child_slot: 1,
    kind: :revolute,
    axis_step: 0,
    pivot_micro: {0, 0, 0},
    duration_ms: 500,
    group_id: 1,
    label: "",
    trigger_mode: :manual
  }
  @leaf %{children: [], cells: [{{1, 2, 3}, 11}]}
  @ref %{slot: 1, definition_id: <<1::256>>, anchor: {0, 0, 0}, orientation: 0}
  @parent %{cells: [{{0, 0, 0}, 11}], children: [@ref], movable_joints: [@joint]}
  test "六轴按顶点旋转并严格可逆" do
    for {expected, i} <-
          Enum.with_index([
            {1, -4, 2},
            {1, 3, -3},
            {3, 2, -2},
            {-4, 2, 1},
            {-3, 1, 3},
            {2, -2, 3}
          ]),
        o <- 0..23 do
      j = %{@joint | axis_step: i}
      pose = Joints.pose(@ref, j, :open)
      back = Joints.pose(pose, %{j | axis_step: Bitwise.bxor(i, 1)}, :open)
      assert {back.anchor, back.orientation} == {{0, 0, 0}, 0}

      transformed =
        Prefab.footprint(
          @leaf,
          Prefab.point(pose.anchor, {0, 0, 0}, o),
          Prefab.compose(o, pose.orientation)
        )

      assert transformed == Prefab.footprint([{expected, 11}], {0, 0, 0}, o)
      fine = %{mask: <<Bitwise.bsl(1, 209)::little-512>>, flags: 0, representatives: [11]}
      assert MmoContracts.Voxel.Fine.cells(Map.put(pose, :fine, fine)) == [{expected, 11}]
    end
  end

  test "发布校验" do
    bytes = Prefab.encode(@parent)

    assert <<"VXPD", 13::little-32, 1::little-32, 0::96, 11::little-16, 1::little-32,
             1::little-32, 1::256, 0::96, 0, 0::96, 1, 1::little-32, 0, 0, 1, 500::little-16,
             0::96, 0, 0>> = bytes

    assert {:ok, d} = Prefab.decode(bytes)
    assert Prefab.encode(d) == bytes

    compile = fn parent, leaf ->
      Prefab.compile_id(%{0 => parent, @ref.definition_id => leaf}, 0)
    end

    assert {:ok, _} = compile.(@parent, @leaf)

    for {p, l} <- [
          {%{@parent | cells: [{{1, -4, 2}, 11}]}, @leaf},
          {@parent, %{@leaf | children: [@ref]}},
          {@parent, %{fine: %{flags: 1}}},
          {%{@parent | movable_joints: [%{@joint | pivot_micro: {0, 1, 0}}]},
           Map.put(@leaf, :macro_cells, [{{1, 1, 1}, 11}])}
        ] do
      assert {:error, :invalid_definition} = compile.(p, l)
    end
  end

  test "权属、易手、冻结与独立开合权" do
    auth = fn holder, p, mode, act ->
      region = %{
        min: {0, 0},
        max: {1, 1},
        holder: holder,
        lifecycle: if(holder == {:character, 3}, do: :frozen_grace, else: :active)
      }

      Access.authorize_movable_part(
        p,
        Protection.apply(Protection.new(), %{1 => region}),
        %{anchor: {0, 0, 0}, fixed_cells: [{0, 0, 0}], placed_by: 1},
        %{mode: mode, required_perm: nil, allow_rules: []},
        act
      )
    end

    me = {:character, 1}
    assert :ok = auth.(:reserved, me, :public, :operate)
    assert {:error, :no_permission} = auth.(:reserved, me, :public, :manage)
    assert :ok = auth.({:character, 1}, me, :locked, :operate)
    assert {:error, :no_permission} = auth.({:character, 2}, me, :public, :manage)
    assert {:error, :locked} = auth.({:character, 2}, me, :locked, :operate)
    assert {:error, :frozen_region} = auth.({:character, 3}, {:character, 3}, :public, :manage)
    g = {:guild, 1}
    member = {:character, 1, 1, []}
    assert :ok = auth.(g, member, :org_members, :operate)
    assert :ok = auth.(g, {:character, 1, 1, [:manage_roles]}, :locked, :manage)
    assert {:error, :no_permission} = auth.(g, member, :org_members, :manage)
    assert {:error, :locked} = auth.(g, me, :org_members, :operate)

    for mode <- [:locked, :org_permission],
        do: assert({:error, :locked} == auth.(g, member, mode, :operate))
  end

  test "双扇闭态相邻但开态重叠，拒绝整组" do
    refs = [@ref, %{@ref | slot: 2, anchor: {2, 0, 0}}]

    slide = fn slot, x ->
      Map.drop(@joint, [:axis_step, :pivot_micro])
      |> Map.merge(%{kind: :linear, child_slot: slot, delta_micro: {x, 0, 0}})
    end

    p = %{@parent | children: refs, movable_joints: [slide.(1, 1), slide.(2, -1)]}

    assert {:error, :invalid_definition} =
             Prefab.compile_id(%{0 => p, @ref.definition_id => @leaf}, 0)
  end

  test "野外归属与显式规则", _ do
    p = Protection.new()
    owner = %{anchor: {0, 0, 0}, placed_by: 3}

    for rule <- [{:character, 2}, {:guild, 42}, {:guild_perm, 42, :manage_roles}] do
      policy = %{v: 1, mode: :locked, allow_rules: [rule], required_perm: nil}

      assert :ok =
               Access.authorize_movable_part(
                 {:character, 2, 42, [:manage_roles]},
                 p,
                 owner,
                 policy,
                 :operate
               )

      assert :ok = Access.authorize_movable_part({:character, 3}, p, owner, policy, :manage)

      assert {:error, :no_permission} =
               Access.authorize_movable_part(
                 {:character, 3},
                 p,
                 %{owner | placed_by: nil},
                 policy,
                 :manage
               )
    end
  end

  test "转材、缺损只在微格后接宏格的统一序列标差异" do
    d = %{
      cells: [{{1, 0, 0}, 19}, {{2, 0, 0}, 19}],
      macro_cells: [{{1, 1, 1}, 11}, {{1, 2, 1}, 11}]
    }

    assert {:overrides, [{0, 15}, {1, 0}, {2, 0}, {3, 19}]} =
             VoxelRegion.World.MovableGeometry.overrides(d, [{{1, 0, 0}, 15}], [{{1, 2, 1}, 19}])
  end
end
