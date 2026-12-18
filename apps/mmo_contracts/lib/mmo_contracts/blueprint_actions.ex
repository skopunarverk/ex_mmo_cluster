defmodule MmoContracts.BlueprintActions do
  @moduledoc """
  全局系统功能：蓝图显式 `[F]` 作业绑定的跨端纯契约（SSOT）。

  统一承载：
  - 蓝图绑定上限、动作枚举（`fill | take | ignite`）、过滤枚举（`exact | fuel | smeltable | smelt_product | coolant`）；
  - 目录属性轴通配谓词（纯由已发布材料目录派生，零材料 ID 硬编码）；
  - `VXPD v10` 尾部 `action_bindings` 段二进制编解码（小端）；
  - 可靠体素流上行 `0x89`（36 B 大端）编解码与取值校验。
  """
  import Bitwise
  alias MmoContracts.VoxelMaterialCatalog

  @max_actions 8
  @max_cells 16
  @max_label_bytes 24
  @reach_m 3.0
  # 1 B count + 8 × (1 kind + 1 filter + 2 mat + 1 label_len + 24 label + 1 trig_cnt + 16×12 + 1 cell_cnt + 16×12)
  @max_section_bytes 1 + @max_actions * (7 + @max_label_bytes + @max_cells * 24)

  @i32_min -2_147_483_648
  @i32_max 2_147_483_647
  @u32_max 0xFFFF_FFFF
  @u64_max 0xFFFF_FFFF_FFFF_FFFF

  @doc "单张蓝图定义自身最多允许绑定的 `[F]` 动作条数。"
  def max_actions, do: @max_actions

  @doc "单条动作最多允许绑定的去重局部宏格数。"
  def max_cells, do: @max_cells

  @doc "单条动作短标签的 UTF-8 字节上限。"
  def max_label_bytes, do: @max_label_bytes

  @doc "角色中心到实际目标宏格心的交互距离上限（米）。"
  def reach_m, do: @reach_m

  @doc "`VXPD v10` 动作段最大合法字节数，供发布字节预算复用。"
  def max_section_bytes, do: @max_section_bytes

  @doc "短标签信任边界：合法 UTF-8、无 Unicode 控制字符、至多 24 字节；空串合法。"
  def valid_label?(label) when is_binary(label) do
    byte_size(label) <= @max_label_bytes and String.valid?(label) and
      not String.match?(label, ~r/\p{Cc}/u)
  end

  def valid_label?(_), do: false

  @doc "判断材料目录行是否具备 B6 完整可燃三字段；`VoxelRegion.Combustion` 共用同一口径。"
  def combustible?(%{} = material) do
    ignition = Map.get(material, "ignition_kelvin")
    fuel = Map.get(material, "fuel_energy_per_macro_j")
    power = Map.get(material, "burn_power_per_macro_w")

    is_number(ignition) and ignition > 0 and is_number(fuel) and fuel > 0 and
      is_number(power) and power > 0
  end

  def combustible?(_), do: false

  @doc "判断材料目录行是否声明了单向受热转化。"
  def smeltable?(%{} = material), do: Map.has_key?(material, "transform_material_id")
  def smeltable?(_), do: false

  @doc "从材料目录派生全部单向受热转化产物 ID 集合。"
  def smelt_product_ids(materials) when is_map(materials) do
    for {_, %{"transform_material_id" => product}} <- materials,
        is_integer(product) and product > 0,
        into: MapSet.new(),
        do: product
  end

  @doc "从材料目录派生冷却剂集合：显式带 `material.water` 标签的水及其声明的固相相变 Peer（冰）。"
  def coolant_ids(materials) when is_map(materials) do
    Enum.reduce(materials, MapSet.new(), fn {id, m}, acc ->
      tags = Map.get(m, "tags", [])

      if is_list(tags) and "material.water" in tags do
        acc = MapSet.put(acc, id)

        case Map.get(m, "phase_peer_material_id") do
          peer when is_integer(peer) and peer > 0 -> MapSet.put(acc, peer)
          _ -> acc
        end
      else
        acc
      end
    end)
  end

  @doc "按目录属性轴谓词或精确材料 ID 判定某材料是否匹配绑定筛选器。"
  def matches_filter?({:exact, target}, material_id, materials)
      when is_integer(target) and is_integer(material_id) and is_map(materials),
      do: target == material_id and Map.has_key?(materials, material_id)

  def matches_filter?(:fuel, material_id, materials) when is_map(materials),
    do: combustible?(Map.get(materials, material_id))

  def matches_filter?(:smeltable, material_id, materials) when is_map(materials),
    do: smeltable?(Map.get(materials, material_id))

  def matches_filter?(:smelt_product, material_id, materials) when is_map(materials),
    do: MapSet.member?(smelt_product_ids(materials), material_id)

  def matches_filter?(:coolant, material_id, materials) when is_map(materials),
    do: MapSet.member?(coolant_ids(materials), material_id)

  def matches_filter?(_, _, _), do: false

  @doc "校验单条动作绑定结构及取值边界（不依赖运行时世界目录）；triggers 为挂载的炉体实体格，cells 为作用格。"
  def valid_binding?(%{
        action: action,
        filter: filter,
        label: label,
        triggers: triggers,
        cells: cells
      }) do
    action in [:fill, :take, :ignite] and
      valid_filter?(action, filter) and
      valid_label?(label) and
      valid_cells?(triggers) and
      valid_cells?(cells)
  end

  def valid_binding?(_), do: false

  @doc "校验整份蓝图动作绑定列表（非空、1..8 条、逐条合法）。"
  def valid_bindings?(bindings) when is_list(bindings) do
    count = length(bindings)
    count in 1..@max_actions and Enum.all?(bindings, &valid_binding?/1)
  end

  def valid_bindings?(_), do: false

  defp valid_filter?(:ignite, :fuel), do: true
  defp valid_filter?(:ignite, {:exact, m}), do: valid_material_id?(m)
  defp valid_filter?(:ignite, _), do: false
  defp valid_filter?(_, {:exact, m}), do: valid_material_id?(m)
  defp valid_filter?(_, kind), do: kind in [:fuel, :smeltable, :smelt_product, :coolant]

  defp valid_material_id?(m),
    do: is_integer(m) and m > 0 and m <= 65_535 and VoxelMaterialCatalog.valid_id?(m)

  defp valid_cells?(cells) when is_list(cells) do
    count = length(cells)

    count in 1..@max_cells and
      Enum.all?(cells, &valid_cell?/1) and
      length(Enum.uniq(cells)) == count
  end

  defp valid_cells?(_), do: false

  defp valid_cell?({x, y, z}),
    do:
      is_integer(x) and x in @i32_min..@i32_max and
        is_integer(y) and y in @i32_min..@i32_max and
        is_integer(z) and z in @i32_min..@i32_max

  defp valid_cell?(_), do: false

  # ---- VXPD v10 动作段小端二进制编解码

  @doc "将已校验的非空动作绑定列表编码为 `VXPD v10` 尾段；非法输入抛出 `ArgumentError`。"
  def encode_section(bindings) do
    unless valid_bindings?(bindings) do
      raise ArgumentError, "invalid blueprint action bindings: #{inspect(bindings)}"
    end

    rows =
      for %{action: action, filter: filter, label: label, triggers: triggers, cells: cells} <-
            bindings do
        {filter_code, mat_id} = encode_filter(filter)
        trig_bin = encode_coords(triggers)
        cell_bin = encode_coords(cells)

        <<encode_action(action)::8, filter_code::8, mat_id::little-16, byte_size(label)::8,
          label::binary, length(triggers)::8, trig_bin::binary, length(cells)::8,
          cell_bin::binary>>
      end

    IO.iodata_to_binary([<<length(bindings)::8>> | rows])
  end

  defp encode_coords(coords) do
    for {x, y, z} <- coords, into: <<>> do
      <<x::signed-little-32, y::signed-little-32, z::signed-little-32>>
    end
  end

  @doc "精确解码 `VXPD v10` 尾部 `action_bindings` 段直至 EOF，越界或尾随字节一律拒绝。"
  def decode_section(<<count::8, rest::binary>>) when count in 1..@max_actions do
    decode_rows(count, rest, [])
  end

  def decode_section(_), do: {:error, :invalid_definition}

  defp decode_rows(0, <<>>, acc), do: {:ok, Enum.reverse(acc)}
  defp decode_rows(0, _, _), do: {:error, :invalid_definition}

  defp decode_rows(
         left,
         <<action_code::8, filter_code::8, mat_id::little-16, label_len::8,
           label::binary-size(label_len), trig_count::8, rest::binary>>,
         acc
       )
       when label_len <= @max_label_bytes and trig_count in 1..@max_cells do
    trig_bytes = trig_count * 12

    case rest do
      <<raw_trigs::binary-size(^trig_bytes), cell_count::8, tail1::binary>>
      when cell_count in 1..@max_cells ->
        cell_bytes = cell_count * 12

        case tail1 do
          <<raw_cells::binary-size(^cell_bytes), tail::binary>> ->
            triggers = decode_coords(raw_trigs)
            cells = decode_coords(raw_cells)

            with {:ok, action} <- decode_action(action_code),
                 {:ok, filter} <- decode_filter(filter_code, mat_id),
                 binding = %{
                   action: action,
                   filter: filter,
                   label: label,
                   triggers: triggers,
                   cells: cells
                 },
                 true <- valid_binding?(binding) do
              decode_rows(left - 1, tail, [binding | acc])
            else
              _ -> {:error, :invalid_definition}
            end

          _ ->
            {:error, :invalid_definition}
        end

      _ ->
        {:error, :invalid_definition}
    end
  end

  defp decode_rows(_, _, _), do: {:error, :invalid_definition}

  defp decode_coords(raw) do
    for <<x::signed-little-32, y::signed-little-32, z::signed-little-32 <- raw>>, do: {x, y, z}
  end

  defp encode_action(:fill), do: 1
  defp encode_action(:take), do: 2
  defp encode_action(:ignite), do: 3

  defp decode_action(1), do: {:ok, :fill}
  defp decode_action(2), do: {:ok, :take}
  defp decode_action(3), do: {:ok, :ignite}
  defp decode_action(_), do: :error

  defp encode_filter({:exact, mat_id}), do: {0, mat_id}
  defp encode_filter(:fuel), do: {1, 0}
  defp encode_filter(:smeltable), do: {2, 0}
  defp encode_filter(:smelt_product), do: {3, 0}
  defp encode_filter(:coolant), do: {4, 0}

  defp decode_filter(0, mat_id) when mat_id > 0, do: {:ok, {:exact, mat_id}}
  defp decode_filter(1, 0), do: {:ok, :fuel}
  defp decode_filter(2, 0), do: {:ok, :smeltable}
  defp decode_filter(3, 0), do: {:ok, :smelt_product}
  defp decode_filter(4, 0), do: {:ok, :coolant}
  defp decode_filter(_, _), do: :error

  # ---- 可靠体素流 0x89（36 B 大端）线协议编解码

  @doc "蓝图绑定作业意图 `0x89` 的取值约束，线解码与进程内调用方共用。"
  def intent?(%{
        instance_id: {birth, occ},
        action_index: idx,
        extinguish: extinguish,
        material: mat
      }) do
    is_integer(birth) and birth in 0..@u64_max and
      is_integer(occ) and occ in 0..@u32_max and
      is_integer(idx) and idx in 0..(@max_actions - 1) and
      is_boolean(extinguish) and
      is_integer(mat) and mat in 0..65_535 and
      (not extinguish or mat == 0)
  end

  def intent?(_), do: false

  @doc "解码 36 B 大端 `0x89` 帧；保留位 `bit 3..6` 非零或熄灭携带非零材料一律拒绝。"
  def decode_intent(
        <<0x89, rid::64-big, seq::32-big, scene::64-big, birth::64-big, occ::32-big,
          action_byte::8, mat::16-big>>
      )
      when band(action_byte, 0x78) == 0 do
    idx = band(action_byte, 0x07)
    extinguish = band(action_byte, 0x80) != 0

    req = %{
      request_id: rid,
      client_intent_seq: seq,
      logical_scene_id: scene,
      instance_id: {birth, occ},
      action_index: idx,
      extinguish: extinguish,
      material: mat
    }

    if intent?(req) do
      {:ok, {:voxel_blueprint_action_intent, req}}
    else
      {:error, :invalid_message}
    end
  end

  def decode_intent(_), do: {:error, :invalid_message}

  @doc "编码 36 B 大端 `0x89` 帧。"
  def encode_intent(
        %{
          request_id: rid,
          client_intent_seq: seq,
          logical_scene_id: scene,
          instance_id: {birth, occ},
          action_index: idx,
          extinguish: extinguish,
          material: mat
        } = req
      ) do
    if intent?(req) and is_integer(rid) and rid in 0..@u64_max and is_integer(seq) and
         seq in 0..@u32_max and is_integer(scene) and scene in 0..@u64_max do
      action_byte = bor(idx, if(extinguish, do: 0x80, else: 0))

      {:ok,
       <<0x89, rid::64-big, seq::32-big, scene::64-big, birth::64-big, occ::32-big,
         action_byte::8, mat::16-big>>}
    else
      {:error, :invalid_message}
    end
  end

  def encode_intent(_), do: {:error, :invalid_message}
end
