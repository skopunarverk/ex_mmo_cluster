Code.require_file("../bench/workshop_design.exs", __DIR__)

defmodule VoxelRegion.WorkshopDesignTest do
  @moduledoc "只测试。真实预制件、物性和正式术式目录下的工作台输入。"
  use ExUnit.Case, async: true
  @moduletag :t0

  alias VoxelRegion.{Assembly, Damage, WorkshopDesign}
  alias VoxelRegion.Magic.{CouplingProgram, Program}

  @properties Path.expand(
                "fixtures/combustion/14e17c68527c0b54ef93faaef9a74f23e334a5b6128a48dea1282238d555b937.json",
                __DIR__
              )
  @one %{"revision" => 1, "cells" => [[0, 0, 0, 19]], "mounts" => []}

  setup_all do
    %{properties: Damage.load(@properties), catalog: CouplingProgram.catalog()}
  end

  defp compile(request, ctx), do: WorkshopDesign.compile(request, ctx.properties, ctx.catalog)

  test "玩家提交多层宏格与有序挂点，按密度算质量，术式交给正式目录建构", ctx do
    request = Jason.decode!(~S|{
      "revision": 7,
      "cells": [[14,0,15,19],[15,0,15,11],[14,1,15,25],[14,1,14,27]],
      "mounts": [[15,0,15,-1.125,0,2.25],[14,1,14,0,3.5,1]]
    }|)

    assert {:ok, design} = compile(request, ctx)
    assert %Assembly{mass_kg: mass} = design.assembly
    assert mass == 750 + 2650 + 670 + 450
    assert design.passenger == nil
    assert <<_::binary-size(32)>> = design.prefab_id
    assert [{{:macro, {15, 0, 15}}, a}, {{:macro, {14, 1, 14}}, b}] = design.mounts
    assert {:ok, %{unit: first, drive: drive}} = CouplingProgram.build(ctx.catalog, a, {7, 0})
    assert first == %{q_j_kg: -1.125, b_per_s: 0.0, radius_m: 2.25}
    assert drive.e_op_mj == 300_000_000

    assert {:ok, %{groups: [%{shape: [%{params: %{"size1_mm" => 500}}]}]}} =
             Program.decode_ir(a, ctx.catalog)

    assert {:ok, %{unit: second}} = CouplingProgram.build(ctx.catalog, b, {7, 1})
    assert second == %{q_j_kg: 0.0, b_per_s: 3.5, radius_m: 1.0}

    changed = %{"revision" => 8, "cells" => Enum.reverse(request["cells"]), "mounts" => []}
    assert {:ok, bare} = compile(changed, ctx)
    assert bare.prefab_id == design.prefab_id
    assert bare.mounts == []
    assert bare.assembly == design.assembly
  end

  test "乘员质量与质心由工作台决定，不改变预制件身份", ctx do
    assert {:ok, bare} = compile(@one, ctx)
    assert {:ok, loaded} = compile(Map.put(@one, "passenger", [0, 0, 0]), ctx)
    assert loaded.passenger == {0, 0, 0}
    assert loaded.prefab_id == bare.prefab_id
    assert loaded.assembly.mass_kg == 825

    assert [%{key: {:macro, _}}, %{key: {:load, 0}, mass_kg: 75, position_m: {0.5, 1.9, 0.5}}] =
             loaded.assembly.cells

    {x, y, z} = loaded.assembly.center_m
    assert x == 0.5 and z == 0.5
    assert_in_delta y, (750 * 0.5 + 75 * 1.9) / 825, 1.0e-12
  end

  test "乘员脚下必须有实体，顶面以上两格都要留空", ctx do
    assert {:error, :empty_passenger_cell} = compile(Map.put(@one, "passenger", [0, 1, 0]), ctx)
    base = [[0, 0, 19], [1, 0, 19], [1, 1, 19], [1, 2, 19]]

    for h <- [1, 2] do
      blocks = for [x, y, m] <- [[0, h, 19] | base], do: [x, y, 0, m]
      request = Map.merge(@one, %{"passenger" => [0, 0, 0], "cells" => blocks})
      assert {:error, :passenger_blocked} = compile(request, ctx)
    end
  end

  test "拒绝额外质量、非正或非整数版本和畸形字段", ctx do
    for bad <- [
          nil,
          [],
          %{},
          Map.delete(@one, "mounts"),
          Map.put(@one, "mass_kg", 1),
          %{@one | "cells" => "19"},
          %{@one | "mounts" => %{}}
        ] do
      assert {:error, :invalid_request} = compile(bad, ctx)
    end

    for rev <- [0, -1, 1.5, "1"] do
      assert {:error, :invalid_revision} = compile(%{@one | "revision" => rev}, ctx)
    end

    for pax <- [nil, [0, 0, 0, 75], [0, 0, -1], [0.0, 0, 0]] do
      assert {:error, :invalid_passenger} = compile(Map.put(@one, "passenger", pax), ctx)
    end
  end

  test "拒绝空件、重复格、越界坐标、越权材料和面不连通的建造", ctx do
    for {cells, reason} <- [
          {[], :empty_assembly},
          {[[0, 0, 0, 19], [0, 0, 0, 11]], :duplicate_cell},
          {[[0, 1, 0, 19]], :missing_base},
          {[[0, 0, 0, 27], [1, 1, 0, 19]], :disconnected},
          {[[0, 0, 0, 49]], :invalid_material},
          {[[0, 0, 0, 19, 1]], :invalid_cell},
          {[[0, -1, 0, 19]], :invalid_cell},
          {[[16, 0, 0, 19]], :invalid_cell},
          {[[0, 0, 15.0, 19]], :invalid_cell}
        ] do
      assert {:error, ^reason} = compile(%{@one | "cells" => cells}, ctx)
    end

    assert {:error, {:missing_density, 19}} = WorkshopDesign.compile(@one, nil, ctx.catalog)
  end

  test "挂点上限取目录配额，同格不能挂两次，挂点参数保留编译错误", ctx do
    cells = for x <- 0..6, do: [x, 0, 0, 19]
    mounts = for x <- 0..6, do: [x, 0, 0, 4, 9, 2]
    req = %{@one | "cells" => cells, "mounts" => mounts}
    assert {:error, :structure_quota} = compile(req, ctx)
    assert {:ok, %{mounts: six}} = compile(%{req | "mounts" => tl(mounts)}, ctx)
    assert length(six) == 6

    for {rows, reason} <- [
          {[[1, 0, 0, 4, 9, 2]], :empty_mount},
          {[[0, 0, 0, 4, 9, 2], [0, 0, 0, -4, 0, 3]], :duplicate_mount},
          {[[0, 0, 16, 4, 9, 2]], :invalid_mount},
          {[[0, 0, 0, 1, 1, 2, 1]], :invalid_mount},
          {[[0, 0, 0, 4, -1, 2]], {:invalid_parameter, :b_per_s}},
          {[[0, 0, 0, 0.0001, 9, 2]], {:invalid_parameter, :q_j_kg}},
          {[[0, 0, 0, 4, 9, 0]], {:invalid_parameter, :radius_m}}
        ] do
      assert {:error, ^reason} = compile(%{@one | "mounts" => rows}, ctx)
    end
  end

  test "挂点需要一个外露面，侧面开口也可安装", ctx do
    cells = [
      [1, 1, 1, 19],
      [0, 1, 1, 19],
      [2, 1, 1, 19],
      [1, 0, 1, 19],
      [1, 2, 1, 19],
      [1, 1, 0, 19]
    ]

    req = %{@one | "cells" => cells, "mounts" => [[1, 1, 1, 4, 9, 2]]}
    assert {:ok, _} = compile(req, ctx)
    assert {:error, :enclosed_mount} = compile(%{req | "cells" => [[1, 1, 2, 19] | cells]}, ctx)
  end
end
