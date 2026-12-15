defmodule MmoContracts.EquipmentTest do
  use ExUnit.Case, async: true
  alias MmoContracts.{Items, Equipment}

  test "真实发布材料、八槽、曲线与空装" do
    data =
      Path.wildcard(
        Path.expand(
          "../../../../../Voxim/Content/Voxel/Properties/Playable/Published/d895178a*.json",
          __DIR__
        )
      )
      |> List.first()
      |> File.read!()
      |> Jason.decode!()

    cat =
      Items.compile_catalog(
        Items.default_raw_items(),
        Map.new(data["materials"], &{&1["material_id"], &1}),
        MapSet.new(data["tags"], & &1["id"]),
        MapSet.new(["sword"])
      )

    assert length(cat.list) == 13

    for design <- cat.list, spec <- design.slots, id <- spec.allowed_materials do
      assert MmoContracts.VoxelMaterialCatalog.valid_id?(id)
    end

    pick = Equipment.derive_item_stats(cat, cat.by_id[1], [{"head", 11}])
    assert pick.mass_kg == (16 * 2650 + 8 * 750) / 512

    assert Equipment.derive_sheet(cat, %{accessory: {13, [{"core", 11}]}}).energy_cap_bonus_j ==
             5000

    assert Enum.map(1..8, &Equipment.slot/1) ==
             ~w(main_hand off_hand head chest hands legs feet accessory)a

    assert %{
             clothing_m2_k_per_w: 0.155,
             contact_heat_factor: 1.0,
             move_speed_factor: 1.0,
             comfort_min_c: 12.0,
             mining_power: +0.0
           } = Equipment.derive_sheet(cat, %{})

    sheet =
      Equipment.derive_sheet(cat, %{
        chest: {9, [{"plate", 24}]},
        head: {8, [{"lining", 19}]},
        hands: {10, [{"lining", 19}]}
      })

    [hood, chest, gloves] = sheet.slots
    assert chest.armor > hood.armor
    assert gloves.thermal_shield > chest.thermal_shield
    assert_in_delta sheet.total_armor, hood.armor / 4 + chest.armor / 2 + gloves.armor / 8, 1.0e-8
    assert_in_delta sheet.damage_reduction_pct, 100 - 10000 / (100 + sheet.total_armor), 1.0e-8

    for {mass, speed} <- [{25.0, 1.0}, {45.0, 0.9}, {90.0, 0.75}] do
      c = put_in(cat, [:by_id, 1, :mass_kg], mass)

      assert %{move_speed_factor: ^speed} =
               Equipment.derive_sheet(c, %{main_hand: {1, [{"head", 11}]}})
    end
  end
end
