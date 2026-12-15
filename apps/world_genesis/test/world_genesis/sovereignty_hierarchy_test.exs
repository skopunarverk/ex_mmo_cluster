defmodule WorldGenesis.SovereigntyHierarchyTest do
  @moduledoc """
  只测试（Layer 2.1 纯解析，无 DB）：验证 `WorldGenesis.Manifest` 支持 Sekai 五级地理行政区划
  （`outpost` 聚落 → `territory` 领地 → `district` 管区 → `sector` 辖区 → `region` 大区），
  并显式拒绝非法层级名。
  """
  use ExUnit.Case, async: true

  @moduletag :t0

  alias WorldGenesis.Manifest

  @tag :tmp_dir
  test "单行切换五级行政区划均解析为对应分区且拒绝未知层级", %{tmp_dir: dir} do
    hierarchy = %{
      "schema_version" => 1,
      "unit_size_m" => 32,
      "atlas_id" => "sekai-five-level-test",
      "seed" => 42,
      "coordinate_frame" => "+x_east_+z_south",
      "level_order" => ~w(outpost territory district sector region),
      "levels" => %{
        "outpost" => [
          %{"zone_id" => 20_001, "name" => "青林聚落", "parent_zone_id" => 1001, "units" => [[-1, 0], [0, 0]]},
          %{"zone_id" => 20_002, "name" => "白溪聚落", "parent_zone_id" => 1001, "units" => [[1, 0]]}
        ],
        "territory" => [
          %{"zone_id" => 1001, "name" => "青林", "parent_zone_id" => 56_001, "units" => [[-1, 0], [0, 0], [1, 0]]}
        ],
        "district" => [
          %{"zone_id" => 56_001, "name" => "青林管区", "parent_zone_id" => 62_001, "units" => [[-1, 0], [0, 0], [1, 0]]}
        ],
        "sector" => [
          %{"zone_id" => 62_001, "name" => "青林辖区", "parent_zone_id" => 64_501, "units" => [[-1, 0], [0, 0], [1, 0]]}
        ],
        "region" => [
          %{"zone_id" => 64_501, "name" => "青林大区", "units" => [[-1, 0], [0, 0], [1, 0]]}
        ]
      }
    }

    File.write!(Path.join(dir, "sovereignty_hierarchy.json"), Jason.encode!(hierarchy))

    for {level, expected_ids} <- [
          {"outpost", [20_001, 20_002]},
          {"territory", [1001]},
          {"district", [56_001]},
          {"sector", [62_001]},
          {"region", [64_501]}
        ] do
      pack = %{
        world_pack: "five_level",
        sovereignty_hierarchies: [
          %{world_id: "main", file: "sovereignty_hierarchy.json", level: level}
        ]
      }

      assert {:ok, manifest} = Manifest.parse(pack, base_dir: dir)
      assert Enum.map(manifest.sovereignty_zones, & &1.zone_id) == expected_ids
      assert Enum.sum(Enum.map(manifest.sovereignty_zones, &length(&1.units))) == 3
    end

    bad_pack = %{
      world_pack: "five_level_bad",
      sovereignty_hierarchies: [
        %{world_id: "main", file: "sovereignty_hierarchy.json", level: "province"}
      ]
    }

    assert {:error, {:invalid_sovereignty_hierarchy, :level, "province"}} =
             Manifest.parse(bad_pack, base_dir: dir)
  end
end
