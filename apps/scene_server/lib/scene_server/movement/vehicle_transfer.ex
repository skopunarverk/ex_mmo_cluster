defmodule SceneServer.Movement.VehicleTransfer do
  @moduledoc "整船先在邻区预留不可见船号和碰撞流，窗口就绪才封口。"
  alias SceneServer.Movement.{Authority, VehicleWindow}
  alias SceneServer.Vehicles
  alias VoxelRegion.Vehicle
  require Logger

  @doc "碰撞后才按船体原点选择权威区，保留已确认域内的最后位置。"
  def advance(s, e, vehicle) do
    pos = vehicle.sim.state.pos

    if Authority.contains?(pos, s.config.authority) do
      %{e | vehicle: vehicle}
    else
      target =
        Enum.find(
          s.config.neighbours ++ s.config.transfer_targets,
          &Authority.contains?(pos, &1.authority)
        )

      stopped = stop(e, vehicle)
      cids = Vehicles.riders(e)

      if target && target[:combat_scene] && crew_ready?(s, cids) do
        # Gate 的 Ready 定时器从封口才开始。等目标窗口期间以 Scene 准备调用的时限为界。
        ref = make_ref()
        timer = Process.send_after(self(), {:ship_reservation_timeout, e.id, ref}, 25_000)

        group = %{
          ref: ref,
          timer: timer,
          source: self(),
          id: e.id,
          target: target.combat_scene,
          scene_id: target.scene_id,
          cids: cids,
          phase: :reserving,
          cut_tick: nil
        }

        candidate = %{e | vehicle: vehicle, trajectories: %{}, boarding: %{}}
        send(group.target, {:reserve_ship, group, candidate})
        %{stopped | transfer: Map.put(group, :monitor, Process.monitor(group.target))}
      else
        stopped
      end
    end
  end

  defp stop(e, vehicle) do
    st = vehicle.sim.state
    stopped = Vehicle.Hull.stop(st, e.vehicle.sim.state)
    passengers = Enum.map(st.passengers, &Vehicle.Simulator.attach(%{state: stopped}, &1))
    %{e | vehicle: put_in(vehicle.sim.state, %{stopped | passengers: passengers})}
  end

  defp crew_ready?(s, cids) do
    Enum.all?(cids, fn cid ->
      case s.characters[s.character_ids[cid]] do
        %{gate: gate, session: session, observation: %{dialogue_available: true}} ->
          gate != nil and is_pid(session)

        _ ->
          false
      end
    end)
  end

  @doc "预留不进入活跃船表，域内冲突由目标的单调编号消解。"
  def reserve(s, g, e) do
    if s.initialized and s.failure == nil and
         Authority.contains?(e.vehicle.sim.state.pos, s.config.authority) and
         (s.config.streaming_radius > 0 or VehicleWindow.ready?(s, e)) and
         not Enum.any?(g.cids, fn cid -> Map.has_key?(s.character_ids, cid) end) do
      id = s.vehicles.next_id
      e = %{e | id: id}
      r = %{group: g, entry: e, ready: false, monitor: Process.monitor(g.source)}

      s
      |> put_in([:vehicles, :next_id], id + 1)
      |> put_in([:vehicle_reservations, g.ref], r)
      |> VehicleWindow.open(e)
    else
      send(g.source, {:abort_ship, g})
      s
    end
  end

  @doc "预留的初始窗口在 Scene 步首安装后通知源区。"
  def ready(s) do
    Enum.reduce(s.vehicle_reservations, s, fn {ref, r}, acc ->
      if not r.ready and VehicleWindow.ready?(acc, r.entry) do
        riders =
          Map.new(r.entry.vehicle.sim.state.passengers, fn p ->
            {Vehicles.rider_cid(p), {p.world_pos, p.world_vel}}
          end)

        send(r.group.source, {:ship_ready, r.group, riders})
        put_in(acc.vehicle_reservations[ref].ready, true)
      else
        acc
      end
    end)
  end

  @doc "先将全员交给 Session 登记，确保首个 Gate 收到通知前取消已有归属。"
  def seal(s, g, riders) do
    case s.vehicles.entries[g.id] do
      %{transfer: %{ref: ref} = pending} when ref == g.ref ->
        cond do
          g.cids == [] ->
            registered(s, pending, riders)

          crew_ready?(s, g.cids) ->
            identities = Map.take(s.character_ids, g.cids)
            session = s.characters[identities[hd(g.cids)]].session
            group = Map.merge(pending, %{session: session, identities: identities})
            send(session, {:register_ship, group, riders})
            put_in(s.vehicles.entries[g.id].transfer, group)

          true ->
            abort(s, pending)
        end

      _ ->
        s
    end
  end

  @doc "登记回执之后取当前公共拍，沿 Scene 到 Player 的时间线顺序封口。"
  def registered(s, g, riders) do
    case s.vehicles.entries[g.id] do
      %{transfer: ^g} ->
        Process.cancel_timer(g.timer)
        group = %{g | phase: :transferring, cut_tick: s.tick}

        Logger.info(
          "vehicle_transfer_cut id=#{g.id} cut_tick=#{s.tick} target=#{g.scene_id} riders=#{length(g.cids)}"
        )

        for cid <- g.cids do
          send(s.characters[g.identities[cid]].player, {:vehicle_cut, group, riders[cid]})
        end

        if g.cids == [], do: s.vehicle_commit.(group)
        put_in(s.vehicles.entries[g.id].transfer, group)

      _ ->
        s
    end
  end

  @doc "本地成员离场或预留失败。决定前通知登记者清空等待者。"
  def abort(s, g) do
    case s.vehicles.entries[g.id] do
      %{transfer: %{ref: ref} = pending} when ref == g.ref and self() == g.source ->
        if pending[:session], do: send(pending.session, {:abort_ship, pending})
        send(g.target, {:abort_ship, g})
        release(s, pending)

      _ ->
        release(s, g)
    end
  end

  @doc "按组引用撤销本端。过期的定时器及对端回执不能碰新一代船。"
  def release(s, g) when g.source == self() do
    case s.vehicles.entries[g.id] do
      %{transfer: %{ref: ref} = pending} when ref == g.ref ->
        Process.cancel_timer(pending.timer)
        Process.demonitor(pending.monitor, [:flush])

        for {_, identity} <- Map.get(pending, :identities, %{}), c = s.characters[identity] do
          send(c.player, {:ship_cancelled, ref, s.tick})
        end

        put_in(s.vehicles.entries[g.id].transfer, nil)

      _ ->
        s
    end
  end

  def release(s, g) do
    case Map.pop(s.vehicle_reservations, g.ref) do
      {nil, _} ->
        s

      {r, rest} ->
        Process.demonitor(r.monitor, [:flush])
        VehicleWindow.close(%{s | vehicle_reservations: rest}, r.entry.id)
    end
  end
end
