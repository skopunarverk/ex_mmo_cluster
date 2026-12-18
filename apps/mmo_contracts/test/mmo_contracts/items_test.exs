defmodule MmoContracts.ItemsTest do
  use ExUnit.Case, async: true

  alias MmoContracts.Items

  test "零时长设计直接提交，负时长拒绝" do
    [row | _] = Items.default_raw_items()
    assert [%{craft_s: +0.0}] = compile([%{row | "craft_s" => 0.0}]).list
    assert_raise ArgumentError, fn -> compile([%{row | "craft_s" => -1.0}]) end
  end

  test "溜槽材料缺省为空，只接受目录中的正整数" do
    assert Items.sluice_core_materials!(%{}, %{}) == []

    for ids <- [[0], [49], [-1], "49"] do
      assert_raise ArgumentError, fn ->
        Items.sluice_core_materials!(%{"sluice_core_materials" => ids}, %{})
      end
    end
  end

  test "物品目录与槽材料校验、派生威力与显示名" do
    catalog = compile(Items.default_raw_items())
    assert length(catalog.list) == 17
    assert {:error, :invalid_item_slots} = Items.stack(catalog, 1, %{"head" => 12})
    assert {:ok, %{prospect_radius_m: 12}} = Items.design(catalog, 3)
    assert {:ok, sword, [{"blade", 24}]} = Items.stack(catalog, 4, [{"blade", 24}])
    assert {:error, :invalid_item_slots} = Items.stack(catalog, 4, [{"blade", 11}])
    assert {:error, :invalid_item_slots} = Items.stack(catalog, 4, [])
    assert {:error, :unknown_item} = Items.stack(catalog, 999, [])

    {:ok, stone} = Items.design(catalog, 1)
    {:ok, pick} = Items.design(catalog, 2)
    {:ok, book} = Items.design(catalog, 5)
    assert Items.display_name(catalog, stone, [{"head", 12}]) == "花岗岩镐"
    assert Items.display_name(catalog, sword, [{"blade", 24}]) == "铜刃长剑"
    assert Items.display_name(catalog, sword, [{"blade", 40}]) == "电阻合金刃长剑"
    assert Items.display_name(catalog, book, []) == "空白法术抄本"

    copper_pick = Items.derive_stats(catalog, pick, [{"head", 24}])
    alloy_pick = Items.derive_stats(catalog, pick, [{"head", 40}])
    assert alloy_pick.power > copper_pick.power
    assert copper_pick.mining_multiplier > 1.5

    assert {:ok, req} = Items.craft_requirements(catalog, 3, [{"head", 24}])
    assert req.design.station.core_materials == [24, 40]
    assert req.inputs[24] == 8 * 4_096
    assert req.inputs[19] == 8 * 4_096
    assert req.inputs[11] == 8 * 4_096
  end

  @materials %{
    21 => %{"tags" => []},
    36 => %{"tags" => []},
    37 => %{"tags" => []},
    11 => %{"tags" => ["material.rock"], "display_name" => "石"},
    12 => %{"tags" => ["material.rock"], "display_name" => "花岗岩"},
    19 => %{"tags" => ["material.wood"], "display_name" => "木"},
    24 => %{
      "tags" => ["material.metal"],
      "display_name" => "铜",
      "density_kg_m3" => 8960,
      "heat_resistance_kelvin" => 1800
    },
    40 => %{
      "tags" => ["material.metal"],
      "display_name" => "电阻合金",
      "density_kg_m3" => 8400,
      "heat_resistance_kelvin" => 1900
    }
  }

  defp compile(rows, materials \\ @materials) do
    Items.compile_catalog(
      rows,
      materials,
      MapSet.new(~w(material.rock material.metal material.wood unused)),
      MapSet.new(["sword"])
    )
  end

  test "超长手持标识与不可计算的数值在加载时拒绝" do
    row = hd(Items.default_raw_items())

    for key <- ~w(armor_factor insulation_clo mass_kg coherence_bonus) do
      assert_raise ArgumentError, fn -> compile([Map.put(row, key, 1.0e308)]) end
    end

    id = String.duplicate("铜", 22)

    assert_raise ArgumentError, fn ->
      Items.compile_catalog(
        [Map.put(row, "holdable_id", id)],
        @materials,
        MapSet.new(["material.rock"]),
        MapSet.new([id])
      )
    end
  end

  test "新增设计与物性调整只依赖加载数据" do
    row = %{hd(Items.default_raw_items()) | "item_id" => 101}
    a = compile([row])

    b =
      compile(
        [row],
        Map.put(@materials, 11, %{
          "tags" => ["material.rock"],
          "display_name" => "新岩",
          "density_kg_m3" => 5300,
          "heat_resistance_kelvin" => 1800
        })
      )

    assert {:ok, d} = Items.design(a, 101)
    slots = [{"head", 11}]
    assert Items.derive_stats(a, d, slots).power == 36.0
    assert Items.derive_stats(b, d, slots).power > 36.0
    assert Items.display_name(b, d, slots) == "新岩镐"
  end

  test "不可熔哨兵耐热值（玄武岩 1_000_000 K）封顶，石镐威力不会反超铜精锻镐" do
    mats =
      Map.put(@materials, 13, %{
        "tags" => ["material.rock"],
        "display_name" => "玄武岩",
        "density_kg_m3" => 2900,
        "heat_resistance_kelvin" => 1_000_000
      })

    catalog = compile(Items.default_raw_items(), mats)
    {:ok, stone_pick} = Items.design(catalog, 1)
    {:ok, copper_pick} = Items.design(catalog, 2)
    basalt = Items.derive_stats(catalog, stone_pick, [{"head", 13}])
    copper = Items.derive_stats(catalog, copper_pick, [{"head", 24}])
    assert_in_delta basalt.power, 46.02, 0.05
    assert basalt.power > 36.0
    assert basalt.power < copper.power
  end

  test "拒绝重复身份、不可选槽、非法引用及不可编码槽" do
    row = hd(Items.default_raw_items())
    slot = hd(row["slots"])

    for rows <- [
          [row, row],
          [row, %{row | "item_id" => 2}],
          [%{row | "fixed" => [%{"material_id" => 0, "units" => 1}]}],
          [%{row | "holdable_id" => "missing"}],
          [%{row | "station" => %{"core_materials" => [24, 24], "min_kelvin" => 1}}],
          [%{row | "slots" => [slot, slot]}],
          [%{row | "slots" => [%{slot | "allowed_tag" => "unknown"}]}],
          [%{row | "slots" => [%{slot | "allowed_tag" => "unused"}]}],
          [%{row | "slots" => [%{slot | "slot" => String.duplicate("a", 123)}]}]
        ] do
      assert_raise ArgumentError, fn -> compile(rows) end
    end
  end
end
