defmodule VoxelRegion.CollisionStream do
  @moduledoc "角色连接的有序 canonical 来源；跨 Scene 移交只切换接收者，不重建订阅。"
  use GenServer
  require Logger
  alias VoxelRegion.{FloatingIslandSeam, ShardRouter, World}

  @doc "建立随 Gate 存活的 canonical 来源，异步准备首次窗口；可选携带活跃浮空岛只读碰撞叠加源。"
  def start(authority, gate, owner, box, floating_island \\ nil),
    do: GenServer.start(__MODULE__, {authority, gate, owner, box, floating_island})

  @doc "动态更新活跃浮空岛锚点/世界引用（换泊时由 Player 调用，零重建流进程）。"
  def set_floating_island(stream, floating_island),
    do: GenServer.cast(stream, {:set_floating_island, self(), floating_island})

  @doc "当前 Player 请求新窗口，同时携带其当前／未来／请求中的完整窗口集合。"
  def window(stream, box, windows), do: GenServer.cast(stream, {:window, self(), box, windows})
  @doc "Player 实际消费窗口后发布剩余集合；消息接收 ACK 不承担此语义。"
  def set_simulation_windows(stream, windows),
    do: GenServer.cast(stream, {:simulation_windows, self(), windows})

  @doc "移交 cut 导出前排空同一 Player 已发送的请求；只等流接纳，不等待 World 或快照。"
  def synchronize(stream), do: GenServer.call(stream, :synchronize, 300_000)
  @doc "接收者接纳事件后释放已交付的消息缓冲。"
  def acknowledge(stream, cursor), do: GenServer.cast(stream, {:ack, self(), cursor})
  @doc "切换角色 owner，由同一来源按序重放切点后的事件。"
  def attach(stream, owner, cursor, windows),
    do: GenServer.call(stream, {:attach, owner, cursor, windows})

  @doc "按 canonical 米坐标计算完整三维 L0 tile 窗口。"
  def box(position, radius) do
    extent = MmoContracts.Voxel.Payload.extent() - 2
    center = position |> Tuple.to_list() |> Enum.map(&floor(&1 / extent))

    {List.to_tuple(Enum.map(center, &(&1 - radius))),
     List.to_tuple(Enum.map(center, &(&1 + radius + 1)))}
  end

  @decel_mps2 60.0

  @doc "低速沿用四分之一 tile 的滞回带。"
  def box(position, radius, current), do: box(position, {0.0, 0.0, 0.0}, radius, current, [])

  @doc "以制动后剩余时间选择最紧迫的一轴，只提交完整包络可进入的相邻窗。"
  def box(position, velocity, radius, {lo, hi} = current, opts) do
    extent = MmoContracts.Voxel.Payload.extent() - 2
    envelope = Keyword.get(opts, :envelope_m, 0.0)
    lookahead = Keyword.get(opts, :lookahead_s, 1.0)
    decel = Keyword.get(opts, :decel_mps2, @decel_mps2)
    {low, high} = travel(current)

    candidates =
      for i <- 0..2,
          direction <- [-1, 1],
          x = elem(position, i),
          speed = direction * elem(velocity, i),
          base = (elem(lo, i) + radius) * extent,
          margin = if(direction > 0, do: elem(high, i) - x, else: x - elem(low, i)) - envelope,
          due = if(speed > 0, do: margin / speed - speed / (2 * decel), else: :infinity),
          (if(direction > 0, do: x >= base + 1.25 * extent, else: x < base - extent / 4) and
             speed >= 0) or due <= lookahead + 1 / 60,
          next =
            {put_elem(lo, i, elem(lo, i) + direction), put_elem(hi, i, elem(hi, i) + direction)},
          covers?(position, travel(next), envelope),
          do: {due, i, next}

    case Enum.min(candidates, fn -> nil end) do
      nil -> if covers?(position, {low, high}, envelope), do: current, else: box(position, radius)
      {_, _, next} -> next
    end
  end

  @doc "完整窗口内缩四分之一 tile 的合法运动域。"
  def travel({lo, hi}) do
    size = MmoContracts.Voxel.Payload.extent() - 2

    {List.to_tuple(for i <- 0..2, do: (elem(lo, i) + 0.25) * size),
     List.to_tuple(for i <- 0..2, do: (elem(hi, i) - 0.25) * size)}
  end

  @doc "确认完整查询包络仍在半开域内。"
  def covers?(position, {lo, hi}, envelope) do
    Enum.all?(0..2, fn i ->
      elem(position, i) - envelope >= elem(lo, i) and elem(position, i) + envelope < elem(hi, i)
    end)
  end

  @doc "新窗未安装时按剩余距离保留下一步和完整制动距离。"
  def speed_limit(position, velocity, {lo, hi}, envelope, dt) do
    factors =
      for i <- 0..2, v = elem(velocity, i), v != 0 do
        x = elem(position, i)
        margin = if(v > 0, do: elem(hi, i) - x, else: x - elem(lo, i)) - envelope
        # v·dt + v²/(2a) <= margin。
        dv = @decel_mps2 * dt
        (:math.sqrt(dv * dv + 2 * @decel_mps2 * max(0.0, margin)) - dv) / abs(v)
      end

    Enum.min([1.0 | factors])
  end

  @doc "候选速度下一步可能越出旧域时紧急停驶。"
  def brake?(position, velocity, travel, envelope, dt) do
    next = List.to_tuple(for i <- 0..2, do: elem(position, i) + elem(velocity, i) * dt)
    not covers?(next, travel, envelope)
  end

  @impl true
  def init({authority, _gate, owner, box, floating_island}) do
    # 战斗留场时旧连接已经退出，流随当前身体 owner 和权威源结束。
    owner_monitor = Process.monitor(owner)
    lifetime = [Process.monitor(authority)]

    state = %{
      authority: authority,
      active_authority: authority,
      previous_authority: nil,
      switching_authority: false,
      owner: owner,
      owner_monitor: owner_monitor,
      sealed: nil,
      cursor: 0,
      pending: :queue.new(),
      box: box,
      floating_island: floating_island,
      worker: nil,
      lifetime: lifetime,
      simulation_windows: []
    }

    {:ok, request(state, box, [box])}
  end

  @impl true
  def handle_call(:synchronize, _, state), do: {:reply, :ok, state}

  def handle_call({:attach, owner, cursor, windows}, _, state) do
    # 预备方先接收增量。源退出才提交，之前保留封口游标后的事件以供撤销。
    sealed =
      case state.sealed do
        nil when owner != state.owner ->
          {state.owner, state.owner_monitor, cursor}

        nil ->
          Process.demonitor(state.owner_monitor, [:flush])
          nil

        {^owner, monitor, _} ->
          Process.demonitor(state.owner_monitor, [:flush])
          Process.demonitor(monitor, [:flush])
          nil
      end

    owner_monitor = Process.monitor(owner)
    pending = :queue.to_list(state.pending) |> Enum.filter(fn {id, _} -> id > cursor end)
    for {id, event} <- pending, do: send(owner, {:collision_stream, self(), id, event})

    {:reply, :ok,
     publish_windows(
       %{state | owner: owner, owner_monitor: owner_monitor, sealed: sealed},
       windows
     )}
  end

  @impl true
  def handle_cast({:ack, owner, _}, %{owner: current} = state) when owner != current,
    do: {:noreply, state}

  def handle_cast({:ack, _, cursor}, %{sealed: {source, ref, _}} = state),
    do: {:noreply, %{state | sealed: {source, ref, cursor}}}

  def handle_cast({:ack, _, cursor}, state) do
    pending =
      state.pending
      |> :queue.to_list()
      |> Enum.drop_while(fn {id, _} -> id <= cursor end)
      |> :queue.from_list()

    # 首窗/换窗快照确认后若队列已空且无在途拉窗任务，立即 hibernate 回收旧堆上的 27 区载荷 refc 二进制引用。
    if :queue.is_empty(pending) and state.worker == nil do
      {:noreply, %{state | pending: pending}, :hibernate}
    else
      {:noreply, %{state | pending: pending}}
    end
  end

  def handle_cast({:window, owner, box, windows}, %{owner: owner} = state),
    do: {:noreply, request(state, box, windows)}

  def handle_cast({:simulation_windows, owner, windows}, %{owner: owner} = state),
    do: {:noreply, publish_windows(state, windows)}

  def handle_cast({:set_floating_island, owner, floating_island}, %{owner: owner} = state),
    do: {:noreply, %{state | floating_island: floating_island}}

  def handle_cast(message, state) when elem(message, 0) in [:window, :simulation_windows] do
    Logger.warning(
      "voxel_simulation_windows stream=#{inspect(self())} reason=stale_owner sender=#{inspect(elem(message, 1))} owner=#{inspect(state.owner)}"
    )

    {:noreply, state}
  end

  @impl true
  def handle_info({:simulation_windows_result, ref, :ok}, %{worker: {ref, :simulation}} = state),
    do: {:noreply, begin_snapshot(state, ref)}

  def handle_info({:simulation_windows_result, _ref, :ok}, state), do: {:noreply, state}

  def handle_info({:simulation_windows_result, _ref, error}, state),
    do: {:stop, {:simulation_windows, error}, state}

  def handle_info({:canonical_snapshot, ref, snapshot}, %{worker: {ref, _}} = state) do
    started = System.monotonic_time(:microsecond)

    Logger.info(
      "voxel_window_stage stage=stream_receive request=#{inspect(ref)} pid=#{inspect(self())} owner=#{inspect(state.owner)} cursor=#{state.cursor + 1} at_us=#{System.system_time(:microsecond)}"
    )

    case maybe_merge_floating_island_snapshot(snapshot,state.box,state.floating_island) do
      {:error,reason} ->
        Logger.error("voxel_seam_rejected box=#{inspect(state.box)} reason=#{inspect(reason)}")
        {:stop,{:canonical_source,reason},state}
      snapshot ->
        send_window(state,snapshot,ref,started)
    end
  end

  def handle_info({:canonical_window_properties, _ref, _properties, _box}, %{switching_authority: true} = state),
    do: {:noreply, state}

  def handle_info({:canonical_window_properties, _ref, properties, box}, state),
    do: {:noreply, emit(state, {:window_properties, properties, box})}

  def handle_info({:canonical_delta, _delta}, %{switching_authority: true} = state),
    do: {:noreply, state}

  def handle_info({:canonical_delta, delta}, state), do: {:noreply, emit(state, delta)}
  def handle_info({:source_result, :ok}, state), do: {:noreply, state}
  def handle_info({:source_result, error}, state), do: {:stop, {:canonical_source, error}, state}

  def handle_info({:canonical_source_error, error}, state),
    do: {:stop, {:canonical_source, error}, state}

  def handle_info({:DOWN, ref, :process, _, _}, %{sealed: {_, ref, cursor}} = state),
    do: handle_cast({:ack, state.owner, cursor}, %{state | sealed: nil})

  def handle_info(
        {:DOWN, ref, :process, _, _},
        %{owner_monitor: ref, sealed: {old, monitor, _}} = state
      ),
      do: {:noreply, %{state | owner: old, owner_monitor: monitor, sealed: nil}}

  def handle_info({:DOWN, monitor, :process, _, _}, %{owner_monitor: monitor} = state),
    do: {:stop, :normal, state}

  def handle_info({:DOWN, monitor, :process, _, reason}, state) do
    if monitor in state.lifetime or reason != :normal,
      do: {:stop, {:canonical_source, reason}, state},
      else: {:noreply, state}
  end

  defp request(state, box, windows) do
    nil = state.worker
    ref = make_ref()
    target_authority = resolve_window_authority(state.authority, box)
    switching? = target_authority != state.active_authority
    previous_authority = if switching?, do: state.active_authority, else: nil

    Logger.info(
      "voxel_window_stage stage=stream_request request=#{inspect(ref)} pid=#{inspect(self())} owner=#{inspect(state.owner)} box=#{inspect(box)} at_us=#{System.system_time(:microsecond)}"
    )

    # 登记回执到达才启动读取，但本进程不阻塞等待 World：seal 的接纳屏障仍可及时完成。
    World.request_simulation_windows(target_authority, windows, ref)

    %{
      state
      | box: box,
        active_authority: target_authority,
        previous_authority: previous_authority,
        switching_authority: switching?,
        worker: {ref, :simulation},
        simulation_windows: windows
    }
  end

  defp publish_windows(%{simulation_windows: windows} = state, windows), do: state

  defp publish_windows(state, windows) do
    World.request_simulation_windows(state.active_authority, windows, make_ref())
    %{state | simulation_windows: windows}
  end

  defp send_window(state,snapshot,ref,started) do
    state =
      emit(%{state | worker: nil, switching_authority: false, previous_authority: nil}, {:window, snapshot})

    Logger.info(
      "voxel_window_stage stage=stream_sent request=#{inspect(ref)} pid=#{inspect(self())} cursor=#{state.cursor} at_us=#{System.system_time(:microsecond)} elapsed_us=#{System.monotonic_time(:microsecond) - started}"
    )

    {:noreply, state}
  end

  defp begin_snapshot(state, ref) do
    receiver = self()
    authority = state.active_authority
    previous_authority = state.previous_authority
    box = state.box
    deferred = state.cursor > 0

    {_, monitor} =
      Node.spawn_monitor(node(authority), fn ->
        if previous_authority != nil do
          unsub_ref = make_ref()
          World.unsubscribe_canonical(previous_authority, receiver, self(), unsub_ref)

          receive do
            {:unsubscribed_canonical, ^unsub_ref} -> :ok
          after
            30_000 -> :ok
          end
        end

        result =
          World.canonical_snapshot_and_subscribe(authority, box, receiver, ref, true,
            compact_property_batch: true, defer_properties: deferred
          )

        send(receiver, {:source_result, result})
      end)

    %{state | worker: {ref, monitor}}
  end

  # 跨分片信标传送等远程拉窗场景：按目标窗口中心 L0 region 解析归属 WorldShard，避免在旧片拉出空地形。
  defp resolve_window_authority(default_authority, {{lx, ly, lz}, {hx, hy, hz}}) do
    center = {Integer.floor_div(lx + hx, 2), Integer.floor_div(ly + hy, 2), Integer.floor_div(lz + hz, 2)}

    case ShardRouter.server_for_l0_region(center, default_authority) do
      ^default_authority ->
        default_authority

      other ->
        case World.authority_ref(other) do
          pid when is_pid(pid) -> pid
          _ -> default_authority
        end
    end
  end

  defp emit(state, event) do
    id = state.cursor + 1
    send(state.owner, {:collision_stream, self(), id, event})
    %{state | cursor: id, pending: :queue.in({id, event}, state.pending)}
  end

  defp maybe_merge_floating_island_snapshot(snapshot, _box, nil), do: snapshot

  defp maybe_merge_floating_island_snapshot(
         snapshot,
         box,
         %{island: island, anchor: anchor, island_world: island_world}
       )
       when island_world != nil do
    if FloatingIslandSeam.box_overlaps_island?(box, island, anchor) do
      local_box = FloatingIslandSeam.island_local_box(box, anchor)
      parent = self()
      ref = make_ref()

      target_node = if is_pid(island_world), do: node(island_world), else: node()

      {pid, mon} =
        Node.spawn_monitor(target_node, fn ->
          # 浮空岛接缝只合并碰撞 chunks 与 64 m L0 regions，不消费岛侧属性批次，直接跳过属性冻结与编码。
          case World.canonical_snapshot_and_subscribe(
                 island_world,
                 local_box,
                 self(),
                 ref,
                 true,
                 include_properties: false,
                 compact_property_batch: false
               ) do
            :ok ->
              receive do
                {:canonical_snapshot, ^ref, island_snap} ->
                  send(parent, {:island_seam_snapshot, ref, {:ok, island_snap}})
              after
                60_000 ->
                  send(parent, {:island_seam_snapshot, ref, {:error, :timeout}})
              end

            other ->
              send(parent, {:island_seam_snapshot, ref, {:error, other}})
          end
        end)

      result =
        receive do
          {:island_seam_snapshot, ^ref, res} ->
            Process.demonitor(mon, [:flush])
            res

          {:DOWN, ^mon, :process, ^pid, reason} ->
            {:error, reason}
        after
          65_000 ->
            Process.demonitor(mon, [:flush])
            Process.exit(pid, :kill)
            {:error, :timeout}
        end

      case result do
        {:ok, island_snap} ->
          FloatingIslandSeam.merge_with_island_snapshot(snapshot, island_snap, anchor)

        {:error, reason} ->
          Logger.warning(
            "floating_island_seam_merge_failed island=#{island.id} box=#{inspect(box)} reason=#{inspect(reason)}"
          )

          snapshot
      end
    else
      snapshot
    end
  end

  defp maybe_merge_floating_island_snapshot(snapshot, _box, _), do: snapshot
end
