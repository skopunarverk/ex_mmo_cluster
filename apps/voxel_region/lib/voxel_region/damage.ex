defmodule VoxelRegion.Damage do
  @moduledoc "B1 immutable property lookup and exact canonical micro-grid ray traversal."

  @micro VoxelRegion.Spatial.micro_resolution()
  @crossing_tolerance 1.0e-10

  @doc "加载并编译属性目录，保留发布原文及其摘要。"
  def load(path) do
    bytes = File.read!(path)
    data = Jason.decode!(bytes)
    true = data["schema_version"] in [1, 2]

    specification =
      if data["schema_version"] == 2 do
        a = Map.fetch!(data, "attachments")
        units = Map.fetch!(a, "material_units_per_micro")
        true = is_integer(units) and units > 0 and units * @micro * @micro * @micro <= 0xFFFFFFFF

        true =
          Enum.all?(
            ~w(face_thickness_m line_section_m2 line_display_width_m),
            &(is_number(a[&1]) and a[&1] > 0)
          )

        face = units * a["face_thickness_m"] * @micro
        edge = units * a["line_section_m2"] * @micro * @micro

        true =
          Enum.all?(
            [face, edge],
            &(&1 >= 1 and &1 == round(&1) and &1 * @micro * @micro <= 0xFFFFFFFF)
          )

        Map.merge(a, %{"face_units" => round(face), "edge_units" => round(edge)})
      end

    materials = Map.new(data["materials"], &{&1["material_id"], &1})
    tools =
      Map.new(data["tools"], fn
        %{"action" => "ore.sort", "tool_id" => id} = tool ->
          cores = MmoContracts.Items.sluice_core_materials!(tool, materials)
          {id, Map.put(tool, "sluice_core_materials", cores)}

        tool ->
          {tool["tool_id"], tool}
      end)
    tags = MapSet.new(data["tags"], & &1["id"])
    true = MapSet.member?(tags, "damage")

    true =
      map_size(materials) == length(data["materials"]) and
        map_size(tools) == length(data["tools"])

    true = Enum.all?(0..23, &Map.has_key?(materials, &1))

    true =
      Enum.all?(materials, fn {id, m} ->
        is_number(m["max_hp_per_macro"]) and (id == 0 or m["max_hp_per_macro"] > 0) and
          is_number(m["defense"]) and m["defense"] >= 0 and
          Enum.all?(m["tags"], &MapSet.member?(tags, &1)) and
          Enum.any?(m["responses"], &(&1["action"] == "damage")) and
          length(Enum.uniq_by(m["responses"], & &1["action"])) == length(m["responses"]) and
          Enum.all?(m["responses"], fn r ->
            MapSet.member?(tags, r["action"]) and
              is_number(r["multiplier"]) and r["multiplier"] >= 0
          end)
      end)

    # 可选：掉落表（销毁时按概率发放，取代整格回收）与放置用量（薄片类材料一格不足一整格量子）。
    true =
      Enum.all?(materials, fn {_, m} ->
        (is_nil(m["place_units"]) or (is_integer(m["place_units"]) and m["place_units"] > 0)) and
          Enum.all?(m["drops"] || [], fn d ->
            Map.has_key?(materials, d["material_id"]) and d["material_id"] != 0 and
              is_integer(d["units"]) and d["units"] > 0 and
              is_number(d["probability"]) and d["probability"] > 0 and d["probability"] <= 1
          end)
      end)

    # 身体闭环 H1 可食轴：food = {protein_g, energy_j}，每株（一株 = place_units）的蛋白质 g 与 Atwater 可代谢能 J
    # （USDA 生重营养，能量含蛋白部分），均非负；只在有 place_units 的材料上。进食裁决见 World 生产意图 action 5。
    true =
      Enum.all?(materials, fn {_, m} ->
        food = m["food"]

        food == nil or
          (is_map(food) and is_integer(m["place_units"]) and is_number(food["protein_g"]) and
             food["protein_g"] >= 0 and is_number(food["energy_j"]) and food["energy_j"] >= 0)
      end)

    # 徒手分选 ore.sort 不对准目标：没有威力、射程与频率（放置、附件按射程取工具时回 invalid_tool）。
    true =
      Enum.all?(tools, fn {id, t} ->
        id in 1..65535 and MapSet.member?(tags, t["action"]) and
          (t["action"] == "ore.sort" or
             (t["power"] > 0 and t["range_macro"] > 0 and t["interval_seconds"] > 0)) and
          (t["action"] in ~w(heat circuit.install circuit.toggle circuit.feed damage liquid.scoop liquid.pour phase.heat phase.cool protection.claim beacon.use ore.sort magic.ore_sense) or
             String.starts_with?(t["action"], "damage.") or
             String.starts_with?(t["action"], "combustion."))
      end)

    true =
      Enum.all?(tools, fn {_, t} ->
        t["action"] != "heat" or
          (Map.has_key?(materials, t["fuel_material_id"]) and t["fuel_material_id"] != 0 and
             is_integer(t["fuel_units"]) and t["fuel_units"] > 0 and
             is_number(t["heat_energy_j"]) and t["heat_energy_j"] > 0 and
             is_number(t["heat_power_w"]) and t["heat_power_w"] > 0)
      end)

    true = Enum.all?(tools, fn {_, tool} ->
      case tool["body_impact"] do
        nil ->
          true

        %{"energy_j" => e, "impulse_ns" => j, "contact_kind" => kind} ->
          String.starts_with?(tool["action"], "damage") and
            is_number(e) and e > 0 and
            is_number(j) and j >= 0 and
            kind in ["blunt", "sharp"]

        # 迁移期可见兼容（AGENTS §2-9、动量切片 1c）：仅允许加载既有只读历史目录快照（如 249f2442 / 79b3c5d7）
        # 以支持 ParameterEvolution 在线升级至新格式目录；运行时 ToolAction 会显式拒绝旧格式（:unsupported_body_tool），
        # 不保留第二套伤口结算逻辑。退出条件：全部现网世界升至新目录并归档历史快照夹具后删除该分支。
        %{"depth" => d, "protein_g" => p, "heal_s" => s} ->
          String.starts_with?(tool["action"], "damage") and is_number(d) and d > 0 and d < 1 and
            is_number(p) and p > 0 and is_number(s) and s > 0

        _ ->
          false
      end
    end)

    # 非 precise 即战斗招式（object 单体段、direction 范围段）：同一判定球与出招朝向上限 aim_max_deg（客户端转身与服务端复核共用）。
    true = Enum.all?(tools, fn {_, tool} ->
      mode = Map.get(tool, "target_mode", "precise")
      mode in ["precise", "object", "direction"] and
        (mode == "precise" or is_map(tool["body_impact"])) and
        (mode == "precise" or
          (String.starts_with?(tool["action"], "damage") and
            is_number(tool["area_radius_m"]) and tool["area_radius_m"] > 0 and
            is_number(tool["area_offset_m"]) and tool["area_offset_m"] >= tool["area_radius_m"] and
            tool["area_offset_m"] + tool["area_radius_m"] <= tool["range_macro"] and
            is_number(tool["aim_max_deg"]) and tool["aim_max_deg"] > 0 and tool["aim_max_deg"] <= 180))
    end)

    # B1 已发布目录没有热字段；带热模型的材料必须完整提供有量纲参数。
    true =
      Enum.all?(materials, fn {_, m} ->
        not Map.has_key?(m, "electrical_conductivity") or
          (is_number(m["electrical_conductivity"]) and m["electrical_conductivity"] >= 0 and
             is_number(m["heat_capacity_per_macro"]) and m["heat_capacity_per_macro"] > 0)
      end)

    true =
      Enum.all?(tools, fn {_, t} ->
        case t["action"] do
          # R8-04 增量 3 起电路里没有设备（电源、补能、加热器投料都已退役）；历史目录里的这些工具仍按原格式校验加载，
          # 其动作只被拒绝（:retired_tool），发布新目录时按 retired_tools 迁移。
          "circuit.install" ->
            t["circuit_kind"] in 1..5 and is_number(t["circuit_resistance_ohm"]) and
              t["circuit_resistance_ohm"] > 0 and
              is_number(t["circuit_voltage_v"]) and t["circuit_voltage_v"] >= 0 and
              (t["circuit_kind"] != 1 or t["circuit_voltage_v"] > 0) and
              is_number(t["circuit_light_fraction"]) and t["circuit_light_fraction"] >= 0 and
              t["circuit_light_fraction"] <= 1 and
              (t["circuit_kind"] == 3 or t["circuit_light_fraction"] == 0) and
              (t["circuit_kind"] != 5 or
                (is_number(t["circuit_cooling_cop"]) and t["circuit_cooling_cop"] > 0 and
                 is_number(t["circuit_min_kelvin"]) and t["circuit_min_kelvin"] > 0))

          "circuit.feed" ->
            Map.has_key?(materials, t["fuel_material_id"]) and t["fuel_material_id"] != 0 and
              is_integer(t["fuel_units"]) and t["fuel_units"] > 0 and
              is_number(t["circuit_energy_j"]) and t["circuit_energy_j"] > 0

          action when action in ["liquid.scoop", "liquid.pour"] ->
            is_integer(t["liquid_transfer_units"]) and t["liquid_transfer_units"] > 0 and
              t["liquid_transfer_units"] <= (if specification, do: specification["material_units_per_micro"], else: 1) * @micro * @micro * @micro

          action when action in ["combustion.ignite", "phase.heat"] ->
            Map.has_key?(materials, t["fuel_material_id"]) and t["fuel_material_id"] != 0 and
              is_integer(t["fuel_units"]) and t["fuel_units"] > 0 and
              is_number(t["heat_energy_j"]) and t["heat_energy_j"] > 0

          # 受保护区域认领（玩家适配）：每角色区域数与单区面积上限是已发布参数。
          "protection.claim" ->
            is_integer(t["region_max_count"]) and t["region_max_count"] > 0 and
              is_integer(t["region_max_area_m2"]) and t["region_max_area_m2"] > 0

          # 传送信标（Voxim Docs/Gameplay/Beacon.md）：可达距离 m 与读条 = 基础 s + 每 km s，都是已发布参数。
          "beacon.use" ->
            is_number(t["reach_m"]) and t["reach_m"] > 0 and
              is_number(t["windup_base_s"]) and t["windup_base_s"] > 0 and
              is_number(t["windup_per_km_s"]) and t["windup_per_km_s"] >= 0

          # 徒手分选（Voxim Docs/Items.md §3.2）：读条秒数是已发布参数；不对准目标，没有距离。
          "ore.sort" ->
            is_number(t["windup_base_s"]) and t["windup_base_s"] > 0

          action when action in ["combustion.extinguish", "phase.cool"] ->
            Map.has_key?(materials, t["fuel_material_id"]) and t["fuel_material_id"] != 0 and
              is_integer(t["fuel_units"]) and t["fuel_units"] > 0 and
              is_number(t["cooling_energy_j"]) and t["cooling_energy_j"] > 0

          _ ->
            true
        end
      end)

    true =
      Enum.all?(materials, fn {_, m} ->
        fields = ~w(heat_capacity_per_macro thermal_conductivity heat_resistance_kelvin)

        not Enum.any?(fields, &Map.has_key?(m, &1)) or
          (Enum.all?(fields, &is_number(m[&1])) and m["heat_capacity_per_macro"] > 0 and
             m["thermal_conductivity"] >= 0 and m["heat_resistance_kelvin"] > 0)
      end)

    true =
      Enum.all?(materials, fn {_, m} ->
        Enum.all?(~w(ignition_kelvin fuel_energy_per_macro_j burn_power_per_macro_w), fn key ->
          not Map.has_key?(m, key) or (is_number(m[key]) and m[key] >= 0)
        end)
      end)

    for {id, m} <- materials, Map.has_key?(m, "phase_peer_material_id") do
      true = VoxelRegion.Phase.valid_pair?(id, m["phase_peer_material_id"])
      peer = Map.fetch!(materials,m["phase_peer_material_id"])
      true = peer["phase_peer_material_id"] == if(id==4,do: 20,else: id)
      for key <- ~w(phase_transition_kelvin latent_heat_per_macro_j) do
        true = is_number(m[key]) and m[key] > 0 and m[key] == peer[key]
      end
      true = is_number(m["heat_capacity_per_macro"]) and m["heat_capacity_per_macro"] > 0
    end

    # R8 单向转化：产物、温度、反应热三个字段必填；源与产物都带热模型且不是相态材料。
    # 还原剂两项成组（可一起省略，R8-08 Sand→Glass），出现时还原剂可燃（剩余量即剩余燃料比例）。
    for {id, m} <- materials,
        Enum.any?(Map.keys(m), &String.starts_with?(&1, "transform_")) do
      product = Map.fetch!(materials, m["transform_material_id"])
      true = m["transform_material_id"] not in [0, id]
      true = Enum.all?([m, product], &(is_number(&1["heat_capacity_per_macro"]) and not VoxelRegion.Phase.enabled?(&1)))
      true = is_number(m["transform_kelvin"]) and m["transform_kelvin"] > 0
      true = is_number(m["transform_heat_per_macro_j"]) and m["transform_heat_per_macro_j"] >= 0

      if VoxelRegion.Transform.reductant?(m) or Map.has_key?(m, "transform_reductant_units_per_unit") do
        true = VoxelRegion.Combustion.combustible?(Map.fetch!(materials, m["transform_reductant_material_id"]))
        true = is_number(m["transform_reductant_units_per_unit"]) and m["transform_reductant_units_per_unit"] > 0
      end
    end

    # R8-04 电阻发光轴：λ（I²R 中成为光的份额）∈ [0, 1]，只能在导体上。
    true =
      Enum.all?(materials, fn {_, m} ->
        not Map.has_key?(m, "luminous_fraction") or
          (is_number(m["luminous_fraction"]) and m["luminous_fraction"] >= 0 and
             m["luminous_fraction"] <= 1 and Map.get(m, "electrical_conductivity", 0) > 0)
      end)

    # 传送信标：beacon_anchor 标出锚心石（只作信标，信标核心须是它）；出现时只能为 true。
    true = Enum.all?(materials, fn {_, m} -> Map.get(m, "beacon_anchor", true) == true end)

    # 灵炁场聚灵容量系数轴（μ，缺省 1.0）：出现时必须为正数（如聚灵石 91 取 500）。
    true =
      Enum.all?(materials, fn {_, m} ->
        not Map.has_key?(m, "anima_capacity") or
          (is_number(m["anima_capacity"]) and m["anima_capacity"] > 0)
      end)

    # R8-04 增量 2 开关材料轴：circuit_switch 的格／附件闭合时按本行电导率导电，断开绝缘，只能在导体上。
    # 配方（黑盒构件的唯一来源）：产物行上 recipe_inputs（其他非空气材料、正整数单位）与 recipe_units（一次合成的产物单位）成组。
    true =
      Enum.all?(materials, fn {id, m} ->
        (not Map.has_key?(m, "circuit_switch") or
           (m["circuit_switch"] == true and Map.get(m, "electrical_conductivity", 0) > 0)) and
          Map.has_key?(m, "recipe_inputs") == Map.has_key?(m, "recipe_units") and
          (not Map.has_key?(m, "recipe_units") or
             (is_integer(m["recipe_units"]) and m["recipe_units"] > 0 and m["recipe_inputs"] != [] and
                length(Enum.uniq_by(m["recipe_inputs"], & &1["material_id"])) == length(m["recipe_inputs"]) and
                Enum.all?(m["recipe_inputs"], fn i ->
                  Map.has_key?(materials, i["material_id"]) and i["material_id"] not in [0, id] and
                    is_integer(i["units"]) and i["units"] > 0
                end)))
      end)

    # 混合矿（Voxim Docs/Items.md §3.1）：composition 是一微格的有序成分表（形状同 recipe_inputs），为空时不出现；
    # 成分为其他非空气已有材料、不重复、正整数单位，合计恰为每微格单位（分选整数守恒）。
    per_micro = if specification, do: specification["material_units_per_micro"], else: 1

    true =
      Enum.all?(materials, fn {id, m} ->
        c = m["composition"]

        c == nil or
          (is_list(c) and c != [] and length(Enum.uniq_by(c, & &1["material_id"])) == length(c) and
             Enum.all?(c, fn i ->
               Map.has_key?(materials, i["material_id"]) and i["material_id"] not in [0, id] and
                 is_integer(i["units"]) and i["units"] > 0
             end) and Enum.sum(Enum.map(c, & &1["units"])) == per_micro)
      end)

    # R8-04 增量 3 储能轴（蓄能石）：每宏格储能 J 与每米电动势 V 成组、均为正，只在导体上，不与发光、开关、塞贝克同行。
    # 温差发电轴（热电石）：塞贝克系数 V/K 非零，只在导体上（导体必带热物性），不与开关、储能同行。
    true =
      Enum.all?(materials, fn {_, m} ->
        battery = Map.has_key?(m, "battery_volts_per_m") or Map.has_key?(m, "battery_energy_per_macro_j")
        conductor = Map.get(m, "electrical_conductivity", 0) > 0

        (not battery or
           (is_number(m["battery_volts_per_m"]) and m["battery_volts_per_m"] > 0 and
              is_number(m["battery_energy_per_macro_j"]) and m["battery_energy_per_macro_j"] > 0 and conductor and
              not Enum.any?(~w(luminous_fraction circuit_switch seebeck_v_per_k), &Map.has_key?(m, &1)))) and
          (not Map.has_key?(m, "seebeck_v_per_k") or
             (is_number(m["seebeck_v_per_k"]) and m["seebeck_v_per_k"] != 0 and conductor and
                not Map.has_key?(m, "circuit_switch") and not battery))
      end)

    # R8-10 温敏电导轴：electrical_cutoff_kelvin > 0，格／附件温度达到它即绝缘、低于时按电导率导电；只在导体上，
    # 不与储能、塞贝克同行（电动势种子不经电导率判定入网，截止对它们不成立）。
    true =
      Enum.all?(materials, fn {_, m} ->
        not Map.has_key?(m, "electrical_cutoff_kelvin") or
          (is_number(m["electrical_cutoff_kelvin"]) and m["electrical_cutoff_kelvin"] > 0 and
             Map.get(m, "electrical_conductivity", 0) > 0 and
             not Enum.any?(~w(battery_volts_per_m battery_energy_per_macro_j seebeck_v_per_k), &Map.has_key?(m, &1)))
      end)

    # 退役工具 → 在用设备迁移成的附件材料（ParameterEvolution.retire_devices）；工具不能仍在目录里。
    # 没有设备的工具（补能、加热器投料）退役时不带材料（material_id 缺省）。
    retired = Map.new(data["retired_tools"] || [], &{&1["tool_id"], &1["material_id"]})

    true =
      map_size(retired) == length(data["retired_tools"] || []) and
        Enum.all?(retired, fn {tool, material} ->
          is_integer(tool) and not Map.has_key?(tools, tool) and
            (material == nil or
               (Map.has_key?(materials, material) and MmoContracts.Voxel.Attachments.material?(material)))
        end)

    liquid = data["liquid"]
    capacity = (if specification, do: specification["material_units_per_micro"], else: 1) * @micro * @micro * @micro
    if liquid do
      true = is_number(liquid["step_seconds"]) and liquid["step_seconds"] > 0
      threshold = Map.get(liquid,"side_threshold_units",0)
      true = is_integer(threshold) and threshold >= 0 and threshold <= capacity
      true = Enum.all?(~w(gravity_units_per_step side_units_per_step),
        &(is_integer(liquid[&1]) and liquid[&1] > 0 and liquid[&1] <= capacity))
    end

    # R8-07 散体：loose_threshold_units（同层相邻格的静止数量差上限，休止角 atan(t / 容量)）即可倾倒，
    # 与液体共用步进参数；空气、液体、相态材料（雪暂不在本切片）与地面花草不可散体。
    true =
      Enum.all?(materials, fn {id, m} ->
        t = m["loose_threshold_units"]
        t == nil or
          (liquid != nil and id != 0 and not VoxelRegion.Phase.liquid?(id) and not VoxelRegion.Phase.enabled?(m) and
             not MmoContracts.VoxelMaterialCatalog.flora?(id) and is_integer(t) and t >= 0 and t <= capacity)
      end)
    # 持物普攻法术的作者前摇（Voxim 交互设计"2026-11-20 修订"法杖；魔法 v2 切片 3 迁至 IR v2）：holdables 的战斗与技能工具用于装备匹配，其余字段是
    # 客户端动作表，服务端只取带 basic_windup_s（s，正数）的 basic_spell（小写十六进制 IR v2 字节，与目录 v5 预设及
    # NPC 法术同一表示）成对的表，在加载边界一次解码为规范字节；程序对魔法目录的合法性在施放时由 `World.Casting` 判定。
    # 不保留 v1 JSON 对象兼容分支（设计 §14.0 Q2）。没有 basic_windup_s 的普攻法术照常按成本模型前摇。
    holdables = Map.get(data, "holdables", [])

    holdable_tools =
      Enum.reduce(holdables, %{}, fn row, acc ->
        id = row["id"]

        unless is_binary(id) and byte_size(id) in 1..64 and not Map.has_key?(acc, id),
          do: raise(ArgumentError, "持物标识非法或重复 #{inspect(id)}")

        ids = List.wrap(row["combat_tool_id"]) ++ List.wrap(row["skill_tool_ids"])
        Map.put(acc, id, MapSet.new(ids))
      end)

    basic_windups =
      for %{"basic_spell" => hex, "basic_windup_s" => windup_s} <- holdables do
        true = is_binary(hex) and is_number(windup_s) and windup_s > 0
        {Base.decode16!(hex, case: :lower), windup_s * 1.0}
      end

    # 显式发布的目录保持逐字节不变。旧发布仅追加默认设计，原始物性数值和排版不重新编码。
    {rows, effective} =
      case Map.fetch(data, "items") do
        {:ok, rows} ->
          {rows, bytes}

        :error ->
          rows = default_designs(materials, holdable_tools)
          prefix = bytes |> String.trim_trailing() |> String.slice(0..-2//1)
          {rows, IO.iodata_to_binary([prefix, ~s(,"items":), Jason.encode_to_iodata!(rows), "}"])}
      end

    items =
      MmoContracts.Items.compile_catalog(
        rows,
        materials,
        tags,
        MapSet.new(Map.keys(holdable_tools))
      )

    weapon_tools =
      for %{category: :weapon, holdable_id: id} <- items.list,
          id != nil,
          tool <- holdable_tools[id],
          into: MapSet.new(),
          do: tool

    %{
      liquid: liquid,
      raw_bytes: effective,
      source_digest: :crypto.hash(:sha256, bytes),
      items: items,
      weapon_tools: weapon_tools,
      digest: :crypto.hash(:sha256, effective),
      materials: materials,
      tools: tools,
      retired: retired,
      attachments: specification,
      holdable_tools: holdable_tools,
      basic_windups: basic_windups
    }
  end

  # 历史发布可能早于持物表或部分材料。仅默认配方按依赖可用性启用，显式 items 始终严格编译。
  defp default_designs(materials, holdables) do
    tags = for {id, m} <- materials, id != 0, tag <- m["tags"], into: MapSet.new(), do: tag

    {available, unavailable} =
      Enum.split_with(MmoContracts.Items.default_catalog(), fn row ->
        (is_nil(row["holdable_id"]) or Map.has_key?(holdables, row["holdable_id"])) and
          Enum.all?(row["slots"], &MapSet.member?(tags, &1["allowed_tag"])) and
          Enum.all?(row["fixed"], &Map.has_key?(materials, &1["material_id"])) and
          Enum.all?(
            get_in(row, ["station", "core_materials"]) || [],
            &Map.has_key?(materials, &1)
          )
      end)

    if unavailable != [] do
      require Logger

      Logger.info(
        "item_default_dependencies_missing item_ids=#{inspect(Enum.map(unavailable, & &1["item_id"]))}"
      )
    end
    available
  end

  @doc "既有库存的整数精度；旧 B1–B3 内容保持一单位一微格。"
  def material_units(%{attachments: %{"material_units_per_micro" => units}}), do: units
  def material_units(_), do: 1

  @doc "材料的聚灵容量系数 μ（属性目录缺省或无该字段时为 1.0）。"
  def anima_capacity(nil, _id), do: 1.0

  def anima_capacity(%{materials: materials}, id) do
    case materials do
      %{^id => %{"anima_capacity" => cap}} when is_number(cap) -> cap * 1.0
      _ -> 1.0
    end
  end

  def volume(0), do: 1.0
  def volume(1), do: 1.0 / (@micro * @micro * @micro)
  def volume(2), do: 1.0
  def max_hp(material, granularity), do: material["max_hp_per_macro"] * volume(granularity)

  def amount(material, tool, granularity) do
    # 非损伤类或该材料无响应的动作显式返回 0.0（由上层回 :ineffective_tool），不得因空列表崩溃世界进程。
    case material["responses"]
         |> Enum.filter(fn r ->
           tool["action"] == r["action"] or String.starts_with?(tool["action"], r["action"] <> ".")
         end)
         |> Enum.max_by(&String.length(&1["action"]), fn -> nil end) do
      nil ->
        0.0

      response ->
        max(0.0, tool["power"] - material["defense"]) * response["multiplier"] * volume(granularity)
    end
  end

  @doc """
  GCRA：早到最多借一个权威 tick（`tolerance`）的相位，按理论到达时间偿还。
  晚到不超过两个 tick（`late_credit`）时保持原节拍（next = 理论时刻 + interval），吸收一次传输抖动后紧接的准点段；
  晚于此（如空闲后）从到达时刻重新起算，不累积空闲额度。
  两次接纳的最小间隔为 interval − late_credit − tolerance；长期速率仍不超过每 interval 一次。
  """
  def admit_attack(previous, seq, now, interval, tolerance, identity \\ nil) do
    late_credit = 2 * tolerance

    cond do
      previous != nil and is_map(identity) and is_map(previous.identity) and
          identity.session_epoch < previous.identity.session_epoch ->
        {:error, :stale_owner}

      previous != nil and identity == previous.identity and seq <= previous.seq ->
        {:error, :replayed_attack}

      previous != nil and now < previous.next_us - tolerance ->
        {:error, :tool_cooldown}

      true ->
        next = if previous != nil and now - previous.next_us <= late_credit, do: previous.next_us, else: now
        {:ok, %{identity: identity, seq: seq, next_us: next + interval}}
    end
  end

  def key(%{granularity: 3, owner: {id, _}}), do: {3, id}
  def key(%{granularity: 2, owner: owner}), do: {2, owner}
  def key(t), do: {t.granularity, t.micro, t.incarnation, t.owner, t.material}

  def macro(%{micro: {x, y, z}}),
    do: {Integer.floor_div(x, @micro), Integer.floor_div(y, @micro), Integer.floor_div(z, @micro)}

  # Amanatides-Woo traversal at canonical 1/8 m, including the starting cell.
  def raycast(origin, direction, range, state, at) do
    case trace(origin, direction, range, state, at) do
      {:ok, target, _distance, state} -> {:ok, target, state}
      error -> error
    end
  end

  @doc "共用微格射线遍历，额外返回首次进入实占用微格的距离（米）。"
  def trace(origin, direction, range, state, at) do
    trace_intervals(origin, direction, range, state, fn cell, _, _, acc -> at.(cell, acc) end)
  end

  @doc "按序回调微格及进出距离（米）。射程为距离或弦段的 `{距离, 原始终点}`。"
  def trace_intervals(origin, direction, range, state, at) do
    traverse(origin, direction, range, 1 / @micro, state, at)
  end

  @doc "按首次进入顺序列出射线闭区间穿过的 L0 页，静止时只取起点页。"
  def ray_regions(origin, direction, range) do
    width = VoxelRegion.Spatial.region_size()

    {:error, :no_target, pages} =
      traverse(origin, direction, range, width, [], fn page, _, _, acc ->
        {nil, [page | acc]}
      end)

    Enum.reverse(pages)
  end

  # 页棱/页角容差（须大于 Semblance.face_hit 的 1e-6 m 棱边平票容差）：
  # 单位方向下若两面进入参数差 ≤ 1e-6 m，命中点到另一轴 64 m 页界的物理距离必 ≤ 1e-6 m < 1e-4 m。
  @seam_page_tolerance 1.0e-4

  @doc """
  首面查询与施法共用的 L0 装页闭集：沿片内射线前缀收集全部经过的 L0 页，并在射线距 64 m 页棱/页角
  ≤ #{@seam_page_tolerance} m 的交点处把同属本分片的邻角页一并纳入，使棱边外露性裁决严格独立于缓存热度。
  """
  def ray_seam_regions(origin, direction, range, owns_page? \\ fn _ -> true end) do
    width = VoxelRegion.Spatial.region_size()

    pages =
      case traverse(origin, direction, range, width, [], fn page, a, b, acc ->
             if owns_page?.(page) do
               extras =
                 for t <- [a, b],
                     neighbor <- corner_seam_pages(origin, direction, t, width),
                     neighbor != page and owns_page?.(neighbor),
                     do: neighbor

               {nil, Enum.reverse([page | extras], acc)}
             else
               {:outside_shard, acc}
             end
           end) do
        {:error, :no_target, acc} -> acc
        {:ok, :outside_shard, _entered, acc} -> acc
      end

    pages |> Enum.reverse() |> Enum.uniq()
  end

  defp corner_seam_pages({ox, oy, oz}, {dx, dy, dz}, t, width) do
    px = ox + dx * t
    py = oy + dy * t
    pz = oz + dz * t
    xs = axis_seam_pages(px, width)
    ys = axis_seam_pages(py, width)
    zs = axis_seam_pages(pz, width)

    near_axes =
      (if length(xs) > 1, do: 1, else: 0) +
        (if length(ys) > 1, do: 1, else: 0) +
        (if length(zs) > 1, do: 1, else: 0)

    # 射线途中（t > 0）跨单页界时背后页已在遍历路径上，只需补两轴以上页棱/页角邻页；
    # 起点（t == 0）若贴近单个 64 m 页界则射线从未走过背后页，须一并纳入该单页界邻页。
    min_axes = if t == 0.0, do: 1, else: 2

    if near_axes >= min_axes do
      for x <- xs, y <- ys, z <- zs, do: {x, y, z}
    else
      []
    end
  end

  defp axis_seam_pages(coord, width) do
    nearest = round(coord / width)
    if abs(coord - nearest * width) <= @seam_page_tolerance, do: [nearest - 1, nearest], else: [floor(coord / width)]
  end

  @doc "弦段装页与求交共用的起点、单位方向和长度。静止时方向和长度均为零。"
  def segment_ray(a, b) do
    {x, y, z} = delta = VoxelRegion.MechanismVector.sub(b, a)
    length = :math.sqrt(x ** 2 + y ** 2 + z ** 2)
    direction = if length == 0, do: delta, else: {x / length, y / length, z / length}
    {a, direction, length}
  end

  @doc "按整条弦段的方向与长度遍历 L0 页。"
  def segment_regions(a, b) do
    {origin, direction, length} = segment_ray(a, b)
    ray_regions(origin, direction, {length, b})
  end

  @doc "人物遮挡射线还要读取越过的附件面槽。混向过棱时，槽锚点可能属于射线两侧以外的页。"
  def los_regions(origin, direction, range), do: elem(los_path(origin, direction, range), 0)

  @doc "同一视线的装页顺序与待查附件面槽，供装页和实际遮挡裁决共用。"
  def los_path(origin, direction, range) do
    alias VoxelRegion.{Attachments, MechanismVector}
    endpoint = MechanismVector.add(origin, MechanismVector.scale(direction, range))
    faces = Attachments.faces_crossed(origin, endpoint)
    owners = for slot <- faces, uniq: true, do: Attachments.region(slot)
    {Enum.uniq(ray_regions(origin, direction, {range, endpoint}) ++ owners), faces}
  end

  # 先按终点判断能否越面。端外的面不能参与合轴，已到达的面才消除反除舍入。
  defp crossing(start, d, finish, face, range) do
    cond do
      d > 0 and finish < face -> :infinity
      d < 0 and finish > face -> :infinity
      true -> min((face - start) / d, range)
    end
  end

  # Amanatides–Woo：各轴单调前进，格子不会重复。由格面直接求交，避免微格累加漂移漏掉页界端点。
  @doc "按指定网格边长（米）遍历射线，回调参数同 trace_intervals/5。"
  def traverse(origin, direction, range, width, state, at) when is_number(range) do
    alias VoxelRegion.MechanismVector
    finish = MechanismVector.add(origin, MechanismVector.scale(direction, range))
    traverse(origin, direction, {range, finish}, width, state, at)
  end

  def traverse(origin, direction, {range, finish}, width, state, at) do
    cell = origin |> Tuple.to_list() |> Enum.map(&floor(&1 / width)) |> List.to_tuple()

    axes =
      for i <- 0..2 do
        d = elem(direction, i)

        if d == 0 or range == 0 do
          {:infinity, 0, nil}
        else
          step = if d < 0, do: -1, else: 1
          start = elem(origin, i)
          stop = elem(finish, i)
          offset = if step > 0, do: 1, else: 0

          crossing = fn index -> crossing(start, d, stop, (index + offset) * width, range) end

          {crossing.(elem(cell, i)), step, crossing}
        end
      end

    ray = if width == VoxelRegion.Spatial.region_size(), do: {origin, direction, finish}
    walk(cell, axes, range, state, at, 0.0, ray)
  end

  # 微格合轴相对本次最早的面，不能传递。仅在页界相近时还原触发它的微格事件。
  # 单位方向下，每轴在两倍容差内至多一个面；第三轴可能先带走其中一轴。
  defp page_event({origin, direction, finish}, t, range) do
    earlier =
      for i <- 0..2,
          d = elem(direction, i),
          d != 0,
          start = elem(origin, i),
          face = round((start + d * t) * @micro) / @micro,
          v = crossing(start, d, elem(finish, i), face, range),
          is_number(v),
          v > 0 or (v == 0 and d < 0),
          v < t and t - v < 2 * @crossing_tolerance,
          do: v

    [t | earlier]
    |> Enum.sort()
    |> Enum.reduce(fn next, first ->
      if next - first < @crossing_tolerance, do: first, else: next
    end)
  end

  defp walk(cell, axes, range, state, at, entered, ray) do
    {t, _, _} = Enum.min(axes)

    distance =
      if ray != nil and is_number(t) and
           Enum.any?(axes, fn {v, _, _} ->
             is_number(v) and v > t and v - t < @crossing_tolerance
           end) do
        page_event(ray, t, range)
      else
        t
      end

    case at.(cell, entered, min(distance, range), state) do
      {nil, state} ->
        if distance > range do
          {:error, :no_target, state}
        else
          # 同时越过棱或角时一次推进所有相交轴。
          {axes, cell} =
            axes
            |> Enum.with_index()
            |> Enum.map_reduce(cell, fn {{t, step, crossing} = axis, i}, cell ->
              if is_number(t) and abs(t - distance) < @crossing_tolerance do
                index = elem(cell, i) + step
                {{crossing.(index), step, crossing}, put_elem(cell, i, index)}
              else
                {axis, cell}
              end
            end)

          walk(cell, axes, range, state, at, distance, ray)
        end

      {target, state} ->
        {:ok, target, entered, state}
    end
  end

  @doc "实际 HP 损失同步扣除采回完整度基准；采回操作本身不免费修复。"
  def pick_baseline(target, hp) do
    case Map.fetch(target, :pick_baseline_hp) do
      {:ok, baseline} -> Map.put(target, :pick_baseline_hp, max(0.0, baseline - (target.hp - hp)))
      :error -> target
    end
  end

end
