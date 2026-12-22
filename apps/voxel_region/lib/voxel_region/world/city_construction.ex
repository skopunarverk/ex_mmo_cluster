defmodule VoxelRegion.World.CityConstruction do
  @moduledoc """
  分类：全局系统功能（城市规划出口 B · 角色权威施工提交与持久完工回执）。

  决策稿：`docs/10-active/cross-cutting/2026-12-10-city-planner-architecture-design.md` §6.3、§8 P4。
  由 `VoxelRegion.World` 拆出的状态函数：真值归属与串行事务仍完全由 `World` 拥有，不绕过任何既有角色权限与库存边界。

  不变量：
  1. 唯一幂等回执键：`rkey = {0, {:city_unit, {project_id, plan_rev, unit_id}}}` 存于 `state.material_supplies`，
     与体素变更 / 实例树 / 材料扣款在**同一笔 World 日志与 PageStore 全局行事务**中原子提交；
     重放或崩溃重试命中已有回执时直接原样返回，零二次扣料、零重复写入；
  2. 严格复用既有角色权威边界：`Tools.current_actor/1`、`Access.authorize_cells(..., :character_intent)`、
     `Prefabs.prefab_reach/3`、真实材料余额扣款（`Prefabs.prefab_payment/4` 或 `Production.settle_material/4`）；
     权限不足、超出射程、材料不足、触及他人已放格或已有实例时整笔拒绝，绝不产出回执；
  3. 项目进度纯粹从 `receipts/3` 派生，不在项目层保留可漂移的二次真值。
  """

  import VoxelRegion.World.Canonical

  alias VoxelRegion.Access
  alias VoxelRegion.World.{Edits, Log, Observation, Prefabs, Production, Tools}

  @type unit_key :: {String.t(), pos_integer(), String.t()}

  @doc "查询指定 `{project_id, plan_rev}` 在本 World 中全部已持久化完工回执，返回 `%{unit_id => receipt}`。"
  @spec receipts(map(), String.t(), pos_integer()) :: %{optional(String.t()) => map()}
  def receipts(state, project_id, plan_rev) do
    for {{0, {:city_unit, {^project_id, ^plan_rev, unit_id}}}, receipt} <-
          state.material_supplies,
        into: %{} do
      {unit_id, receipt}
    end
  end

  @doc "在 World 进程内执行单个规范城市施工单元；返回 GenServer reply 三元组。"
  def execute(state, _actor, _key, _unit, %{summary: %{fine: _}}),
    do: {:reply, {:error, :fine_unsupported}, state}

  def execute(
        state,
        actor,
        {project_id, plan_rev, unit_id} = key,
        %{kind: kind} = unit,
        geometry
      )
      when is_binary(project_id) and is_integer(plan_rev) and plan_rev > 0 and
             is_binary(unit_id) and kind in [:edits, :prefab] do
    rkey = {0, {:city_unit, key}}

    case Map.fetch(state.material_supplies, rkey) do
      {:ok, receipt} ->
        {:reply, {:ok, receipt}, state}

      :error ->
        with {:ok, actor} <- resolve_actor(actor) do
          VoxelRegion.CharacterBridge.run(state, actor.cid, fn current ->
            case kind do
              :prefab -> execute_prefab(current, actor, key, rkey, unit, geometry)
              :edits -> execute_edits(current, actor, key, rkey, unit)
            end
          end)
        else
          {:error, reason} -> {:reply, {:error, reason}, state}
        end
    end
  end

  def execute(state, _actor, _key, _unit, _geometry),
    do: {:reply, {:error, :invalid_city_unit}, state}

  # 复用既有玩家/NPC 角色刷新逻辑；当测试或内部调用直接提供已解析的 `%{cid, eye}` actor 时亦可安全接纳。
  defp resolve_actor(%{refresh: refresh} = actor) when is_function(refresh, 2) do
    Tools.current_actor(actor)
  end

  defp resolve_actor(%{cid: cid, eye: {_, _, _}} = actor) when is_integer(cid) do
    {:ok, actor}
  end

  defp resolve_actor(_), do: {:error, :invalid_actor}

  # ---- `:prefab` 施工单元：沿用既有角色 Prefab 放置、射程、占用与材料扣款，同笔落盘回执 ----

  defp execute_prefab(state, _actor, _key, _rkey, _unit, nil),
    do: {:reply, {:error, :definition_not_found}, state}

  defp execute_prefab(
         state,
         actor,
         {project_id, plan_rev, unit_id},
         rkey,
         %{anchor_micro: anchor, orientation: orientation} = unit,
         geometry
       ) do
    principal = Access.character_principal(actor)

    with {:ok, _cells, macros} <- Prefabs.definition_cells(geometry, anchor, orientation),
         :ok <- Access.authorize_cells(principal, state.protection, macros, :character_intent) do
      seq = state.seq + 1

      receipt = %{
        seq: seq,
        project_id: project_id,
        plan_rev: plan_rev,
        unit_id: unit_id,
        kind: :prefab,
        actor_cid: actor.cid,
        placement_id: Map.get(unit, :placement_id),
        definition_id_hex: Map.get(unit, :definition_id_hex),
        anchor_micro: anchor,
        orientation: orientation
      }

      actor_with_op =
        Map.merge(actor, %{
          operation_request: %{
            client_intent_seq: Map.get(actor, :client_intent_seq, 0),
            definition_id: Map.get(unit, :definition_id),
            anchor: anchor,
            orientation: orientation
          },
          operation_kind: 2
        })

      case Prefabs.place_tree(
             state,
             state,
             geometry,
             anchor,
             orientation,
             {0, 0},
             0,
             [],
             actor_with_op,
             %{material_supplies: %{rkey => receipt}}
           ) do
        {:reply, {:ok, ^seq}, next} ->
          {:reply, {:ok, receipt}, next}

        {:reply, {:error, reason}, _} ->
          {:reply, {:error, reason}, state}
      end
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  # ---- `:edits` 施工单元：有界块级土方/铺装，真实角色权限/射程/占用/扣料，同笔落盘回执 ----

  defp execute_edits(state, _actor, _key, _rkey, %{edits: []}),
    do: {:reply, {:error, :empty_edits_unit}, state}

  defp execute_edits(state, actor, {project_id, plan_rev, unit_id}, rkey, %{edits: edits}) do
    principal = Access.character_principal(actor)
    coords = Enum.map(edits, &elem(&1, 0))

    with true <- Enum.all?(coords, &Edits.valid_edit_coord?/1) || {:error, :invalid_coordinate},
         :ok <- Access.authorize_cells(principal, state.protection, coords, :character_intent),
         :ok <- Prefabs.prefab_reach(state, actor, coords),
         {:ok, effective_edits, delta, state} <- inspect_and_price_edits(state, actor, edits),
         :ok <- check_material_balances(state, actor.cid, delta) do
      commit_edits_unit(
        state,
        actor,
        principal,
        rkey,
        {project_id, plan_rev, unit_id},
        effective_edits,
        delta
      )
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  # 逐格核查细化格/既有建筑占用/他人放置格，并按前后实际变更计算材料净差额（挖方回收、填方扣料）。
  defp inspect_and_price_edits(state, actor, edits) do
    Enum.reduce_while(edits, {:ok, [], %{}, state}, fn {cell, target_mat}, {:ok, eff, delta, s} ->
      cond do
        Map.has_key?(s.refined, cell) ->
          {:halt, {:error, :occupied}}

        Map.get(s.macro_owners, cell) != nil ->
          {:halt, {:error, :occupied}}

        foreign_placed?(s.placed_by, cell, actor.cid) ->
          {:halt, {:error, :occupied_by_other}}

        true ->
          case cell_value(s, 0, cell) do
            {:ok, {^target_mat, _}, s} ->
              {:cont, {:ok, eff, delta, s}}

            {:ok, {old_mat, _}, s} ->
              delta =
                if target_mat != 0 do
                  cost = Production.build_cost(s, target_mat)
                  Map.update(delta, target_mat, -cost, &(&1 - cost))
                else
                  delta
                end

              delta =
                if old_mat != 0 and old_mat in s.production_materials do
                  recovered = Production.build_cost(s, old_mat)
                  Map.update(delta, old_mat, recovered, &(&1 + recovered))
                else
                  delta
                end

              {:cont, {:ok, [{cell, target_mat} | eff], delta, s}}

            {:error, reason, _} ->
              {:halt, {:error, reason}}
          end
      end
    end)
    |> case do
      {:ok, eff, delta, s} ->
        {:ok, Enum.reverse(eff), Map.reject(delta, fn {_, n} -> n == 0 end), s}

      error ->
        error
    end
  end

  defp foreign_placed?(placed_by, cell, actor_cid) do
    case chunk_get(placed_by, cell) do
      nil -> false
      ^actor_cid -> false
      _other -> true
    end
  end

  defp check_material_balances(state, cid, delta) do
    cond do
      not Enum.all?(delta, fn {m, n} -> n >= 0 or m in state.production_materials end) ->
        {:error, :unknown_resource}

      not Enum.all?(delta, fn {m, n} ->
        Production.balance_state(state, cid, m).balance + n >= 0
      end) ->
        {:error, :insufficient_material}

      true ->
        :ok
    end
  end

  defp commit_edits_unit(
         before,
         actor,
         principal,
         rkey,
         {project_id, plan_rev, unit_id},
         effective_edits,
         delta
       ) do
    seq = before.seq + 1

    receipt = %{
      seq: seq,
      project_id: project_id,
      plan_rev: plan_rev,
      unit_id: unit_id,
      kind: :edits,
      actor_cid: actor.cid,
      cells: length(effective_edits),
      material_delta: delta
    }

    if effective_edits == [] do
      # 地表已与目标完全一致时仍须落一笔不可变回执事务，确保冷重启后进度不回退。
      next = %{
        before
        | seq: seq,
          material_supplies: Map.put(before.material_supplies, rkey, receipt)
      }

      txn = %{
        seq: seq,
        entries: [],
        coarse: [],
        material_supplies: %{rkey => receipt}
      }

      case Log.append_log(before, next, txn, principal) do
        :ok ->
          next = Log.remember_entry(next, txn)
          Observation.fanout(next, txn)
          next = Observation.fanout_canonical(next, txn, [], [], before)
          {:reply, {:ok, receipt}, next}

        {:error, reason} ->
          {:reply, {:error, reason}, before}
      end
    else
      {settled_state, balances} =
        Enum.reduce(delta, {before, %{}}, fn {m, n}, {s, b} ->
          {s, paid} = Production.settle_material(s, actor.cid, m, n)
          {s, Map.merge(b, paid.material_balances)}
        end)

      settled_state = %{
        settled_state
        | material_supplies: Map.put(settled_state.material_supplies, rkey, receipt)
      }

      placed =
        for {cell, mat} <- effective_edits, mat != 0, into: %{}, do: {cell, actor.cid}

      settlement = %{
        material_balances: balances,
        material_supplies: %{rkey => receipt},
        placed: placed
      }

      case Edits.apply_batch(settled_state, principal, effective_edits, false, settlement) do
        {:ok, next} ->
          {:reply, {:ok, receipt}, next}

        {:error, reason} ->
          {:reply, {:error, reason}, before}
      end
    end
  end
end
