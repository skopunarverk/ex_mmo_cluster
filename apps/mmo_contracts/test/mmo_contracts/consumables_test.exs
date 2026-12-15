defmodule MmoContracts.ConsumablesTest do
  use ExUnit.Case, async: true
  alias MmoContracts.{Consumables, Items}

  test "示范消耗品、同组刷新、上限及到期" do
    specs =
      for row <- Enum.drop(Items.default_catalog(), 13) do
        assert row["category"] == "consumable"

        assert Enum.all?(
                 row["fixed"],
                 &MmoContracts.VoxelMaterialCatalog.valid_id?(&1["material_id"])
               )

        Consumables.compile!(row["consumable"])
      end

    assert [salve, broth, balm, tonic] = specs
    assert Enum.map(specs, & &1.duration_s) == [180.0, 300.0, 180.0, 240.0]
    assert Items.category_id(:consumable) == 7
    active = Enum.reduce(specs, %{}, &Consumables.apply_buff(&2, &1))

    active =
      Consumables.tick(active, 10.0) |> Consumables.apply_buff(%{salve | heal_rate_mult: 3.0})

    assert active[salve.effect_id].remaining_s == 180.0

    combined =
      Consumables.combine(
        %{
          contact_heat_factor: 0.25,
          clothing_m2_k_per_w: 0.155,
          part_damage_scales: %{head: 0.5},
          coherence_bonus: 0.0
        },
        active
      )

    assert combined.contact_heat_factor == 0.15
    assert_in_delta combined.part_damage_scales.head, 100 / 205, 1.0e-9

    assert %{
             total_heal_rate_mult: 3.0,
             total_warmth_clo_bonus: 1.2,
             total_heat_resist_bonus_pct: 25.0,
             total_armor_bonus: 15.0,
             total_coherence_bonus: 0.8
           } = Consumables.summarize(active)

    assert Map.keys(Consumables.tick(active, 230.0)) == [broth.effect_id]
    assert Consumables.apply_buff(%{}, %{tonic | duration_s: 0.0}) == %{}

    full =
      Enum.reduce(1..16, %{}, fn i, acc ->
        Consumables.apply_buff(acc, %{
          balm
          | effect_id: "f#{i}",
            warmth_clo_bonus: 1.0,
            coherence_bonus: 1.0
        })
      end)

    assert {:error, :too_many_effects} = Consumables.apply_buff(full, broth)

    assert %{
             total_warmth_clo_bonus: 6.0,
             total_armor_bonus: 120.0,
             total_heat_resist_bonus_pct: 50.0,
             total_coherence_bonus: 4.0
           } = Consumables.summarize(full)
  end

  test "非法消耗品、错类和可装备消耗品在目录边界拒绝" do
    row = Enum.at(Items.default_catalog(), 13)
    mats = Map.new(row["fixed"], &{&1["material_id"], %{"tags" => []}})

    for bad <- [
          put_in(row, ["consumable", "protein_g"], 1.0),
          put_in(row, ["consumable", "effect_name"], "药\uFFFE"),
          put_in(row, ["consumable", "effect_name"], "药\uFFFF"),
          Map.delete(row, "consumable"),
          Map.put(row, "equip_slot", "head"),
          Map.put(row, "category", "tool"),
          put_in(row, ["consumable", "effect_id"], "bad!"),
          put_in(row, ["consumable", "cooldown_s"], 601),
          put_in(row, ["consumable", "clear_daze"], 1)
        ] do
      assert_raise ArgumentError, fn ->
        Items.compile_catalog([bad], mats, MapSet.new(), MapSet.new())
      end
    end
  end
end
