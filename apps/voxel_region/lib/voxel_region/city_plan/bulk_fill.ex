defmodule VoxelRegion.CityPlan.BulkFill do
  @moduledoc """
  分类：全局系统功能（城市总规 P3 一次性确定性批量填装辅助）。

  决策稿：`docs/10-active/cross-cutting/2026-12-10-city-planner-architecture-design.md` §8 P3 / §9。
  刻意**不引入**运行时 `StyleKit` 规则引擎：
  - 仅按显式 `zone => [prefab_hex_id]` 映射表，为尚未绑定 `placements[]` 的建筑白模一次性生成普通 `placements[]`；
  - 既有手工选定的 `placements[]` 绝对保留、永不覆盖；
  - 通过 `VoxelRegion.Prefab` 唯一几何展开计算基底 `min_y`，使建筑底脚精确坐落于白模底面标高；
  - 相同输入（`plan_id` + `massing.id` + `rules` + `catalog`）保证确定性逐字节一致输出；
  - 规则中若引用了不存在于目录的 `prefab_id`，显式返回错误，不静默兜底。
  """

  alias MmoContracts.CityPlan
  alias VoxelRegion.Prefab

  @default_plinth %{kind: "auto_plinth", material: 10, max_depth_m: 14}

  @type summary :: %{
          added: non_neg_integer(),
          skipped_already_bound: non_neg_integer(),
          skipped_no_rule: non_neg_integer(),
          total_placements: non_neg_integer()
        }

  @doc """
  按显式分区规则为未绑定白模生成普通 `placements[]`。

  可选 `opts`：
  - `:required` — 批量生成的落位是否标记为必需（默认 `false`，避免可选散布阻断整城编译）；
  - `:plinth_policy` — 地基策略（默认 `%{kind: "auto_plinth", material: 10, max_depth_m: 14}`）。
  """
  @spec fill(CityPlan.t(), map(), %{optional(String.t()) => [String.t()]}, keyword()) ::
          {:ok, CityPlan.t(), summary()} | {:error, term()}
  def fill(%CityPlan{} = plan, catalog, rules, opts \\ [])
      when is_map(catalog) and is_map(rules) do
    required = Keyword.get(opts, :required, false)
    plinth_policy = Keyword.get(opts, :plinth_policy, @default_plinth)

    with :ok <- validate_rules(rules, catalog) do
      district_zone = Map.new(plan.districts, &{&1.id, &1.zone})
      lot_district = Map.new(plan.lots, &{&1.id, &1.district_id})
      bound_lots = MapSet.new(plan.placements, & &1.lot_id)
      existing_ids = MapSet.new(plan.placements, & &1.id)

      {new_placements, stats, _used_ids} =
        Enum.reduce(
          plan.massings,
          {[], %{added: 0, skipped_already_bound: 0, skipped_no_rule: 0}, existing_ids},
          fn massing, {acc_pl, st, used_ids} ->
            cond do
              is_binary(massing.lot_id) and MapSet.member?(bound_lots, massing.lot_id) ->
                {acc_pl, %{st | skipped_already_bound: st.skipped_already_bound + 1}, used_ids}

              true ->
                zone =
                  massing.lot_id
                  |> then(&Map.get(lot_district, &1))
                  |> then(&Map.get(district_zone, &1))

                candidates = Map.get(rules, zone) || Map.get(rules, "default") || []

                if candidates == [] do
                  {acc_pl, %{st | skipped_no_rule: st.skipped_no_rule + 1}, used_ids}
                else
                  idx = :erlang.phash2({plan.plan_id, massing.id}, length(candidates))
                  prefab_hex = Enum.at(candidates, idx)
                  {:ok, def_id} = Base.decode16(prefab_hex, case: :lower)
                  compiled_def = Map.fetch!(catalog, def_id)

                  ori24 = Integer.mod(massing.orientation_4, 4)
                  anchor_micro = compute_seated_anchor_micro(massing, compiled_def, ori24)
                  pl_id = unique_placement_id("pl_bulk_" <> massing.id, used_ids)

                  pl = %{
                    id: pl_id,
                    lot_id: massing.lot_id,
                    prefab_id: prefab_hex,
                    anchor_micro: anchor_micro,
                    orientation_24: ori24,
                    plinth_policy: plinth_policy,
                    required: required,
                    phase_id: massing.phase_id
                  }

                  {[pl | acc_pl], %{st | added: st.added + 1}, MapSet.put(used_ids, pl_id)}
                end
            end
          end
        )

      all_placements = plan.placements ++ Enum.reverse(new_placements)
      updated = %{plan | placements: all_placements}
      summary = Map.put(stats, :total_placements, length(all_placements))
      {:ok, updated, summary}
    end
  end

  defp validate_rules(rules, catalog) do
    Enum.reduce_while(rules, :ok, fn {zone, list}, :ok ->
      cond do
        not is_binary(zone) or not is_list(list) ->
          {:halt, {:error, {:invalid_rule_entry, zone}}}

        true ->
          case validate_candidate_list(list, catalog) do
            :ok -> {:cont, :ok}
            err -> {:halt, err}
          end
      end
    end)
  end

  defp validate_candidate_list(list, catalog) do
    Enum.reduce_while(list, :ok, fn hex, :ok ->
      with true <- is_binary(hex) and byte_size(hex) == 64,
           {:ok, bin} <- Base.decode16(hex, case: :lower),
           true <- Map.has_key?(catalog, bin) do
        {:cont, :ok}
      else
        _ -> {:halt, {:error, {:unknown_prefab_in_rules, hex}}}
      end
    end)
  end

  # 复用 VoxelRegion.Prefab 唯一几何展开：求原点下最低宏格 Y，使底脚齐平落于 massing.bounds_macro_xyz 底面。
  defp compute_seated_anchor_micro(massing, compiled_def, ori24) do
    {{x0, y0, z0}, {x1, _y1, z1}} = massing.bounds_macro_xyz
    cx = div(x0 + x1, 2)
    cz = div(z0 + z1, 2)

    macro_ys =
      Prefab.macro_footprint(compiled_def, {0, 0, 0}, ori24)
      |> Enum.map(fn {{_x, y, _z}, _mat} -> y end)

    micro_ys =
      Prefab.footprint(compiled_def, {0, 0, 0}, ori24)
      |> Enum.map(fn {micro, _} ->
        {{_x, y, _z}, _slot} = Prefab.macro_slot(micro)
        y
      end)

    min_local_y =
      case macro_ys ++ micro_ys do
        [] -> 0
        ys -> Enum.min(ys)
      end

    anchor_y = y0 - min_local_y
    {cx * 8, anchor_y * 8, cz * 8}
  end

  defp unique_placement_id(base, used) do
    if MapSet.member?(used, base) do
      Enum.find_value(1..100_000, fn n ->
        cand = "#{base}_#{n}"
        if not MapSet.member?(used, cand), do: cand
      end)
    else
      base
    end
  end
end
