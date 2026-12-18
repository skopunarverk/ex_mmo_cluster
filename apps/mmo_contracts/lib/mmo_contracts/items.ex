defmodule MmoContracts.Items do
  @moduledoc """
  全局系统功能（玩法闭环 P2，遵循 `Voxim/Docs/Items.md` §2）：物品设计目录与堆叠键的唯一纯契约。

  - 无进程、无数据库、无外部依赖，供 `VoxelRegion`、`SceneServer`、`WorldServer`、`GateServer` 共用；
  - 物品堆叠键 = `{item_id, normalized_slots}`（同一设计与同一槽材料组合按整数数量堆叠，无个体状态）；
  - 物品威力与效率按槽材料真实物性动态派生，不存进物品实例，平衡调参时既有物品随之同步。
  """

  @type slot_selection :: {String.t(), pos_integer()}
  @type stack_key :: {pos_integer(), [slot_selection()]}

  @type slot_spec :: %{
          slot: String.t(),
          allowed_tag: String.t(),
          allowed_materials: [pos_integer()],
          units: pos_integer()
        }

  @type station_spec ::
          nil
          | %{
              core_materials: [pos_integer()],
              min_kelvin: float()
            }

  @type item_design :: %{
          item_id: pos_integer(),
          code: String.t(),
          name_template: String.t(),
          category: :tool | :weapon | :utility | :creative | :armor | :accessory | :consumable,
          consumable: map() | nil,
          equip_slot: atom(),
          armor_factor: float(),
          insulation_clo: float(),
          thermal_shield: float(),
          mass_kg: float() | nil,
          coherence_bonus: float(),
          energy_cap_bonus_j: non_neg_integer(),
          holdable_id: String.t() | nil,
          slots: [slot_spec()],
          fixed: [{pos_integer(), pos_integer()}],
          station: station_spec(),
          craft_s: float(),
          base_power: float(),
          prospect_radius_m: non_neg_integer()
        }

  @micro_units 4_096

  @default_raw_items [
    %{
      "item_id" => 1,
      "code" => "stone_pick",
      "display_name" => "{head}镐",
      "category" => "tool",
      "holdable_id" => nil,
      "slots" => [
        %{"slot" => "head", "allowed_tag" => "material.rock", "units" => 16 * @micro_units}
      ],
      "fixed" => [%{"material_id" => 19, "units" => 8 * @micro_units}],
      "station" => nil,
      "craft_s" => 2.0,
      "base_power" => 36.0,
      "prospect_radius_m" => 0
    },
    %{
      "item_id" => 2,
      "code" => "copper_pick",
      "display_name" => "{head}精锻镐",
      "category" => "tool",
      "holdable_id" => nil,
      "slots" => [
        %{"slot" => "head", "allowed_tag" => "material.metal", "units" => 16 * @micro_units}
      ],
      "fixed" => [%{"material_id" => 19, "units" => 8 * @micro_units}],
      "station" => %{"core_materials" => [24, 40], "min_kelvin" => 1_000.0},
      "craft_s" => 4.0,
      "base_power" => 55.0,
      "prospect_radius_m" => 0
    },
    %{
      "item_id" => 3,
      "code" => "prospecting_hammer",
      "display_name" => "{head}探矿锤",
      "category" => "utility",
      "holdable_id" => nil,
      "slots" => [
        %{"slot" => "head", "allowed_tag" => "material.metal", "units" => 8 * @micro_units}
      ],
      "fixed" => [
        %{"material_id" => 19, "units" => 8 * @micro_units},
        %{"material_id" => 11, "units" => 8 * @micro_units}
      ],
      "station" => %{"core_materials" => [24, 40], "min_kelvin" => 900.0},
      "craft_s" => 3.5,
      "base_power" => 28.0,
      "prospect_radius_m" => 12
    },
    %{
      "item_id" => 4,
      "code" => "copper_sword",
      "display_name" => "{blade}刃长剑",
      "category" => "weapon",
      "holdable_id" => "sword",
      "slots" => [
        %{"slot" => "blade", "allowed_tag" => "material.metal", "units" => 12 * @micro_units}
      ],
      "fixed" => [%{"material_id" => 19, "units" => 4 * @micro_units}],
      "station" => %{"core_materials" => [24, 40], "min_kelvin" => 1_000.0},
      "craft_s" => 4.5,
      "base_power" => 45.0,
      "prospect_radius_m" => 0
    },
    %{
      "item_id" => 5,
      "code" => "spell_codex_scroll",
      "display_name" => "空白法术抄本",
      "category" => "creative",
      "holdable_id" => nil,
      "slots" => [],
      "fixed" => [
        %{"material_id" => 19, "units" => 4 * @micro_units},
        %{"material_id" => 24, "units" => 2 * @micro_units}
      ],
      "station" => nil,
      "craft_s" => 2.0,
      "base_power" => 0.0,
      "prospect_radius_m" => 0
    },
    %{
      "item_id" => 6,
      "code" => "blueprint_deed",
      "display_name" => "蓝图授权契约卷",
      "category" => "creative",
      "holdable_id" => nil,
      "slots" => [],
      "fixed" => [
        %{"material_id" => 19, "units" => 4 * @micro_units},
        %{"material_id" => 11, "units" => 4 * @micro_units}
      ],
      "station" => nil,
      "craft_s" => 2.0,
      "base_power" => 0.0,
      "prospect_radius_m" => 0
    },
    %{
      "item_id" => 7,
      "code" => "wooden_buckler",
      "display_name" => "{frame}圆盾",
      "category" => "armor",
      "equip_slot" => "off_hand",
      "slots" => [%{"slot" => "frame", "allowed_tag" => "material.wood", "units" => 8192}],
      "fixed" => [%{"material_id" => 24, "units" => 32}],
      "craft_s" => 2.0,
      "base_power" => 0.0,
      "prospect_radius_m" => 0,
      "armor_factor" => 36.0,
      "insulation_clo" => 0.0,
      "thermal_shield" => 0.0
    },
    %{
      "item_id" => 8,
      "code" => "padded_hood",
      "display_name" => "{lining}兜帽",
      "category" => "armor",
      "equip_slot" => "head",
      "slots" => [%{"slot" => "lining", "allowed_tag" => "material.wood", "units" => 1024}],
      "fixed" => [%{"material_id" => 19, "units" => 64}],
      "craft_s" => 2.0,
      "base_power" => 0.0,
      "prospect_radius_m" => 0,
      "armor_factor" => 20.0,
      "insulation_clo" => 0.7,
      "thermal_shield" => 0.05
    },
    %{
      "item_id" => 9,
      "code" => "forged_cuirass",
      "display_name" => "{plate}胸甲",
      "category" => "armor",
      "equip_slot" => "chest",
      "slots" => [%{"slot" => "plate", "allowed_tag" => "material.metal", "units" => 4096}],
      "fixed" => [%{"material_id" => 19, "units" => 128}],
      "craft_s" => 2.0,
      "base_power" => 0.0,
      "prospect_radius_m" => 0,
      "armor_factor" => 85.0,
      "insulation_clo" => 0.2,
      "thermal_shield" => 0.12,
      "station" => %{"core_materials" => [24, 40], "min_kelvin" => 1000.0}
    },
    %{
      "item_id" => 10,
      "code" => "insulated_gloves",
      "display_name" => "{lining}隔热手套",
      "category" => "armor",
      "equip_slot" => "hands",
      "slots" => [%{"slot" => "lining", "allowed_tag" => "material.wood", "units" => 1024}],
      "fixed" => [%{"material_id" => 11, "units" => 32}],
      "craft_s" => 2.0,
      "base_power" => 0.0,
      "prospect_radius_m" => 0,
      "armor_factor" => 10.0,
      "insulation_clo" => 0.25,
      "thermal_shield" => 0.55
    },
    %{
      "item_id" => 11,
      "code" => "work_greaves",
      "display_name" => "{plate}护腿",
      "category" => "armor",
      "equip_slot" => "legs",
      "slots" => [%{"slot" => "plate", "allowed_tag" => "material.metal", "units" => 2048}],
      "fixed" => [%{"material_id" => 19, "units" => 64}],
      "craft_s" => 2.0,
      "base_power" => 0.0,
      "prospect_radius_m" => 0,
      "armor_factor" => 50.0,
      "insulation_clo" => 0.2,
      "thermal_shield" => 0.08
    },
    %{
      "item_id" => 12,
      "code" => "thermal_boots",
      "display_name" => "{sole}防寒靴",
      "category" => "armor",
      "equip_slot" => "feet",
      "slots" => [%{"slot" => "sole", "allowed_tag" => "material.wood", "units" => 3072}],
      "fixed" => [%{"material_id" => 11, "units" => 64}],
      "craft_s" => 2.0,
      "base_power" => 0.0,
      "prospect_radius_m" => 0,
      "armor_factor" => 18.0,
      "insulation_clo" => 0.6,
      "thermal_shield" => 0.18
    },
    %{
      "item_id" => 13,
      "code" => "focus_amulet",
      "display_name" => "{core}聚灵护符",
      "category" => "accessory",
      "equip_slot" => "accessory",
      "slots" => [%{"slot" => "core", "allowed_tag" => "material.rock", "units" => 128}],
      "fixed" => [%{"material_id" => 24, "units" => 16}],
      "craft_s" => 2.0,
      "base_power" => 0.0,
      "prospect_radius_m" => 0,
      "armor_factor" => 0.0,
      "insulation_clo" => 0.0,
      "thermal_shield" => 0.0,
      "coherence_bonus" => 0.15,
      "energy_cap_bonus_j" => 5000
    },
    %{
      "item_id" => 14,
      "code" => "herbal_salve",
      "display_name" => "草药促愈膏",
      "category" => "consumable",
      "slots" => [],
      "fixed" => [%{"material_id" => 36, "units" => 1024}, %{"material_id" => 21, "units" => 256}],
      "craft_s" => 1.0,
      "base_power" => 0.0,
      "prospect_radius_m" => 0,
      "consumable" => %{
        "effect_id" => "herbal_heal",
        "effect_name" => "草药促愈膏",
        "duration_s" => 180.0,
        "cooldown_s" => 30.0,
        "heal_rate_mult" => 2.0
      }
    },
    %{
      "item_id" => 15,
      "code" => "warm_broth",
      "display_name" => "暖身热汤",
      "category" => "consumable",
      "slots" => [],
      "fixed" => [
        %{"material_id" => 36, "units" => 4096},
        %{"material_id" => 21, "units" => 1024}
      ],
      "craft_s" => 1.0,
      "base_power" => 0.0,
      "prospect_radius_m" => 0,
      "consumable" => %{
        "effect_id" => "warm_broth",
        "effect_name" => "暖身热汤",
        "duration_s" => 300.0,
        "cooldown_s" => 15.0,
        "protein_g" => 18.0,
        "energy_j" => 1_200_000.0,
        "warmth_clo_bonus" => 1.2
      }
    },
    %{
      "item_id" => 16,
      "code" => "fireproof_balm",
      "display_name" => "耐火涂膏",
      "category" => "consumable",
      "slots" => [],
      "fixed" => [%{"material_id" => 11, "units" => 256}, %{"material_id" => 21, "units" => 128}],
      "craft_s" => 1.0,
      "base_power" => 0.0,
      "prospect_radius_m" => 0,
      "consumable" => %{
        "effect_id" => "fireproof_balm",
        "effect_name" => "耐火涂膏",
        "duration_s" => 180.0,
        "cooldown_s" => 30.0,
        "heat_resist_bonus_pct" => 25.0,
        "armor_bonus" => 15.0
      }
    },
    %{
      "item_id" => 17,
      "code" => "clarity_tonic",
      "display_name" => "宁神清露",
      "category" => "consumable",
      "slots" => [],
      "fixed" => [%{"material_id" => 37, "units" => 512}, %{"material_id" => 21, "units" => 256}],
      "craft_s" => 1.0,
      "base_power" => 0.0,
      "prospect_radius_m" => 0,
      "consumable" => %{
        "effect_id" => "clarity_tonic",
        "effect_name" => "宁神清露",
        "duration_s" => 240.0,
        "cooldown_s" => 20.0,
        "coherence_bonus" => 0.8,
        "clear_daze" => true
      }
    }
  ]

  @doc "初始十七件物品的 JSON 行，仅供作者生成发布数据和测试使用。"
  def default_raw_items, do: default_catalog()

  @doc "发布目录缺少 items 键时采用的默认设计行。"
  def default_catalog, do: @default_raw_items

  @doc "在属性加载边界编译设计和材料索引，非法行抛出包含字段的 ArgumentError。"
  def compile_catalog(rows, materials, tags, holdable_ids) do
    check!(is_list(rows), :items)

    allowed =
      for {id, row} <- materials, id != 0, tag <- row["tags"], reduce: %{} do
        acc -> Map.update(acc, tag, [id], &[id | &1])
      end
      |> Map.new(fn {tag, ids} -> {tag, Enum.sort(ids)} end)

    summary =
      Map.new(materials, fn {id, row} ->
        {id,
         Map.take(row, ~w(display_name density_kg_m3 heat_resistance_kelvin thermal_conductivity))}
      end)

    list =
      rows
      |> Enum.map(&design!(&1, summary, tags, holdable_ids, allowed))
      |> Enum.sort_by(& &1.item_id)

    # 只校验槽实际引用的物性，旧目录没有物品时不改变材料契约。
    slot_ids =
      for design <- list,
          spec <- design.slots,
          id <- spec.allowed_materials,
          into: MapSet.new(),
          do: id

    Enum.each(slot_ids, fn id ->
      m = summary[id]
      check!(text?(m["display_name"]), {id, :material_name})
      check!(is_nil(m["density_kg_m3"]) or positive?(m["density_kg_m3"]), {id, :density_kg_m3})
      conductivity = Map.get(m, "thermal_conductivity", 0)
      check!(is_number(conductivity) and conductivity >= 0, {id, :thermal_conductivity})
      check!(positive?(Map.get(m, "heat_resistance_kelvin", 1600)), {id, :heat_resistance_kelvin})
    end)

    # 线协议还约束替换后的名称，按各槽最长材料名检验。
    Enum.each(list, fn design ->
      longest =
        for spec <- design.slots do
          mat = Enum.max_by(spec.allowed_materials, &byte_size(summary[&1]["display_name"]))
          {spec.slot, mat}
        end

      check!(
        text?(display_name(%{materials: summary}, design, longest)),
        {design.item_id, :expanded_name}
      )
    end)

    # 每槽最多一件，按各槽最大值证明任何组合都能写入 u64。
    cap =
      list
      |> Enum.reject(&is_nil(&1.equip_slot))
      |> Enum.group_by(& &1.equip_slot, & &1.energy_cap_bonus_j)
      |> Enum.sum_by(fn {_, values} -> Enum.max(values) end)

    check!(cap <= 0xFFFFFFFFFFFFFFFF, :energy_cap_bonus_j)
    by_id = Map.new(list, &{&1.item_id, &1})
    check!(map_size(by_id) == length(list), :duplicate_item_id)
    check!(Enum.uniq_by(list, & &1.code) == list, :duplicate_code)
    cores = for %{station: %{core_materials: ids}} <- list, id <- ids, into: MapSet.new(), do: id
    %{list: list, by_id: by_id, materials: summary, station_core_materials: cores}
  end

  @kinds [:tool, :weapon, :utility, :creative, :armor, :accessory, :consumable]
  @categories Map.new(@kinds, &{Atom.to_string(&1), &1})
  @doc "物品类别冻结线编号。"
  def category_id(kind), do: Enum.find_index(@kinds, &(&1 == kind)) + 1

  defp stat!(row, key) do
    value = Map.get(row, key, 0.0)

    check!(
      is_number(value) and value >= 0 and
        value <= if(key == "thermal_shield", do: 0.95, else: 1.0e6),
      {row["item_id"], key}
    )

    value / 1
  end

  defp design!(row, materials, tags, holdable_ids, allowed) do
    check!(is_map(row), :item)
    id = row["item_id"]
    check!(id in 1..65535, :item_id)
    check!(text?(row["code"]), {id, :code})
    check!(text?(row["display_name"]), {id, :display_name})
    default = if id in 1..4 and row["category"] != "consumable", do: "main_hand"
    slot = Map.get(row, "equip_slot", default)
    equip = Enum.find(MmoContracts.Equipment.slots(), &(Atom.to_string(&1) == slot))
    check!(is_nil(slot) or not is_nil(equip), {id, :equip_slot})
    bonus = Map.get(row, "energy_cap_bonus_j", 0)
    check!(bonus in 0..0xFFFFFFFFFFFFFFFF, {id, :energy_cap_bonus_j})
    category = Map.get(@categories, row["category"])
    check!(category != nil, {id, :category})

    spec =
      if category == :consumable do
        check!(is_nil(equip), {id, :equip_slot})
        MmoContracts.Consumables.compile!(row["consumable"])
      else
        check!(is_nil(row["consumable"]), {id, :consumable})
        nil
      end

    hold = row["holdable_id"]

    check!(
      is_nil(hold) or (text?(hold) and MapSet.member?(holdable_ids, hold)),
      {id, :holdable_id}
    )

    check!(is_number(row["craft_s"]) and row["craft_s"] >= 0, {id, :craft_s})

    check!(
      is_number(row["base_power"]) and row["base_power"] >= 0 and row["base_power"] <= 1.0e6,
      {id, :base_power}
    )

    # 兼容已发布的 JSON 目录（含物品 3 探矿锤）。地脉透视不读取此值，
    # 待发布目录和双端读取器均迁移至无此字段的版本后移除。
    check!(row["prospect_radius_m"] in 0..64, {id, :prospect_radius_m})
    slots = slots!(row["slots"], id, tags, allowed)
    check!(is_list(row["fixed"]), {id, :fixed})

    fixed =
      Enum.map(row["fixed"], fn entry ->
        check!(
          is_map(entry) and material?(materials, entry["material_id"]) and
            units?(entry["units"]),
          {id, :fixed}
        )

        {entry["material_id"], entry["units"]}
      end)

    %{
      item_id: id,
      code: row["code"],
      name_template: row["display_name"],
      category: category,
      consumable: spec,
      equip_slot: equip,
      armor_factor: stat!(row, "armor_factor"),
      insulation_clo: stat!(row, "insulation_clo"),
      thermal_shield: stat!(row, "thermal_shield"),
      coherence_bonus: stat!(row, "coherence_bonus"),
      energy_cap_bonus_j: bonus,
      mass_kg: if(row["mass_kg"] != nil, do: stat!(row, "mass_kg")),
      holdable_id: hold,
      slots: slots,
      fixed: fixed,
      station: station!(row["station"], materials, id),
      craft_s: row["craft_s"],
      base_power: row["base_power"],
      prospect_radius_m: row["prospect_radius_m"]
    }
  end

  defp slots!(specs, id, tags, allowed) do
    check!(is_list(specs), {id, :slots})

    slots =
      Enum.map(specs, fn spec ->
        check!(is_map(spec), {id, :slot})
        key = spec["slot"]
        tag = spec["allowed_tag"]

        check!(
          is_binary(key) and key != "" and String.valid?(key) and
            not String.contains?(key, [",", "="]),
          {id, :slot}
        )

        check!(
          is_binary(tag) and MapSet.member?(tags, tag) and Map.has_key?(allowed, tag),
          {id, :allowed_tag}
        )

        check!(units?(spec["units"]), {id, :units})
        %{slot: key, allowed_tag: tag, allowed_materials: allowed[tag], units: spec["units"]}
      end)

    check!(Enum.uniq_by(slots, & &1.slot) == slots, {id, :duplicate_slot})

    check!(
      byte_size(encode_slots(Enum.map(slots, &{&1.slot, 65535}))) <= 128,
      {id, :slots_text}
    )

    slots
  end

  defp station!(nil, _, _), do: nil

  defp station!(row, materials, id) do
    check!(is_map(row) and positive?(row["min_kelvin"]), {id, :station})
    cores = row["core_materials"]

    check!(
      is_list(cores) and cores != [] and Enum.uniq(cores) == cores and
        Enum.all?(cores, &material?(materials, &1)),
      {id, :core_materials}
    )

    %{core_materials: cores, min_kelvin: row["min_kelvin"]}
  end

  @doc "编译分选工具允许的溜槽核心，缺省只允许徒手分选。"
  def sluice_core_materials!(tool, materials) do
    cores = Map.get(tool, "sluice_core_materials", [])

    check!(
      is_list(cores) and Enum.all?(cores, &(&1 > 0 and material?(materials, &1))),
      :sluice_core_materials
    )

    cores
  end

  defp material?(materials, id), do: is_integer(id) and id != 0 and Map.has_key?(materials, id)
  defp positive?(n), do: is_number(n) and n > 0
  defp units?(n), do: n in 1..0xFFFFFFFFFFFFFFFF
  defp text?(s), do: is_binary(s) and byte_size(s) in 1..64 and String.valid?(s)
  defp check!(true, _), do: :ok
  defp check!(false, field), do: raise(ArgumentError, "物品目录字段非法 #{inspect(field)}")

  @doc "按 item_id 查询物品设计。"
  def design(catalog, item_id) do
    case Map.fetch(catalog.by_id, item_id) do
      {:ok, d} -> {:ok, d}
      :error -> {:error, :unknown_item}
    end
  end

  @doc "接纳按设计顺序提供的字符串槽列表，返回设计和规范栈。"
  def stack(catalog, item_id, slots) do
    with {:ok, d} <- design(catalog, item_id) do
      if valid_slots?(d.slots, slots), do: {:ok, d, slots}, else: {:error, :invalid_item_slots}
    end
  end

  defp valid_slots?([], []), do: true

  defp valid_slots?([%{slot: key, allowed_materials: allowed} | specs], [{key, mat} | slots]),
    do: mat in allowed and valid_slots?(specs, slots)

  defp valid_slots?(_, _), do: false

  @doc "计算制造一件该选材物品所需的全部材料消耗（按 material_id 合并聚合）。"
  @spec craft_requirements(map(), pos_integer(), list()) ::
          {:ok,
           %{
             design: item_design(),
             slots: [slot_selection()],
             inputs: %{pos_integer() => pos_integer()}
           }}
          | {:error, :unknown_item | :invalid_item_slots}
  def craft_requirements(catalog, item_id, raw_slots) do
    with {:ok, d, slots} <- stack(catalog, item_id, raw_slots) do
      merged =
        Enum.reduce(ingredients(d, slots), %{}, fn {mat_id, units}, acc ->
          Map.update(acc, mat_id, units, &(&1 + units))
        end)

      {:ok, %{design: d, slots: slots, inputs: merged}}
    end
  end

  defp ingredients(d, slots) do
    d.fixed ++ Enum.zip_with(d.slots, slots, fn spec, {_, id} -> {id, spec.units} end)
  end

  @doc "旧目录允许缺少密度，只有实际装备且未声明成品质量时要求完整物性。"
  def mass_known?(cat, design, slots) do
    is_number(design.mass_kg) or
      Enum.all?(ingredients(design, slots), fn {id, _} ->
        positive?(cat.materials[id]["density_kg_m3"])
      end)
  end

  @doc "按制作原料体积计成品质量，设计可显式声明加工后质量。"
  def mass_kg(_cat, %{mass_kg: kg}, _) when is_number(kg), do: kg

  def mass_kg(cat, design, slots) do
    Enum.reduce(ingredients(design, slots), 0.0, fn {id, units}, kg ->
      kg + units / (@micro_units * 512) * Map.fetch!(cat.materials[id], "density_kg_m3")
    end)
  end

  @doc "直接从已接纳的设计和槽列表派生物性。"
  def derive_stats(catalog, design, slots) do
    mult = material_factor(catalog, slots)
    power = Float.round(design.base_power * mult, 2)
    mining = if design.category == :tool, do: Float.round(power / 30.0, 2), else: 1.0
    %{power: power, mining_multiplier: mining, prospect_radius_m: design.prospect_radius_m}
  end

  @doc "可选槽材料的平均强度系数，供威力与装备共用。"
  def material_factor(catalog, slots) do
    case slots do
      [] ->
        1.0

      _ ->
        Enum.sum_by(slots, fn {_, mat} -> material_multiplier(catalog.materials[mat]) end) /
          length(slots)
    end
  end

  @max_multiplier_heat_k 2_500.0

  # 石材基准归一化，压低密度对游戏平衡的影响；不可熔哨兵值（如玄武岩 1_000_000 K）封顶至物理上限，
  # 避免石镐反超金属精锻镐。旧目录没有密度时采用中性倍率。
  defp material_multiplier(%{"density_kg_m3" => density} = m) when is_number(density) do
    heat = min(Map.get(m, "heat_resistance_kelvin", 1600) * 1.0, @max_multiplier_heat_k)
    :math.sqrt(:math.sqrt(density / 2650)) * :math.sqrt(heat / 1600)
  end

  defp material_multiplier(_), do: 1.0

  @doc "直接从已接纳的设计和槽列表生成物品名。"
  def display_name(_, design, []), do: design.name_template

  def display_name(catalog, design, slots) do
    names =
      Map.new(slots, fn {slot, mat_id} ->
        {"{#{slot}}", catalog.materials[mat_id]["display_name"]}
      end)

    String.replace(design.name_template, Map.keys(names), &Map.fetch!(names, &1))
  end

  @doc "将规范槽位列表编码为紧凑线字符串（如 `\"head=24\"`，无槽返回 `\"\"`）。"
  @spec encode_slots([slot_selection()]) :: String.t()
  def encode_slots(slots) do
    Enum.map_join(slots, ",", fn {slot, mat_id} -> "#{slot}=#{mat_id}" end)
  end

  @doc "将线字符串解析为槽位列表（供 Hello 67 控制流入口使用，畸形字符串显式失败）。"
  @spec decode_slots(String.t()) :: {:ok, [slot_selection()]} | {:error, :invalid_item_slots}
  def decode_slots(""), do: {:ok, []}

  def decode_slots(text) when is_binary(text) and byte_size(text) <= 128 do
    text
    |> String.split(",", trim: false)
    |> Enum.reduce_while({:ok, []}, fn part, {:ok, acc} ->
      case String.split(part, "=", parts: 2) do
        [slot, mat_str] when byte_size(slot) > 0 and byte_size(mat_str) > 0 ->
          case Integer.parse(mat_str) do
            {mat_id, ""} when mat_id in 1..65535 -> {:cont, {:ok, [{slot, mat_id} | acc]}}
            _ -> {:halt, {:error, :invalid_item_slots}}
          end

        _ ->
          {:halt, {:error, :invalid_item_slots}}
      end
    end)
    |> case do
      {:ok, rev} -> {:ok, Enum.reverse(rev)}
      err -> err
    end
  end

  def decode_slots(_), do: {:error, :invalid_item_slots}
end
