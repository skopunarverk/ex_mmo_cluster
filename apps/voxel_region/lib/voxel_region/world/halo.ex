defmodule VoxelRegion.World.Halo do
  @moduledoc """
  水平扩展决策稿 D3（Slice 3）：相邻 `WorldShard` 之间 1-region（64 m）只读 Halo 与跨缝物理边界裁决。

  正交职责与守恒不变量：
  1. **1-Region 只读 Halo 与 `66³` 载荷邻环**：分片内最外圈 1 层 L0 区域变化时异步推送给相邻分片，
     接收片仅存于派生内存索引 `halo_ring_index`（不落本片 DB），使本片边界 `66³` VXR4 载荷邻环无缝反映邻片最新格；
  2. **跨缝热传导/热辐射通量**：以唯一 `flux_id` 幂等注入目标格热能，重放零双算；
  3. **跨缝液体质量与相态焓守恒转移**：源片先扣减 `units` 与对应 `enthalpy_j` 并登记挂账，邻片按 `flux_id` 幂等接纳；
     目标格阻挡或满容时显式拒收，源片收到拒收回执后全额退回质量与焓，严格零损耗；
  4. **跨缝投射物移交**：飞行体越出本片 `shard_bounds` 且命中邻片时，源片摘除并异步移交完整飞行记录，邻片按 `handoff_id` 幂等接管。
  """

  import Bitwise
  import VoxelRegion.World.Canonical

  alias MmoContracts.Voxel.{Payload, Skins}
  alias VoxelRegion.{ShardBounds, Spatial}
  alias VoxelRegion.World.{Edits, Payloads, Projectiles}

  @doc "构造空的 Halo 派生运行时状态（挂在 `VoxelRegion.World` 状态上）。"
  @spec new(keyword()) :: map()
  def new(opts \\ []) do
    %{
      peers: Keyword.get(opts, :halo_peers, %{}),
      # %{local_l0_region => %{local_coord_66 => {material, skins}}}
      ring_index: %{},
      # %{ {kind, flux_id} => true } 幂等去重表
      receipts: %{},
      # %{flux_id => %{from_cell, material, units, enthalpy_j}} 在途液体转移挂账
      pending_liquid: %{},
      # %{cell => total_joules} 跨缝热通量累计观测账（无热环境或测试核对能量守恒）
      heat_ledger: %{}
    }
  end

  @doc "返回本片边界 L0 区域来自邻片 1-region Halo 的 `66³` 邻环覆写表。"
  @spec ring_overrides(map(), non_neg_integer(), {integer(), integer(), integer()}) :: map()
  def ring_overrides(%{halo: %{ring_index: idx}}, 0, region), do: Map.get(idx, region, %{})
  def ring_overrides(_state, _level, _region), do: %{}

  @doc "本片边界 L0 区域提交变动后，向拥有相邻 1-region Halo 关系的邻片异步推送边界格更新。"
  @spec publish_border_updates(map(), [{non_neg_integer(), {integer(), integer(), integer()}}]) :: :ok
  def publish_border_updates(%{shard_bounds: nil}, _changed), do: :ok
  def publish_border_updates(%{halo: %{peers: peers}}, _changed) when map_size(peers) == 0, do: :ok

  def publish_border_updates(state, changed) do
    border_cells =
      for {0, cell} <- changed,
          r = Spatial.region_of(cell),
          ShardBounds.on_inner_border?(state.shard_bounds, r),
          {:ok, val} <- [Map.fetch(state.overlay, {0, cell})] do
        {r, cell, val}
      end

    border_cells
    |> Enum.group_by(&elem(&1, 0), fn {_, cell, val} -> {cell, val} end)
    |> Enum.each(fn {l0_region, pairs} ->
      cells_map = Map.new(pairs)

      Enum.each(state.halo.peers, fn {_peer_id, %{pid: peer_pid, bounds: peer_bounds}} ->
        if ShardBounds.in_halo?(peer_bounds, l0_region) do
          send(peer_pid, {:halo_region_update, state.shard_id, l0_region, cells_map})
        end
      end)
    end)

    :ok
  end

  @doc "接收邻片发来的 1-region Halo 边界格更新，写入派生邻环索引并失效紧邻本片的 L0 载荷缓存。"
  @spec apply_region_update(map(), String.t(), {integer(), integer(), integer()}, map()) :: map()
  def apply_region_update(state, _from_shard_id, l0_region, cells_map) do
    if ShardBounds.in_halo?(state.shard_bounds, l0_region) and is_map(cells_map) do
      Enum.reduce(cells_map, state, fn {{x, y, z} = cell, value}, acc ->
        # 仅把真正落在本片 L0 区域 1-格邻环内的邻片格写入 ring_index 并清缓存。
        affected =
          for rx <- bsr(x - 1, 6)..bsr(x + 1, 6),
              ry <- bsr(y - 1, 6)..bsr(y + 1, 6),
              rz <- bsr(z - 1, 6)..bsr(z + 1, 6),
              r = {rx, ry, rz},
              ShardBounds.owns_l0_region?(acc.shard_bounds, r) do
            r
          end

        Enum.reduce(affected, acc, fn local_region, s ->
          local = Payload.local(local_region, cell)
          ring_index =
            Map.update(s.halo.ring_index, local_region, %{local => value}, &Map.put(&1, local, value))

          s = put_in(s.halo.ring_index, ring_index)
          Payloads.cache_delete(s, {0, local_region})
        end)
      end)
    else
      state
    end
  end

  @doc "幂等接收来自邻片的跨缝热通量（热传导 / 热辐射），重复 `flux_id` 不双算。"
  @spec apply_heat_flux(map(), term(), {integer(), integer(), integer()}, number(), number()) ::
          {{:ok, :applied | :replayed} | {:error, atom()}, map()}
  def apply_heat_flux(state, flux_id, target_cell, delta_j, _source_temp_k) do
    cond do
      not ShardBounds.owns_cell?(state.shard_bounds, target_cell) ->
        {{:error, :outside_shard}, state}

      Map.has_key?(state.halo.receipts, {:heat, flux_id}) ->
        {{:ok, :replayed}, state}

      not is_number(delta_j) ->
        {{:error, :invalid_heat_flux}, state}

      true ->
        state = put_in(state.halo.receipts[{:heat, flux_id}], true)
        state = update_in(state.halo.heat_ledger[target_cell], &((&1 || 0.0) + delta_j * 1.0))
        state = apply_thermal_delta(state, target_cell, delta_j * 1.0)
        {{:ok, :applied}, state}
    end
  end

  defp apply_thermal_delta(%{thermal: nil} = state, _cell, _delta_j), do: state

  defp apply_thermal_delta(%{properties: %{materials: mats}} = state, cell, delta_j) do
    case cell_value(state, 0, cell) do
      {:ok, {mat, _}, state} ->
        case Map.get(mats, mat) do
          %{"heat_capacity_per_macro" => cap} when is_number(cap) and cap > 0 ->
            ambient = state.thermal.config["ambient_kelvin"]
            key = {0, cell}

            existing =
              Map.get(state.damage, key, %{
                granularity: 0,
                cell: cell,
                material: mat,
                hp: Map.get(mats[mat], "max_hp_per_macro", 100.0) * 1.0,
                max_hp: Map.get(mats[mat], "max_hp_per_macro", 100.0) * 1.0,
                temperature_kelvin: ambient,
                digest: state.properties.digest,
                seq: state.seq,
                request_id: 0
              })

            t0 = Map.get(existing, :temperature_kelvin, ambient)
            next_t = max(1.0, t0 + delta_j / cap)
            updated = Map.put(existing, :temperature_kelvin, next_t)
            next = put_in(state.damage[key], updated)
            VoxelRegion.World.Thermal.touch(next, [updated])

          _ ->
            state
        end

      _ ->
        state
    end
  end

  defp apply_thermal_delta(state, _cell, _delta_j), do: state

  @doc """
  源分片发起跨缝液体转移：从 `from_cell` 扣减 `units` 并按比例转移相态焓 `enthalpy_j`，
  挂账于 `pending_liquid[flux_id]` 并向邻片异步投递 `{:halo_liquid_transfer, ...}`。
  """
  @spec send_liquid_transfer(
          map(),
          pid() | atom(),
          term(),
          {integer(), integer(), integer()},
          {integer(), integer(), integer()},
          pos_integer(),
          pos_integer()
        ) :: {{:ok, map()} | {:error, atom()}, map()}
  def send_liquid_transfer(state, peer, flux_id, from_cell, to_cell, material, units)
      when is_integer(units) and units > 0 do
    cond do
      not ShardBounds.owns_cell?(state.shard_bounds, from_cell) ->
        {{:error, :outside_shard}, state}

      Map.has_key?(state.halo.pending_liquid, flux_id) ->
        {{:ok, %{flux_id: flux_id, replayed: true}}, state}

      true ->
        have = Map.get(state.liquid_units, from_cell, 0)

        if have < units do
          {{:error, :insufficient_liquid}, state}
        else
          {cell_enthalpy, state} = cell_phase_energy(state, from_cell)
          moved_enthalpy = if have > 0, do: cell_enthalpy * (units / have), else: 0.0
          rem_units = have - units
          rem_enthalpy = max(0.0, cell_enthalpy - moved_enthalpy)

          state = update_cell_liquid(state, from_cell, material, rem_units, rem_enthalpy)

          pending = %{
            from_cell: from_cell,
            to_cell: to_cell,
            material: material,
            units: units,
            enthalpy_j: moved_enthalpy
          }

          state = put_in(state.halo.pending_liquid[flux_id], pending)

          send(
            peer,
            {:halo_liquid_transfer, flux_id, self(), from_cell, to_cell, material, units,
             moved_enthalpy}
          )

          {{:ok, %{flux_id: flux_id, units: units, enthalpy_j: moved_enthalpy, replayed: false}},
           state}
        end
    end
  end

  @doc "目标分片按 `flux_id` 幂等接收跨缝液体质量与相态焓；目标格被堵或满容时显式拒收。"
  @spec receive_liquid_transfer(
          map(),
          term(),
          pid(),
          {integer(), integer(), integer()},
          {integer(), integer(), integer()},
          pos_integer(),
          pos_integer(),
          float()
        ) :: map()
  def receive_liquid_transfer(
        state,
        flux_id,
        from_pid,
        _from_cell,
        to_cell,
        material,
        units,
        enthalpy_j
      ) do
    cond do
      Map.has_key?(state.halo.receipts, {:liquid, flux_id}) ->
        send(from_pid, {:halo_liquid_ack, flux_id, :ok})
        state

      not ShardBounds.owns_cell?(state.shard_bounds, to_cell) ->
        send(from_pid, {:halo_liquid_ack, flux_id, {:rejected, :outside_shard}})
        state

      true ->
        capacity = liquid_capacity(state)

        case cell_value(state, 0, to_cell) do
          {:ok, {existing_mat, _}, state} when existing_mat in [0, material] ->
            have = Map.get(state.liquid_units, to_cell, 0)

            if have + units <= capacity do
              {prev_e, state} = cell_phase_energy(state, to_cell)

              state =
                state
                |> update_cell_liquid(to_cell, material, have + units, prev_e + enthalpy_j)
                |> put_in([:halo, :receipts, {:liquid, flux_id}], true)

              send(from_pid, {:halo_liquid_ack, flux_id, :ok})
              state
            else
              send(from_pid, {:halo_liquid_ack, flux_id, {:rejected, :cell_full}})
              state
            end

          {:ok, _, state} ->
            send(from_pid, {:halo_liquid_ack, flux_id, {:rejected, :blocked}})
            state

          {:error, _, state} ->
            send(from_pid, {:halo_liquid_ack, flux_id, {:rejected, :missing_cell}})
            state
        end
    end
  end

  @doc "源分片处理邻片的液体接收回执：确认则销账，拒收则原样全额退回质量与相态焓。"
  @spec ack_liquid_transfer(map(), term(), :ok | {:rejected, atom()}) :: map()
  def ack_liquid_transfer(state, flux_id, :ok) do
    update_in(state.halo.pending_liquid, &Map.delete(&1, flux_id))
  end

  def ack_liquid_transfer(state, flux_id, {:rejected, _reason}) do
    case Map.pop(state.halo.pending_liquid, flux_id) do
      {nil, _} ->
        state

      {%{from_cell: cell, material: material, units: units, enthalpy_j: enthalpy_j}, rest} ->
        have = Map.get(state.liquid_units, cell, 0)
        {prev_e, state} = cell_phase_energy(state, cell)

        state
        |> put_in([:halo, :pending_liquid], rest)
        |> update_cell_liquid(cell, material, have + units, prev_e + enthalpy_j)
    end
  end

  @doc "跨缝投射物移交：源片从 `thermal.structures` 摘除飞行体并异步交给邻片继续飞行。"
  @spec handoff_projectile(map(), term(), term(), pid() | atom()) ::
          {{:ok, :handed_off} | {:error, atom()}, map()}
  def handoff_projectile(%{thermal: nil} = state, _handoff_id, _structure_id, _peer),
    do: {{:error, :unknown_projectile}, state}

  def handoff_projectile(state, handoff_id, structure_id, peer) do
    structures = Map.get(state.thermal, :structures, %{})

    case Map.pop(structures, structure_id) do
      {nil, _} ->
        {{:error, :unknown_projectile}, state}

      {entry, rest} ->
        send(peer, {:halo_projectile_handoff, handoff_id, structure_id, entry})
        {{:ok, :handed_off}, put_in(state.thermal[:structures], rest)}
    end
  end

  @doc "目标分片按 `handoff_id` 幂等接管邻片移交的飞行投射物，并唤醒投射物驱动拍。"
  @spec receive_projectile(map(), term(), term(), map()) :: map()
  def receive_projectile(%{thermal: nil} = state, _handoff_id, _structure_id, _entry), do: state

  def receive_projectile(state, handoff_id, structure_id, entry) do
    if Map.has_key?(state.halo.receipts, {:projectile, handoff_id}) do
      state
    else
      structures = Map.put(Map.get(state.thermal, :structures, %{}), structure_id, entry)

      state
      |> put_in([:halo, :receipts, {:projectile, handoff_id}], true)
      |> put_in([:thermal, :structures], structures)
      |> Projectiles.wake()
    end
  end

  @doc "判断坐标是否落入某个邻片，若是则返回对应邻片 `{peer_id, peer_pid}`。"
  @spec peer_for_cell(map(), {integer(), integer(), integer()}) ::
          {:ok, String.t(), pid() | atom()} | :none
  def peer_for_cell(%{halo: %{peers: peers}}, cell) when map_size(peers) > 0 do
    case Enum.find(peers, fn {_id, %{bounds: b}} -> ShardBounds.owns_cell?(b, cell) end) do
      {peer_id, %{pid: pid}} -> {:ok, peer_id, pid}
      nil -> :none
    end
  end

  def peer_for_cell(_state, _cell), do: :none

  defp cell_phase_energy(state, cell) do
    e =
      case Map.get(state.damage, {0, cell}) do
        %{phase_energy_j: val} when is_number(val) -> val * 1.0
        _ -> 0.0
      end

    {e, state}
  end

  defp update_cell_liquid(state, cell, material, next_units, next_enthalpy) do
    next_mat = if next_units > 0, do: material, else: 0

    state =
      state
      |> put_liquid(%{cell => next_units})
      |> Edits.put_overlay(0, cell, {next_mat, Skins.uniform(next_mat)})

    key = {0, cell}

    damage =
      if next_units > 0 and next_enthalpy > 0.0 do
        base =
          Map.get(state.damage, key, %{
            granularity: 0,
            cell: cell,
            material: material,
            hp: 100.0,
            max_hp: 100.0,
            digest: if(state.properties, do: state.properties.digest, else: <<0::256>>),
            seq: state.seq,
            request_id: 0
          })

        Map.put(state.damage, key, Map.merge(base, %{material: material, phase_energy_j: next_enthalpy}))
      else
        case Map.get(state.damage, key) do
          nil -> state.damage
          row -> Map.put(state.damage, key, Map.delete(row, :phase_energy_j))
        end
      end

    %{state | damage: damage}
  end

  @doc "查询当前分片中某宏格的 `{units, phase_energy_j}`（供守恒校验与观测）。"
  @spec liquid_cell_state(map(), {integer(), integer(), integer()}) :: {non_neg_integer(), float()}
  def liquid_cell_state(state, cell) do
    units = Map.get(state.liquid_units, cell, 0)
    {e, _} = cell_phase_energy(state, cell)
    {units, e}
  end
end
