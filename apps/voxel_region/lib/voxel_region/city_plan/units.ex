defmodule VoxelRegion.CityPlan.Units do
  @moduledoc """
  分类：全局系统功能（城市规划出口 B 最小可施工单元切分器，纯函数单一事实源）。

  决策稿：`docs/10-active/cross-cutting/2026-12-10-city-planner-architecture-design.md` §6.3、§8 P4。
  把 `VoxelRegion.CityPlan.Compiler.compile/3` 的确定性编译产物切分为角色（玩家或 NPC）可经
  既有角色建造边界真实结算的原子施工单元：

  - `:edits` 单元：受单次作业宏格上限约束的土方/路网/城墙块级施工单元（默认 `<= 64` 格），
    按坐标排序确定性分片，归属该计划土方/路网涉及的最早分期；
  - `:prefab` 单元：单栋已发布 `VXPD` 建筑落位（1 栋 = 1 单元），继承对应 `placement.phase_id`。

  输出全部为不可变类型化数据，供 `WorldServer.CityProject` 冻结为已批准计划修订的规范单元表，
  不引入任何额外状态或二次扫描。
  """

  alias MmoContracts.CityPlan
  alias VoxelRegion.CityPlan.Compiler

  @default_max_edits_per_unit 64

  @type unit_kind :: :edits | :prefab

  @type edits_unit :: %{
          unit_id: String.t(),
          phase_id: String.t(),
          kind: :edits,
          edits: [{{integer(), integer(), integer()}, non_neg_integer()}]
        }

  @type prefab_unit :: %{
          unit_id: String.t(),
          phase_id: String.t(),
          kind: :prefab,
          placement_id: String.t(),
          definition_id: binary(),
          definition_id_hex: String.t(),
          anchor_micro: {integer(), integer(), integer()},
          orientation: non_neg_integer()
        }

  @type unit :: edits_unit() | prefab_unit()

  @type phase_spec :: %{
          id: String.t(),
          order: integer(),
          unit_ids: [String.t()]
        }

  @type build_plan :: %{
          plan_id: String.t(),
          source_seq: non_neg_integer(),
          bounds_macro_xyz: CityPlan.box3i(),
          phases: [phase_spec()],
          units: %{required(String.t()) => unit()}
        }

  @doc """
  从 `Compiler.compile/3` 的输出与原 `CityPlan` 构造有序分期与最小可施工单元表。

  可选参数：
  - `:max_edits_per_unit`（默认 `64`）：单个 `:edits` 施工单元的最大宏格数。
  """
  @spec from_compiled(Compiler.compiled(), CityPlan.t(), keyword()) ::
          {:ok, build_plan()} | {:error, term()}
  def from_compiled(compiled, %CityPlan{} = plan, opts \\ []) do
    max_edits = Keyword.get(opts, :max_edits_per_unit, @default_max_edits_per_unit)

    if not is_integer(max_edits) or max_edits < 1 do
      {:error, {:invalid_max_edits_per_unit, max_edits}}
    else
      sorted_phases = Enum.sort_by(plan.phases, &{&1.order, &1.id})
      phase_order = Map.new(sorted_phases, &{&1.id, &1.order})
      edits_phase_id = earliest_terrain_phase(plan, sorted_phases, phase_order)

      edits_units =
        compiled.edits
        |> Enum.chunk_every(max_edits)
        |> Enum.with_index(1)
        |> Enum.map(fn {chunk, idx} ->
          suffix = idx |> Integer.to_string() |> String.pad_leading(3, "0")
          unit_id = "u_edits_#{edits_phase_id}_#{suffix}"

          %{
            unit_id: unit_id,
            phase_id: edits_phase_id,
            kind: :edits,
            edits: chunk
          }
        end)

      prefab_units =
        Enum.map(compiled.prefabs, fn pl ->
          placement_id = Map.get(pl, :id) || Map.fetch!(pl, :placement_id)
          unit_id = "u_prefab_#{placement_id}"

          %{
            unit_id: unit_id,
            phase_id: pl.phase_id,
            kind: :prefab,
            placement_id: placement_id,
            definition_id: pl.definition_id,
            definition_id_hex: Base.encode16(pl.definition_id, case: :lower),
            anchor_micro: pl.anchor_micro,
            orientation: pl.orientation
          }
        end)

      all_units = edits_units ++ prefab_units
      units_by_id = Map.new(all_units, &{&1.unit_id, &1})

      units_by_phase =
        Enum.group_by(all_units, & &1.phase_id, & &1.unit_id)

      phases =
        Enum.map(sorted_phases, fn ph ->
          %{
            id: ph.id,
            order: ph.order,
            unit_ids: Map.get(units_by_phase, ph.id, [])
          }
        end)

      {:ok,
       %{
         plan_id: compiled.plan_id,
         source_seq: compiled.source_seq,
         bounds_macro_xyz: compiled.bounds_macro_xyz,
         phases: phases,
         units: units_by_id
       }}
    end
  end

  defp earliest_terrain_phase(plan, sorted_phases, phase_order) do
    candidates =
      Enum.map(plan.earthworks, & &1.phase_id) ++
        Enum.map(plan.networks.road_edges, & &1.phase_id) ++
        Enum.map(plan.networks.linear_chains, & &1.phase_id)

    case candidates do
      [] ->
        hd(sorted_phases).id

      list ->
        Enum.min_by(list, &{Map.get(phase_order, &1, 0), &1})
    end
  end
end
