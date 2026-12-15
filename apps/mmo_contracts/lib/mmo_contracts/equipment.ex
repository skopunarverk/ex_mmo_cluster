defmodule MmoContracts.Equipment do
  @moduledoc "角色装备纯派生契约。输入已由库存权威接纳，按冻结槽序输出。"
  alias MmoContracts.Items
  @slots ~w(main_hand off_hand head chest hands legs feet accessory)a
  @doc "按冻结编号排列的装备槽。"
  def slots, do: @slots
  @doc "从线编号取槽位。"
  def slot(id) when id in 1..8, do: Enum.at(@slots, id - 1)

  @doc "槽与固定材料按体积计质量，选材决定强度与隔热。"
  def derive_item_stats(cat, d, slots) do
    materials = Enum.map(slots, fn {_, id} -> cat.materials[id] end)

    insulation =
      if materials == [],
        do: 1.0,
        else:
          Enum.sum_by(materials, fn m ->
            min(
              1.0,
              Map.get(m, "heat_resistance_kelvin", 1600) / 1600 /
                (1 + Map.get(m, "thermal_conductivity", 0) / 500)
            )
          end) / length(materials)

    %{
      mass_kg: Items.mass_kg(cat, d, slots),
      power: Items.derive_stats(cat, d, slots).power,
      armor: d.armor_factor * Items.material_factor(cat, slots),
      insulation_clo: d.insulation_clo * insulation,
      thermal_shield: d.thermal_shield * insulation,
      coherence_bonus: d.coherence_bonus,
      energy_cap_bonus_j: d.energy_cap_bonus_j
    }
  end

  @doc "总甲为头、躯干、腿以 1:2:1 加权平均，免伤为 A/(100+A)。超过 25 kg 每千克减速 0.5 个百分点，最低 75%。"
  def derive_sheet(cat, loadout) do
    entries =
      for {slot, id} <- Enum.with_index(@slots, 1), {item, slots} <- [loadout[slot]] do
        d = cat.by_id[item]

        Map.merge(derive_item_stats(cat, d, slots), %{
          slot: id,
          item_id: item,
          slots_text: Items.encode_slots(slots),
          name: Items.display_name(cat, d, slots),
          holdable_id: d.holdable_id || "",
          category: Items.category_id(d.category)
        })
      end

    by_slot = Map.new(entries, &{slot(&1.slot), &1})
    armor = fn s -> get_in(by_slot, [s, :armor]) || 0.0 end
    h = armor.(:head)
    t = armor.(:chest) + armor.(:off_hand) * 0.5 + armor.(:hands) * 0.25
    l = armor.(:legs) + armor.(:feet) * 0.5
    a = (h + 2 * t + l) / 4
    main = by_slot[:main_hand]
    kind = if main, do: cat.by_id[main.item_id].category
    sum = fn key -> Enum.reduce(entries, 0.0, &(Map.fetch!(&1, key) + &2)) end
    m = sum.(:mass_kg)
    clo = sum.(:insulation_clo)
    heat = min(85.0, 100 * sum.(:thermal_shield))

    %{
      slots: entries,
      attack_power: if(kind in [:tool, :weapon], do: main.power, else: 0.0),
      mining_power: if(kind == :tool, do: main.power, else: 0.0),
      total_armor: a,
      damage_reduction_pct: a / (100 + a) * 100,
      head_armor: h,
      torso_armor: t,
      legs_armor: l,
      total_clo: clo,
      warmth_score: min(65535, round(clo * 10)),
      comfort_min_c: 20 - (1 + clo) * 8,
      heat_resist_pct: heat,
      total_mass_kg: m,
      move_speed_factor: max(0.75, 1.0 - max(0, m - 25) * 0.005),
      coherence_bonus: sum.(:coherence_bonus),
      energy_cap_bonus_j: Enum.sum_by(entries, & &1.energy_cap_bonus_j),
      clothing_m2_k_per_w: (1 + clo) * 0.155,
      contact_heat_factor: 1 - heat / 100,
      part_damage_scales: %{head: 100 / (100 + h), torso: 100 / (100 + t), legs: 100 / (100 + l)}
    }
  end

  @doc "空装中性面板，不依赖已加载的物品目录。"
  def empty_sheet, do: derive_sheet(%{by_id: %{}}, %{})

  @doc "跨 Scene 携带的生理与移动参数。"
  def mods(sheet),
    do:
      Map.take(sheet, [
        :clothing_m2_k_per_w,
        :contact_heat_factor,
        :part_damage_scales,
        :move_speed_factor,
        :coherence_bonus
      ])
end
