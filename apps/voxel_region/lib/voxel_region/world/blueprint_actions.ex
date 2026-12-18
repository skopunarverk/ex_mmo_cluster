defmodule VoxelRegion.World.BlueprintActions do
  @moduledoc "按存活实例的只读作业绑定选择一个近距宏格，交由物质与工具事务结算。"
  require Logger
  alias MmoContracts.{BlueprintActions, VoxelMaterialCatalog}
  alias VoxelRegion.{Access, Phase, Prefab}
  alias VoxelRegion.World.{Canonical, Edits, Liquids, Phases, Prefabs, Production, Tools}

  @doc "装页与最终裁决共用同一投影；保留作者顺序内可触及的挂载块与作用格。"
  def binding(state, actor, request) do
    with {:ok, instance} <- Prefabs.fetch_instance(state, request.instance_id),
         {:ok, desc} <- Map.fetch(state.prefabs, instance.definition_id),
         %{} = binding <- Enum.at(desc.action_bindings, request.action_index),
         true <- not request.extinguish or binding.action == :ignite,
         true <- binding.action != :ignite or request.material == 0 do
      near_triggers =
        binding.triggers
        |> Prefab.transform_macro_coords(instance.anchor, instance.orientation)
        |> Enum.filter(
          &(Production.build_reach(actor.position, &1, BlueprintActions.reach_m()) == :ok)
        )

      near =
        binding.cells
        |> Prefab.transform_macro_coords(instance.anchor, instance.orientation)
        |> Enum.filter(
          &(Production.build_reach(actor.position, &1, BlueprintActions.reach_m()) == :ok)
        )

      cond do
        near_triggers == [] or near == [] -> {:error, :out_of_reach}
        not Enum.all?(near_triggers ++ near, &Edits.valid_edit_coord?/1) -> {:error, :invalid_coordinate}
        true -> {:ok, %{binding | triggers: near_triggers, cells: near}}
      end
    else
      :error -> {:error, :unknown_prefab}
      {:error, _} = error -> error
      _ -> {:error, :invalid_blueprint_action}
    end
  end

  @doc "复用连接防重、完整地块主体与同一角色的工具额度。"
  def run(state, actor, request) do
    Production.with_build_session(state, actor, request, fn ->
      with {:ok, binding} <- binding(state, actor, request),
           :ok <- check_trigger_alive(state, request.instance_id, binding.triggers),
           :ok <- validate_material(state, actor, binding, request.material),
           {:ok, state, cell, operation, mat} <- select(state, binding, request) do
        principal = Access.character_principal(actor)

        result =
          with :ok <-
                 Access.authorize_cells(principal, state.protection, [cell], :character_intent),
               {:ok, tool} <- tool(state, binding.action, request.extinguish) do
            Tools.with_tool_session(state, actor, request, tool, fn ->
              commit(operation, state, actor, principal, request, cell, tool)
            end)
          end

        log(result, state, actor, request, binding.action, cell, mat)
      else
        {:error, _} = error -> log(error, state, actor, request, nil, nil, request.material)
      end
    end)
  end

  defp check_trigger_alive(state, instance_id, triggers) do
    refined_cells = Map.get(state.refined_owners, instance_id, MapSet.new())

    if Enum.any?(triggers, fn cell ->
         Map.get(state.macro_owners, cell) == instance_id or MapSet.member?(refined_cells, cell)
       end),
       do: :ok,
       else: {:error, :trigger_missing}
  end

  defp validate_material(state, actor, %{action: :fill, filter: filter}, mat) do
    cond do
      mat not in state.production_materials or
          not BlueprintActions.matches_filter?(filter, mat, state.properties.materials) ->
        {:error, :unknown_resource}

      not VoxelRegion.World.ProfileGate.creative_supply?(state) and
          Production.balance_state(state, actor.cid, mat).balance <= 0 ->
        {:error, :insufficient_material}

      true ->
        :ok
    end
  end

  defp validate_material(_, _, _, _), do: :ok

  defp select(state, binding, request) do
    reason =
      case binding.action do
        :fill -> :occupied
        :take -> :no_liquid_transfer
        :ignite -> if request.extinguish, do: :not_burning, else: :not_combustible
      end

    Enum.reduce_while(binding.cells, {state, reason}, fn cell, {s, reason} ->
      if Map.has_key?(s.refined, cell) do
        {:cont, {s, reason}}
      else
        case Canonical.fetch_target_at(Prefab.micro_coord(cell, 0), s) do
          {:ok, target, s} ->
            case candidate(s, binding, request, cell, target) do
              :skip ->
                {:cont, {s, reason}}

              {:skip, why} ->
                {:cont, {s, why}}

              {:error, _} = error ->
                {:halt, error}

              op ->
                {:halt,
                 {:ok, s, cell, op,
                  if(binding.action == :fill, do: request.material, else: target.material)}}
            end

          {:error, why, _} ->
            {:halt, {:error, why}}
        end
      end
    end)
    |> case do
      {%{}, reason} -> {:error, reason}
      result -> result
    end
  end

  defp flowing?(state, cell, mat) do
    Phases.flowing_material?(state, mat) and Liquids.liquid_enabled?(state) and
      Liquids.liquid_inside?(cell, state.liquid_bounds)
  end

  defp candidate(state, %{action: :fill}, %{material: mat}, cell, target) do
    old = if target, do: target.material, else: 0
    open = old == 0 or (old != mat and VoxelMaterialCatalog.flora?(old))

    cond do
      flowing?(state, cell, mat) ->
        capacity = Canonical.liquid_capacity(state)

        if open or (old == mat and Map.get(state.liquid_units, cell, capacity) < capacity),
          do: {:flow, 3, mat},
          else: :skip

      Phase.liquid?(mat) ->
        {:error, :invalid_liquid_operation}

      open ->
        {:place, old}

      true ->
        :skip
    end
  end

  defp candidate(_, _, _, _, nil), do: :skip

  defp candidate(
         state,
         %{action: :take, filter: filter},
         request,
         cell,
         %{material: mat} = target
       ) do
    cond do
      request.material not in [0, mat] or mat not in state.production_materials -> :skip
      not BlueprintActions.matches_filter?(filter, mat, state.properties.materials) -> :skip
      Map.has_key?(state.macro_owners, cell) -> :skip
      flowing?(state, cell, mat) and Map.has_key?(state.liquid_units, cell) -> {:flow, 2, mat}
      Phase.liquid?(mat) or is_nil(Canonical.chunk_get(state.placed_by, cell)) -> :skip
      true -> {:take, target}
    end
  end

  defp candidate(state, %{action: :ignite, filter: filter}, request, _, target) do
    materials = state.properties.materials

    if target.material in state.production_materials and
         BlueprintActions.matches_filter?(filter, target.material, materials) and
         BlueprintActions.combustible?(materials[target.material]) do
      row = Canonical.property_state(state, target)
      burning = Map.get(row, :burning, false)

      cond do
        request.extinguish and not burning ->
          :skip

        not request.extinguish and burning ->
          {:skip, :already_burning}

        not request.extinguish and Map.get(row, :remaining_fuel_j, 1.0) <= 0 ->
          {:skip, :fuel_exhausted}

        true ->
          {:fire, target}
      end
    else
      :skip
    end
  end

  defp tool(state, kind, off) do
    name =
      case kind do
        :fill -> "liquid.pour"
        :take -> "liquid.scoop"
        :ignite -> if off, do: "combustion.extinguish", else: "combustion.ignite"
      end

    Enum.find_value(state.properties.tools, {:error, :invalid_tool}, fn {_, t} ->
      if t["id"] == name and t["action"] == name, do: {:ok, t}
    end)
  end

  defp commit({:flow, action, mat}, state, _, principal, _, cell, _) do
    Liquids.move_flowing(state, principal, cell, mat, action, Canonical.liquid_capacity(state))
  end

  defp commit({:place, old}, state, actor, _, request, cell, _) do
    Production.place_macro(state, actor, Map.put(request, :coord, cell), old)
  end

  defp commit({:take, target}, state, _, principal, _, cell, _),
    do: Production.take_macro(state, principal, cell, target)

  defp commit({:fire, target}, state, actor, _, request, _, tool) do
    case Tools.operate_combustion(state, state, actor, Map.put(request, :action, 1), target, tool) do
      {:reply, {:ok, _}, next} -> {:ok, next}
      {:reply, error, _} -> error
    end
  end

  # 闭包求值可重复，只有最终裁决记录一次部署缺失。
  defp log({:error, :unknown_prefab} = error, state, actor, r, _, _, _) do
    definition = state.instances[r.instance_id].definition_id

    Logger.error(
      "voxel_blueprint_action request_id=#{r.request_id} cid=#{actor.cid} instance=#{inspect(r.instance_id)} definition_id=#{Base.encode16(definition, case: :lower)} outcome=unknown_prefab"
    )

    error
  end

  defp log(result, state, actor, r, kind, cell, mat) do
    {outcome, next} =
      case result do
        {:ok, next} -> {:ok, next}
        {:error, reason} -> {reason, state}
      end

    delta =
      Map.get(next.material_balances, {actor.cid, mat}, 0) -
        Map.get(state.material_balances, {actor.cid, mat}, 0)

    removed =
      if kind == :take and outcome == :ok,
        do: Map.get(state.liquid_units, cell, Production.build_cost(state, mat)),
        else: 0

    Logger.info(
      "voxel_blueprint_action request_id=#{r.request_id} client_seq=#{r.client_intent_seq} seq=#{next.seq} cid=#{actor.cid} instance=#{inspect(r.instance_id)} action_index=#{r.action_index} kind=#{kind} extinguish=#{r.extinguish} cell=#{inspect(cell)} material=#{mat} removed_units=#{removed} credited_units=#{max(delta, 0)} outcome=#{inspect(outcome)}"
    )

    result
  end
end
