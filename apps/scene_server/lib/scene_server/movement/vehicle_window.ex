defmodule SceneServer.Movement.VehicleWindow do
  @moduledoc "Scene 持有每船一条独立的有序流，固定域共享本拍只读版本。"
  alias SceneServer.Movement.CollisionUpdates
  alias VoxelRegion.{CollisionStream, Spatial}

  @doc "生成或预留时启动，首窗安装前禁止运动。"
  def open(%{config: %{streaming_radius: 0}} = s, _), do: s

  def open(s, e) do
    box = CollisionStream.box(e.vehicle.sim.state.pos, s.config.streaming_radius)
    {:ok, pid} = CollisionStream.start(s.world_api.authority_ref(s.world_ref), nil, self(), box)

    window = %{
      stream: pid,
      monitor: Process.monitor(pid),
      box: nil,
      pending: box,
      updates: CollisionUpdates.new(s.updates.native),
      build: nil
    }

    s |> put_in([:vehicle_windows, e.id], window) |> put_in([:vehicle_streams, pid], e.id)
  end

  @doc "移出和取消预留均归还在途资源。"
  def close(s, id) do
    case Map.pop(s.vehicle_windows, id) do
      {nil, _} ->
        s

      {w, rest} ->
        Process.demonitor(w.monitor, [:flush])
        if match?(%Task{}, w.build), do: Task.shutdown(w.build, :brutal_kill)
        # 即使接收 DOWN 与正常回收并发，也只等待本窗拥有的进程。
        mon = Process.monitor(w.stream)
        Process.exit(w.stream, :shutdown)

        receive do
          {:DOWN, ^mon, :process, _, _} -> :ok
        end

        %{s | vehicle_windows: rest, vehicle_streams: Map.delete(s.vehicle_streams, w.stream)}
    end
  end

  @doc "接纳本船 FIFO，窗口构建与旧版本上的移动并行。"
  def receive_event(s, pid, cursor, event, now) do
    case s.vehicle_streams[pid] do
      nil ->
        s

      id ->
        w = s.vehicle_windows[id]
        CollisionStream.acknowledge(pid, cursor)
        put_in(s.vehicle_windows[id], enqueue(w, event, now))
    end
  end

  defp enqueue(w, {:window_properties, _, _}, _), do: w

  defp enqueue(w, {:window, snap}, now) do
    u = w.updates
    input = CollisionUpdates.window_build_input(u, snap)
    stream = w.stream
    build = Task.async(fn -> {:vehicle_window, stream, CollisionUpdates.build_window(input)} end)

    %{
      w
      | build: build,
        updates: CollisionUpdates.enqueue(u, {:marker, :stream_window, snap}, now)
    }
  end

  defp enqueue(w, delta, now), do: %{w | updates: CollisionUpdates.enqueue(w.updates, delta, now)}

  @doc "只在公共步首安装已构建的窗口和本拍已到的全部事务。"
  def install(s, now) do
    windows =
      Map.new(s.vehicle_windows, fn {id, w} ->
        w = consume(w, s.tick, now)
        w = %{w | updates: CollisionUpdates.retire_before(w.updates, s.tick)}

        {id, w}
      end)

    %{s | vehicle_windows: windows}
  end

  @doc "按实际步后速度前瞻。已停靠等移交的源船不用提前拉取目标区域。"
  def follow(s, %{transfer: nil} = e) do
    case s.vehicle_windows[e.id] do
      %{pending: nil} = w ->
        st = e.vehicle.sim.state

        next =
          CollisionStream.box(st.pos, st.vel, s.config.streaming_radius, w.box,
            envelope_m: e.envelope_m
          )

        if next == w.box do
          s
        else
          CollisionStream.window(w.stream, next, [w.box, next])
          put_in(s.vehicle_windows[e.id].pending, next)
        end

      _ ->
        s
    end
  end

  def follow(s, _), do: s

  defp consume(w, tick, now) do
    {u, events} = CollisionUpdates.consume(w.updates, now, match?({:ready, _}, w.build))
    u = CollisionUpdates.record_tick(u, tick, events)

    case List.last(events) do
      {:marker, :stream_window, snap} ->
        {:ready, built} = w.build
        u = if w.box == nil, do: %{u | transaction_seq: snap.transaction_seq}, else: u
        u = CollisionUpdates.install_window(u, built, tick)
        CollisionStream.set_simulation_windows(w.stream, [w.pending])
        consume(%{w | box: w.pending, pending: nil, updates: u, build: nil}, tick, now)

      _ ->
        %{w | updates: u}
    end
  end

  @doc "首窗就绪后才能上交移交决定。"
  def ready?(s, e) do
    case s.vehicle_windows[e.id] do
      nil ->
        CollisionStream.covers?(e.vehicle.sim.state.pos, s.config.travel, e.envelope_m)

      %{box: nil} ->
        false

      w ->
        CollisionStream.covers?(
          e.vehicle.sim.state.pos,
          CollisionStream.travel(w.box),
          e.envelope_m
        )
    end
  end

  @doc "绑定唯一确认版本和运动边界，向动力模型提供扫掠及下方介质采样。"
  def environment(s, e) do
    case s.vehicle_windows[e.id] do
      nil ->
        env(s, e, s.updates, s.config.travel)

      %{box: nil} ->
        :waiting

      w ->
        travel = CollisionStream.travel(w.box)
        # 在途反向也不能离开新窗可安装的重叠区。
        allowed =
          if w.pending,
            do:
              SceneServer.Movement.Authority.intersect(travel, CollisionStream.travel(w.pending)),
            else: travel

        env(s, e, w.updates, allowed)
    end
  end

  defp env(s, e, updates, travel) do
    solids =
      for {_, solid} <- CollisionUpdates.solids(updates), do: {solid.center_m, solid.half_m}

    cast = fn spheres ->
      updates.native.sweep_hull(updates.world, spheres, solids, Spatial.chunk_size() / 1)
    end

    sweep = fn spheres ->
      case cast.(spheres) do
        nil ->
          nil

        {toi, normal} = hit ->
          require Logger

          Logger.debug(fn ->
            "vehicle_contact vehicle_id=#{e.id} tick=#{s.tick} transaction_seq=#{updates.transaction_seq} revision=#{updates.revision} toi=#{toi} normal=#{inspect(normal)}"
          end)

          hit
      end
    end

    y = elem(e.vehicle.sim.state.pos, 1)
    floor = elem(elem(travel, 0), 1)

    surface = fn x, z ->
      case cast.([{{x, y, z}, {x, floor, z}, 0.001}]) do
        nil -> {:chasm, floor}
        {t, _} -> {:solid, y + (floor - y) * t - 0.001}
      end
    end

    %{
      collision: %{
        sweep: sweep,
        surface: surface,
        travel: travel,
        envelope_m: e.envelope_m,
        max_speed_mps: s.vehicle_speed
      }
    }
  end
end
