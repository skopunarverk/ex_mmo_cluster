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
          category: :tool | :weapon | :utility | :creative,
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
    }
  ]

  @doc "初始六件物品的 JSON 行，仅供作者生成发布数据和测试使用。"
  def default_raw_items, do: @default_raw_items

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
        {id, Map.take(row, ~w(display_name density_kg_m3 heat_resistance_kelvin))}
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

    by_id = Map.new(list, &{&1.item_id, &1})
    check!(map_size(by_id) == length(list), :duplicate_item_id)
    check!(Enum.uniq_by(list, & &1.code) == list, :duplicate_code)
    cores = for %{station: %{core_materials: ids}} <- list, id <- ids, into: MapSet.new(), do: id
    %{list: list, by_id: by_id, materials: summary, station_core_materials: cores}
  end

  @categories Map.new([:tool, :weapon, :utility, :creative], &{Atom.to_string(&1), &1})
  defp design!(row, materials, tags, holdable_ids, allowed) do
    check!(is_map(row), :item)
    id = row["item_id"]
    check!(id in 1..65535, :item_id)
    check!(text?(row["code"]), {id, :code})
    check!(text?(row["display_name"]), {id, :display_name})
    category = Map.get(@categories, row["category"])
    check!(category != nil, {id, :category})
    hold = row["holdable_id"]

    check!(
      is_nil(hold) or (is_binary(hold) and MapSet.member?(holdable_ids, hold)),
      {id, :holdable_id}
    )

    check!(is_number(row["craft_s"]) and row["craft_s"] >= 0, {id, :craft_s})
    check!(is_number(row["base_power"]) and row["base_power"] >= 0, {id, :base_power})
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

  @doc "返回目录中首个可探矿设计，无则返回 nil。"
  def prospect_design(catalog), do: Enum.find(catalog.list, &(&1.prospect_radius_m > 0))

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
      slot_inputs =
        Enum.zip(d.slots, slots)
        |> Enum.map(fn {%{units: units}, {_slot_name, mat_id}} -> {mat_id, units} end)

      merged =
        Enum.reduce(d.fixed ++ slot_inputs, %{}, fn {mat_id, units}, acc ->
          Map.update(acc, mat_id, units, &(&1 + units))
        end)

      {:ok, %{design: d, slots: slots, inputs: merged}}
    end
  end

  @doc "直接从已接纳的设计和槽列表派生物性。"
  def derive_stats(catalog, design, slots) do
    mult =
      case slots do
        [] ->
          1.0

        _ ->
          Enum.sum_by(slots, fn {_, mat} -> material_multiplier(catalog.materials[mat]) end) /
            length(slots)
      end

    power = Float.round(design.base_power * mult, 2)
    mining = if design.category == :tool, do: Float.round(power / 30.0, 2), else: 1.0
    %{power: power, mining_multiplier: mining, prospect_radius_m: design.prospect_radius_m}
  end

  # 石材基准归一化，压低密度对游戏平衡的影响。旧目录没有密度时采用中性倍率。
  defp material_multiplier(%{"density_kg_m3" => density} = m) when is_number(density) do
    :math.sqrt(:math.sqrt(density / 2650)) *
      :math.sqrt(Map.get(m, "heat_resistance_kelvin", 1600) / 1600)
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
