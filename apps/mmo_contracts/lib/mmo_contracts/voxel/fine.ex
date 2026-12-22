defmodule MmoContracts.Voxel.Fine do
  @moduledoc """
  VXRF/15（`fine_version = 2`）的扩展尾段：
  - 普通 `Refined` 实例的 `local_damage` 标志位图（按 `base_refined_instances` 升序，不含 `VXR13` 冠层实例）；
  - 独立精细根（Decor 与 Solid）的不可变定义摘要表与条件受损 `live_mask` 实例行。
  线表只携带可交互与精确碰撞的最低摘要，不携带结算来源。
  """
  import Bitwise
  alias MmoContracts.Voxel.Refined

  @doc "掩码依次对应 X 最快的局部微格，低位在先。"
  def bricks(<<bits::little-512>>) do
    for {bit, i} <- Enum.with_index(Integer.digits(bits, 2) |> Enum.reverse()),
        bit == 1,
        do: {rem(i, 8), rem(div(i, 8), 8), div(i, 64)}
  end

  @doc "返回实例当前存活的 512 位砖掩码（完好件直接返回定义原掩码）。"
  def live_mask(%{fine: %{mask: <<m::little-512>>}, fine_damaged_mask: <<dm::little-512>>}) do
    <<band(m, bnot(dm))::little-512>>
  end

  def live_mask(%{fine: %{mask: mask}}), do: mask

  @doc "实例是否已产生局部损毁。"
  def damaged?(%{fine_damaged_mask: <<dm::little-512>>}) when dm != 0, do: true
  def damaged?(_), do: false

  @doc "按 `def_mask` 秩取代表材质，按 `live_mask` 过滤存活砖后执行规范旋转，输出世界微格与代表材质。"
  def cells(%{anchor: a, orientation: o, fine: f} = r) do
    <<live_bits::little-512>> = live_mask(r)

    pairs =
      for {{bx, by, bz} = p, mat} <- Enum.zip(bricks(f.mask), f.representatives),
          band(live_bits, bsl(1, bx + 8 * (by + 8 * bz))) != 0,
          do: {p, mat}

    Refined.footprint(pairs, a, o)
  end

  @doc "完整三轴的微格分桶，负坐标向下取整。"
  def bucket({x, y, z}, s),
    do: {Integer.floor_div(x, s), Integer.floor_div(y, s), Integer.floor_div(z, s)}

  @doc "类别标志：0=Solid，1=Decor（缺省兼容 Phase 1 测试按 Decor）。"
  def flags(%{fine: fine}), do: Map.get(fine, :flags, 1)
  def flags(fine) when is_map(fine), do: Map.get(fine, :flags, 1)

  @doc "是否为 Solid 阻挡精细件。"
  def solid?(item), do: flags(item) == 0

  @doc "编码 `local_damage_bitmask` 与有序 Fine 摘要及实例行（`fine_version = 2`）。"
  def encode(rows, base_refined_instances \\ %{}) do
    bitmask = encode_local_damage_bitmask(base_refined_instances)

    if map_size(rows) == 0 do
      [bitmask, <<2, 0::16-little, 0::16-little>>]
    else
      defs =
        rows
        |> Map.values()
        |> Enum.uniq_by(& &1.definition_id)
        |> Enum.sort_by(& &1.definition_id)

      indices = Map.new(Enum.with_index(defs), fn {r, i} -> {r.definition_id, i} end)

      [
        bitmask,
        <<2, length(defs)::16-little>>,
        for r <- defs do
          [
            <<r.definition_id::binary-size(32), flags(r), r.fine.mask::binary-size(64)>>,
            for(m <- r.fine.representatives, do: <<m::16-little>>)
          ]
        end,
        <<map_size(rows)::16-little>>,
        for {{b, i}, r} <- Enum.sort(rows) do
          {x, y, z} = r.anchor

          base_row =
            <<b::64-little, i::32-little, Map.fetch!(indices, r.definition_id)::16-little,
              x::signed-little-64, y::signed-little-64, z::signed-little-64, r.orientation>>

          {pb, po} = Map.get(r, :parent_id, {0, 0})
          has_dm? = match?(<<dm::little-512>> when dm != 0, Map.get(r, :fine_damaged_mask))
          has_parent? = {pb, po} != {0, 0}
          inst_flags = if(has_dm?, do: 1, else: 0) ||| if has_parent?, do: 2, else: 0

          [
            base_row,
            <<inst_flags>>,
            if(has_dm?, do: live_mask(r), else: []),
            if(has_parent?,
              do: <<pb::64-little, po::32-little, Map.get(r, :component_slot, 0)::32-little>>,
              else: []
            )
          ]
        end
      ]
    end
  end

  @doc "在边界一次核对 `local_damage_bitmask`、计数、顺序、定义、条件 `live_mask` 与旧身份冲突。"
  def decode(bytes, base_refined_instances, base_all_instances \\ nil) do
    all_base = base_all_instances || base_refined_instances
    base_keys = base_refined_instances |> Map.keys() |> Enum.sort()
    bitmask_len = div(length(base_keys) + 7, 8)

    with <<bitmask::binary-size(^bitmask_len), 2, d::16-little, rest::binary>> <- bytes,
         {:ok, local_damage_ids} <- decode_local_damage_bitmask(bitmask, base_keys) do
      cond do
        d == 0 ->
          if rest == <<0::16-little>> and local_damage_ids != [] do
            {:ok, %{}, local_damage_ids}
          else
            :error
          end

        d in 1..256 ->
          case definitions(rest, d, nil, [], base_refined_instances, all_base) do
            {:ok, rows} -> {:ok, rows, local_damage_ids}
            :error -> :error
          end

        true ->
          :error
      end
    else
      _ -> :error
    end
  end

  defp encode_local_damage_bitmask(base_refined_instances)
       when map_size(base_refined_instances) == 0, do: <<>>

  defp encode_local_damage_bitmask(base_refined_instances) do
    keys = base_refined_instances |> Map.keys() |> Enum.sort()

    keys
    |> Enum.chunk_every(8)
    |> Enum.map(fn chunk ->
      chunk
      |> Enum.with_index()
      |> Enum.reduce(0, fn {id, bit}, acc ->
        if Map.get(base_refined_instances[id], :local_damage, false),
          do: bor(acc, bsl(1, bit)),
          else: acc
      end)
    end)
    |> :binary.list_to_bin()
  end

  defp decode_local_damage_bitmask(<<>>, []), do: {:ok, []}

  defp decode_local_damage_bitmask(bitmask, base_keys) do
    count = length(base_keys)
    rem_bits = rem(count, 8)
    last_byte = :binary.at(bitmask, byte_size(bitmask) - 1)

    if rem_bits != 0 and bsr(last_byte, rem_bits) != 0 do
      :error
    else
      ids =
        base_keys
        |> Enum.with_index()
        |> Enum.reduce([], fn {id, idx}, acc ->
          byte = :binary.at(bitmask, div(idx, 8))
          if band(byte, bsl(1, rem(idx, 8))) != 0, do: [id | acc], else: acc
        end)
        |> Enum.reverse()

      {:ok, ids}
    end
  end

  defp definitions(<<i::16-little, rows::binary>>, 0, _, defs, base_refined, all_base)
       when i in 1..1024 do
    table = List.to_tuple(Enum.reverse(defs))

    used_slots =
      for {_id, inst} <- base_refined,
          parent = Map.get(inst, :parent_id, {0, 0}),
          parent != {0, 0},
          into: MapSet.new(),
          do: {parent, Map.get(inst, :component_slot, 0)}

    instances(rows, i, table, base_refined, all_base, {0, 0}, MapSet.new(), used_slots, %{})
  end

  defp definitions(
         <<id::binary-size(32), f, mask::binary-size(64), tail::binary>>,
         n,
         prev,
         defs,
         base_refined,
         all_base
       )
       when n > 0 and f in 0..1 and (is_nil(prev) or id > prev) do
    count = length(bricks(mask))

    with true <- count > 0,
         <<raw::binary-size(^count * 2), rest::binary>> <- tail,
         mats = for(<<m::16-little <- raw>>, do: m),
         true <-
           Enum.all?(mats, fn m ->
             m > 0 and MmoContracts.VoxelMaterialCatalog.valid_id?(m) and
               not MmoContracts.VoxelMaterialCatalog.transparent?(m) and
               (f == 1 or MmoContracts.VoxelMaterialCatalog.blocks_movement?(m))
           end) do
      definitions(
        rest,
        n - 1,
        id,
        [{id, %{flags: f, mask: mask, representatives: mats}} | defs],
        base_refined,
        all_base
      )
    else
      _ -> :error
    end
  end

  defp definitions(_, _, _, _, _, _), do: :error

  defp instances(<<>>, 0, defs, _, _, _, used, _used_slots, acc) do
    if MapSet.size(used) == tuple_size(defs), do: {:ok, acc}, else: :error
  end

  defp instances(
         <<b::64-little, i::32-little, index::16-little, x::signed-little-64, y::signed-little-64,
           z::signed-little-64, o, inst_flags, rest::binary>>,
         rem_count,
         defs,
         base_refined,
         all_base,
         prev,
         used,
         used_slots,
         acc
       )
       when rem_count > 0 and b > 0 and {b, i} > prev and index < tuple_size(defs) and o < 24 and
              inst_flags in 0..3 and not is_map_key(all_base, {b, i}) do
    {id, fine} = elem(defs, index)

    dm_res =
      cond do
        band(inst_flags, 1) == 0 ->
          {:ok, nil, rest}

        fine.flags == 0 ->
          case rest do
            <<lm::little-512, tail::binary>> ->
              <<dm_def::little-512>> = fine.mask

              if lm != 0 and lm != dm_def and band(lm, bnot(dm_def)) == 0 do
                {:ok, <<bxor(dm_def, lm)::little-512>>, tail}
              else
                :error
              end

            _ ->
              :error
          end

        true ->
          :error
      end

    with {:ok, damaged, rest2} <- dm_res,
         {:ok, parent_id, slot, used_slots2, tail} <-
           decode_parent(band(inst_flags, 2) != 0, rest2, {b, i}, base_refined, used_slots) do
      row = %{
        definition_id: id,
        anchor: {x, y, z},
        orientation: o,
        parent_id: parent_id,
        component_slot: slot,
        fine: fine
      }

      row = if damaged != nil, do: Map.put(row, :fine_damaged_mask, damaged), else: row

      instances(
        tail,
        rem_count - 1,
        defs,
        base_refined,
        all_base,
        {b, i},
        MapSet.put(used, index),
        used_slots2,
        Map.put(acc, {b, i}, row)
      )
    else
      _ -> :error
    end
  end

  defp instances(_, _, _, _, _, _, _, _, _), do: :error

  defp decode_parent(false, rest, _key, _base, used_slots), do: {:ok, {0, 0}, 0, used_slots, rest}

  defp decode_parent(
         true,
         <<pb::64-little, po::32-little, slot::32-little, tail::binary>>,
         key,
         base,
         used_slots
       ) do
    parent = {pb, po}

    if pb > 0 and parent < key and is_map_key(base, parent) and
         not MapSet.member?(used_slots, {parent, slot}) do
      {:ok, parent, slot, MapSet.put(used_slots, {parent, slot}), tail}
    else
      :error
    end
  end

  defp decode_parent(true, _, _, _, _), do: :error

  @doc "核对 L0 区域内 Fine 实例：每件按存活 `live_mask` 须与本区 core 相交、累计覆盖不超区域与单 chunk 预算、同类不冲突。"
  def valid?(instances, %{level: 0, region: region, seq: seq}) do
    Enum.reduce_while(instances, {0, MapSet.new(), MapSet.new(), %{}}, fn
      {{birth, _}, %{fine: _} = r}, {total, decor_seen, solid_seen, chunk_usage} ->
        points = Enum.map(cells(r), &elem(&1, 0))
        in_region = Enum.filter(points, &(bucket(&1, 512) == region))
        next_total = total + length(in_region)
        chunk_bricks = Enum.frequencies_by(in_region, &bucket(&1, 128))

        {chunk_ok?, next_usage} =
          Enum.reduce_while(chunk_bricks, {true, chunk_usage}, fn {ck, n}, {_, usage} ->
            {cnt, bricks, defs} = Map.get(usage, ck, {0, 0, MapSet.new()})
            cnt2 = cnt + 1
            bricks2 = bricks + n
            defs2 = MapSet.put(defs, r.definition_id)

            if cnt2 > 256 or bricks2 > 4096 or MapSet.size(defs2) > 64 do
              {:halt, {false, usage}}
            else
              {:cont, {true, Map.put(usage, ck, {cnt2, bricks2, defs2})}}
            end
          end)

        cond do
          birth > seq or in_region == [] or next_total > 32_768 or not chunk_ok? ->
            {:halt, false}

          solid?(r) ->
            if Enum.any?(in_region, &MapSet.member?(solid_seen, &1)),
              do: {:halt, false},
              else:
                {:cont, {next_total, decor_seen, Enum.into(in_region, solid_seen), next_usage}}

          true ->
            if Enum.any?(in_region, &MapSet.member?(decor_seen, &1)),
              do: {:halt, false},
              else:
                {:cont, {next_total, Enum.into(in_region, decor_seen), solid_seen, next_usage}}
        end

      _, acc ->
        {:cont, acc}
    end) != false
  end

  def valid?(_, _), do: false
end
