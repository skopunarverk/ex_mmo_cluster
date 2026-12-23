defmodule VoxelRegion.World.Halo do
  @moduledoc """
  水平扩展决策稿 D3（Slice 3）：相邻 `WorldShard` 之间 1-region（64 m）只读 Halo 与跨缝物理边界裁决。

  正交职责与守恒不变量：
  1. **1-Region 只读 Halo 与 `66³` 载荷邻环**：分片内最外圈 1 层 L0 区域变化时异步推送给相邻分片，
     接收片仅存于派生内存索引 `halo_ring_index`（不落本片 DB），使本片边界 `66³` VXR4 载荷邻环无缝反映邻片最新格；
  2. **跨缝热传导/热辐射通量**：以唯一 `flux_id` 幂等注入目标格热能，重放零双算；
  3. **跨缝液体质量与相态焓守恒转移**：源片先扣减 `units` 与对应 `enthalpy_j` 并登记挂账，邻片按 `flux_id` 幂等接纳；
     目标格阻挡或满容时显式拒收，源片收到拒收回执后全额退回质量与焓，严格零损耗；
  4. **跨缝投射物移交**：源片冻结，邻片准备，源片提交移出，邻片按 `handoff_id` 幂等接管。
  """

  require Logger
  alias VoxelRegion.World.{HeatCommit, MagicAdmission, ProfileGate, Structures}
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
      pending_projectiles: %{},
      prepared_projectiles: %{},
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

  @prepare_ms 3000
  @query_ms 500

  # 预备项不是可见出生，不消耗世界 seq。复用 OverlayLog 的单份原子检查点。
  # 先写预备再 ACK，先写接纳事务再删预备。两写之间退出时以热事务收据裁决。
  @doc "恢复预备项，旧进程及定时器身份不落盘。"
  def restore(%{shard_bounds: nil} = state), do: state
  def restore(%{thermal: nil} = state), do: state

  def restore(%{log: {backend, handle}} = state) do
    case backend.replay(VoxelRegion.OverlayLog.projectile_handle(handle)) do
      [] ->
        state

      [%{prepared_projectiles: saved}] ->
        Enum.reduce(saved, state, fn {key, entry}, s ->
          if received?(s, key) do
            s
          else
            stage(s, key, nil, Structures.restore_prepared(entry, s))
          end
        end)
    end
  end

  defp checkpoint(%{log: {backend, handle}}, items) do
    records = Map.new(items, fn {key, p} -> {key, Structures.to_record(p.entry)} end)

    backend.checkpoint(VoxelRegion.OverlayLog.projectile_handle(handle), %{
      seq: 0,
      entries: [],
      coarse: [],
      prepared_projectiles: records
    })
  rescue
    e in File.Error ->
      Logger.error("voxel_projectile_checkpoint_failed reason=#{Exception.message(e)}")
      {:error, :projectile_checkpoint_failed}
  end

  defp stage(state, {src, _, _} = key, source, entry) do
    item = %{source: source, entry: entry, timer: schedule_query(key)}

    if source == nil and is_map_key(state.halo.peers, src) do
      send(state.halo.peers[src].pid, {:halo_projectile_decision, key, self()})
    end

    put_in(state.halo.prepared_projectiles[key], item)
  end

  defp schedule_query(key), do: Process.send_after(self(), {:halo_projectile_query, key}, @query_ms)

  @doc "已提交的源决定投影，未确认项和最近一次确认可查。"
  def commits(state) do
    for {key, {peer, :committed, _}} <- decisions(state), into: %{}, do: {key, peer}
  end

  defp decisions(%{thermal: nil}), do: %{}
  defp decisions(state), do: Map.get(state.thermal, :projectile_decisions, %{})

  @doc "只在源段无接触后冻结。移交期间保留原结构，飞行和热拍不再消费它。"
  def transfer(state, id, cell, front) do
    entry = state.thermal.structures[id]

    case peer_for_cell(state, cell) do
      {:ok, peer_id, peer} ->
        key = {state.shard_id, id, state.seq + 1}
        ref = :erlang.monitor(:process, peer, [{:tag, :halo_projectile_down}])

        timer =
          Process.send_after(self(), {:halo_projectile_ack, key, {:rejected, :prepare_timeout}}, @prepare_ms)

        pending = %{peer: peer, peer_id: peer_id, entry: entry, monitor: ref, timer: timer}
        request = Map.put(entry, :border, {state.shard_bounds, front})
        send(peer, {:halo_projectile_prepare, key, self(), cell, request})

        state
        |> put_in([:halo, :pending_projectiles, key], pending)
        |> put_in([:thermal, :structures, id, :handoff], key)

      :none ->
        stop(state, id, :no_peer)
    end
  end

  @doc "准备中的邻片退出时由源片终止；提交后监视器已撤销。"
  def down(state, ref, reason) do
    case Enum.find(state.halo.pending_projectiles, fn {_, p} -> p.monitor == ref end) do
      {key, _} -> decide(state, key, {:rejected, reason})
      nil -> state
    end
  end

  @doc "重复准备不再依赖入口页驻留。"
  def prepared?(state, key), do: is_map_key(state.halo.prepared_projectiles, key) or received?(state, key)

  defp received?(state, {src, _, cut} = key) do
    cut <= (get_in(state, [:thermal, :projectile_floor, src]) || 0) or
      get_in(state, [:thermal, :projectile_receipts, key]) == true
  end

  @doc "准备仅预留飞行名额，不产生结构出生或能量入账。"
  def prepare(state, {src, id, _} = key, source, cell, request) do
    if prepared?(state, key) do
      send(source, {:halo_projectile_ack, key, {:ok, :prepared}})
      state
    else
      {{bounds, front}, entry} = Map.pop(request, :border, {nil, []})

      with :ok <- ProfileGate.admit(state.world_profile, {:halo_projectile_prepare, key, source, cell, entry}),
           true <- ShardBounds.owns_cell?(state.shard_bounds, cell) or {:error, :outside_shard},
           true <- state.thermal != nil or {:error, :thermal_disabled},
           true <- transferable?(entry, id) or {:error, :invalid_projectile},
           {:ok, state} <- Projectiles.readable_regions(state, [Spatial.region_of(cell)]),
           {:clear, state} <- inspect_border(state, front),
           :ok <- MagicAdmission.admit_flight(state, entry),
           :ok <- checkpoint(state, Map.put(state.halo.prepared_projectiles, key, %{entry: entry})) do
        state = if bounds, do: put_in(state.halo.peers[src], %{pid: source, bounds: bounds}), else: state
        state = stage(state, key, source, entry)
        send(source, {:halo_projectile_ack, key, {:ok, :prepared}})
        state
      else
        {:error, reason} -> reject(state, key, source, reason)
        {:error, reason, state} -> reject(state, key, source, reason)
        {:hit, t, point, state} -> reject(state, key, source, {:border_hit, t, point})
      end
    end
  end

  defp transferable?(%{body: %{flight: %{age_s: _}} = body, structure: %{id: id}} = entry, id),
    do:
      not is_map_key(body, :infowave) and not is_map_key(entry, :delivery) and
        Map.get(entry, :feeds, %{}) == %{}

  defp transferable?(_, _), do: false

  @doc "准备或装页失败显式回拒。"
  def reject(state, key, source, reason) do
    send(source, {:halo_projectile_ack, key, {:rejected, reason}})
    state
  end

  @doc "源片唯一决定点。先持久化移出或中止，随后才能投递决定。"
  def decide(state, {_, id, _} = key, result) do
    case Map.pop(state.halo.pending_projectiles, key) do
      {nil, _} ->
        state

      {p, rest} ->
        Process.demonitor(p.monitor, [:flush])
        Process.cancel_timer(p.timer)
        state = put_in(state.halo.pending_projectiles, rest)
        decision = if result == {:ok, :prepared}, do: :committed, else: :aborted

        # 无在途项且无提交决定始终解释为中止，因此旧中止只需保留最近一笔诊断。
        history =
          Map.reject(decisions(state), fn {_, {peer, status, _}} ->
            peer == p.peer_id and status == :aborted
          end)

        state =
          put_in(
            state.thermal[:projectile_decisions],
            Map.put(history, key, {p.peer_id, decision, decision == :aborted})
          )

        next =
          case result do
            {:ok, :prepared} ->
              energy = Structures.stored_mj(%{id => p.entry})

              state
              |> update_in([:thermal, :structure_transfer_out_mj], &((&1 || 0) + energy))
              |> update_in([:thermal, :structures], &Map.delete(&1, id))
              |> HeatCommit.thermal_commit([], %{structures: %{id => nil}})

            {:rejected, {:border_hit, t, point}} ->
              {state, extra} = Structures.land(state, id, t, point, :halo)
              HeatCommit.thermal_commit(state, [], extra)

            {:rejected, reason} ->
              stop(state, id, reason)
          end

        Logger.info(
          "voxel_projectile_decision key=#{inspect(key)} target=#{p.peer_id} decision=#{decision} seq=#{next.seq}"
        )

        decision(next, key, p.peer)
    end
  end

  defp stop(state, id, reason) do
    Logger.warning("voxel_structure_out_of_domain sid=#{inspect(id)} reason=#{inspect(reason)}")
    {state, extra} = Structures.dissipate(state, id, :out_of_domain)
    HeatCommit.thermal_commit(state, [], extra)
  end

  @doc "重新注册后向恢复的源片查询决定。"
  def register(state, peer_id, peer) do
    for {{^peer_id, _, _} = key, _} <- state.halo.prepared_projectiles do
      send(peer.pid, {:halo_projectile_decision, key, self()})
    end

    # 若确认发出前任一端重启，重新登记时补交尚未被水位覆盖的接收确认。
    if through = get_in(state, [:thermal, :projectile_floor, peer_id]) do
      send(peer.pid, {:halo_projectile_confirm, {:through, state.shard_id, through}, self()})
    end

    for {{^peer_id, _, _} = key, true} <- get_in(state, [:thermal, :projectile_receipts]) || %{} do
      send(peer.pid, {:halo_projectile_confirm, key, self()})
    end

    put_in(state.halo.peers[peer_id], peer)
  end

  @doc "预备期间只查决定。源处于 pending 时继续等下一次查询，不重发预备。"
  def query(state, {src, _, _} = key) do
    case state.halo.prepared_projectiles[key] do
      nil ->
        state

      p ->
        source = get_in(state, [:halo, :peers, src, :pid]) || p.source
        if source, do: send(source, {:halo_projectile_decision, key, self()})
        put_in(state.halo.prepared_projectiles[key].timer, schedule_query(key))
    end
  end

  @doc "仅重放既有决定。源冷启不恢复冻结，因此无决定且无挂账即中止。"
  def decision(state, key, target) do
    cond do
      match?({_, :committed, _}, decisions(state)[key]) -> send(target, {:halo_projectile_commit, key})
      not is_map_key(state.halo.pending_projectiles, key) -> send(target, {:halo_projectile_abort, key})
      true -> :ok
    end

    state
  end

  @doc "只消费一次预备，等待中的预备不占本地结构身份。"
  def finish(state, {src, _, _} = key, decision) do
    {p, rest} = Map.pop(state.halo.prepared_projectiles, key)

    state =
      if p do
        Process.cancel_timer(p.timer)
        state = if decision == :commit, do: arrive(state, key, p.entry), else: state
        :ok = checkpoint(state, rest)
        put_in(state.halo.prepared_projectiles, rest)
      else
        state
      end

    source = get_in(state, [:halo, :peers, src, :pid]) || (p && p.source)

    if source && state.thermal != nil && (decision == :abort or received?(state, key)),
      do: send(source, {:halo_projectile_confirm, key, self()})

    state
  end

  defp arrive(state, key, entry) do
    tick = Structures.commit_tick(state)
    id = {state.seq + 1, 0}
    entry = update_in(entry.structure, &%{&1 | id: id, born_tick: min(tick, &1.born_tick), last_tick: tick})
    energy = Structures.stored_mj(%{id => entry})
    record = Structures.record(entry.body, entry.wire, 1)

    state
    |> update_in([:thermal, :projectile_receipts], &Map.put(&1 || %{}, key, true))
    |> update_in([:thermal, :structure_transfer_in_mj], &((&1 || 0) + energy))
    |> put_in([:thermal, :active], true)
    |> update_in([:thermal, :structures], &Map.put(&1 || %{}, id, entry))
    |> HeatCommit.thermal_commit([], %{structures: %{id => record}})
    |> Projectiles.wake()
  end

  @doc "对端已落盘才推进回收水位；同 cut 尚有缺口时不能越过。保留每个邻片最近的可查决定。"
  def confirm(state, {:through, peer, through}, target) do
    # 源在收到确认后、下一笔热事务前退出时，目标可能已经压缩了对应收据。
    for {{_, _, cut} = key, {^peer, _, false}} <- decisions(state), cut <= through, reduce: state do
      s -> confirm(s, key, target)
    end
  end

  def confirm(state, key, target) do
    case decisions(state)[key] do
      nil ->
        state

      {peer, result, _} ->
        all = Map.put(decisions(state), key, {peer, result, true})
        open = for {{_, _, cut}, p} <- state.halo.pending_projectiles, p.peer_id == peer, do: cut
        waiting = for {{_, _, cut}, {^peer, _, false}} <- all, do: cut
        through = Enum.min(open ++ waiting, fn -> state.seq + 1 end) - 1
        done = for {k, {^peer, _, true}} <- all, do: k
        latest = Enum.max_by(done, &elem(&1, 2), fn -> nil end)
        send(target, {:halo_projectile_retire, state.shard_id, through})
        put_in(state.thermal[:projectile_decisions], Map.drop(all, done -- [latest]))
    end
  end

  @doc "已确认前缀仅留一个单调水位，迟到的旧 prepare 或 commit 不能再次接管。"
  def retire(state, src, through) do
    state
    |> update_in(
      [:thermal, :projectile_floor],
      &Map.update(&1 || %{}, src, through, fn prev -> max(prev, through) end)
    )
    |> update_in(
      [:thermal, :projectile_receipts],
      &Map.reject(&1 || %{}, fn
        {{^src, _, cut}, _} -> cut <= through
        _ -> false
      end)
    )
  end

  @doc "逐弹保留单格邻环的接触序列和首个环外时刻。中心是否越缝不改变可查询前缀。"
  def frontier(bounds, segments, radius) do
    contacts =
      for {t0, t1, a, b} <- segments,
          not ShardBounds.contains_sweep?(bounds, a, b, radius),
          {f, cell} <- VoxelRegion.Magic.Semblance.border_cells(bounds, a, b, radius) do
        {t0 + (t1 - t0) * f, VoxelRegion.Magic.Semblance.interpolate(a, b, f), cell}
      end

    {prefix, rest} =
      contacts
      |> Enum.sort()
      |> Enum.uniq_by(&elem(&1, 2))
      |> Enum.split_while(fn {_, _, {x, _, z} = cell} ->
        {i, _, k} = ShardBounds.nearest_cell(bounds, cell)
        max(abs(x - i), abs(z - k)) <= 1
      end)

    case rest do
      [] -> {prefix, nil}
      [{t, _, _} | _] -> {prefix, {:domain, t, :outside_halo}}
    end
  end

  @doc "整个投射物采样任务按目标进程合并只读请求。跨片只传去重后的 XYZ 格，不传弹体时序。"
  def sample_borders(state, fronts) do
    cells = for {_, {prefix, _}} <- fronts, {_, _, cell} <- prefix, uniq: true, do: cell
    routes = for cell <- cells, {:ok, _, peer} <- [peer_for_cell(state, cell)], do: {peer, cell}

    routes
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.reduce(%{}, fn {peer, cells}, acc ->
      Map.merge(acc, sample_peer(peer, cells))
    end)
  end

  defp sample_peer(peer, cells) do
    case VoxelRegion.World.PageLoad.call(peer, {:halo_projectile_border, cells}, @prepare_ms) do
      {:ok, occupancy} -> occupancy
      {:error, _} = error -> Map.new(cells, &{&1, error})
    end
  catch
    :exit, {:timeout, _} -> Map.new(cells, &{&1, :timeout})
    :exit, reason -> Map.new(cells, &{&1, {:error, {:halo_unavailable, reason}}})
  end

  @doc "逐格返回权威占用或明确的不可读原因，单格未知不改变同批其他格的语义。"
  def read_border(state, cells) do
    Enum.reduce(cells, {%{}, state}, fn cell, {occupancy, s} ->
      {value, s} = border_cell(s, cell)
      {Map.put(occupancy, cell, value), s}
    end)
  end

  defp border_cell(state, cell) do
    cond do
      not ShardBounds.owns_cell?(state.shard_bounds, cell) ->
        {{:error, :outside_shard}, state}

      is_map_key(state.refined, cell) or VoxelRegion.World.Fine.solid_reserved?(state, cell) ->
        {{:error, :refined_halo}, state}

      true ->
        case cell_value(state, 0, cell) do
          {:ok, {m, _}, s} -> {MmoContracts.VoxelMaterialCatalog.blocks_movement?(m), s}
          {:error, reason, s} -> {{:error, reason}, s}
        end
    end
  end

  defp inspect_border(state, front) do
    Enum.reduce_while(front, {:clear, state}, fn {t, point, cell}, {:clear, s} ->
      case border_cell(s, cell) do
        {false, s} -> {:cont, {:clear, s}}
        {true, s} -> {:halt, {:hit, t, point, s}}
        {{:error, reason}, s} -> {:halt, {:error, reason, s}}
      end
    end)
  end

  @doc "按每枚弹自身的首触时序取第一个实体或未知，前缀全空才考虑环外事件。"
  def border_hit(state, {prefix, edge}, occupancy, cut) do
    Enum.find_value(prefix, edge, fn {t, point, cell} ->
      case Map.get(occupancy, cell) do
        true ->
          {:terrain, t, point, :halo}

        false ->
          nil

        {:error, reason} ->
          {:domain, t, reason}

        missing ->
          region = state.shard_bounds |> ShardBounds.nearest_cell(cell) |> Spatial.region_of()
          cached = ring_overrides(state, 0, region)[Payload.local(region, cell)]

          cond do
            cached != nil and MmoContracts.VoxelMaterialCatalog.blocks_movement?(elem(cached, 0)) ->
              {:terrain, t, point, :halo}

            missing == :timeout and cut != nil and edge == nil ->
              {:verify, t, prefix}

            true ->
              {:domain, t, :missing_halo}
          end
      end
    end)
  end

  @doc "判断坐标是否落入某个邻片，若是则返回对应邻片 `{peer_id, peer_pid}`。"
  @spec peer_for_cell(map(), {integer(), integer(), integer()}) ::
          {:ok, String.t(), pid() | atom()} | :none
  def peer_for_cell(%{halo: %{peers: peers}}, cell) when map_size(peers) > 0 do
    case Enum.find(peers, fn {_id, %{bounds: b}} -> ShardBounds.owns_cell?(b, cell) end) do
      {peer_id, %{pid: name}} ->
        case GenServer.whereis(name) do
          nil -> :none
          pid -> {:ok, peer_id, pid}
        end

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
