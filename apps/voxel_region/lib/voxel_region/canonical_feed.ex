defmodule VoxelRegion.CanonicalFeed do
  @moduledoc """
  全局系统功能：一个 canonical 订阅者的发送进程。World 同回合冻结输入并登记到自有只读 ETS 表与订阅表；
  本进程与延迟属性工作进程直接按 token 读取不可变冻结视图，沿既有算法编码区域、汇总属性并投影碰撞，
  避免经 World 邮箱多轮同步拉取导致滑窗排队。发出完整快照后再转发排队的增量，所有输出来自同一个进程。
  World 与本进程互相监视；订阅者退出时释放冻结输入与本进程，失败不拖垮权威进程、不发送部分快照。
  """
  require Logger
  alias VoxelRegion.CollisionSource
  alias VoxelRegion.World.WindowSnapshot

  @doc "由 World 启动并监视该订阅者的唯一发送进程。"
  def start(subscriber, world) do
    {pid, _} =
      spawn_monitor(fn ->
        sender = self()

        # 组装／文件读取可能阻塞本进程；独立的生命周期监视者必须能中断它，不能把 DOWN 排在组装之后。
        # 只与发送进程链接，不与 World 链接：发送失败不会反向杀掉权威；发送进程正常退出时监视者也退出。
        spawn_link(fn ->
          for pid <- [subscriber, world, sender], do: Process.monitor(pid)

          receive do
            {:DOWN, _, :process, ^sender, _} -> :ok
            {:DOWN, _, :process, _, _} -> exit(:shutdown)
          end
        end)

        loop(subscriber, world, %{})
      end)

    pid
  end

  defp loop(subscriber, world, chunk_cache) do
    receive do
      {:snapshot, _, _, _, _, _, _, _} = snap ->
        handle_snapshot(snap, subscriber, world, chunk_cache)

      {:canonical_delta, _} = delta ->
        send(subscriber, delta)
        loop(subscriber, world, chunk_cache)

      # 丢弃已被抢占的旧属性工作进程在 kill 竞态后迟到的回复，防止信箱滞留大对象。
      {:property_worker, _stale_tag, _} ->
        loop(subscriber, world, chunk_cache)
    end
  end

  defp handle_snapshot(
         {:snapshot, token, snapshot_ets, request, box, include_chunks, capacity, opts},
         subscriber,
         world,
         chunk_cache
       ) do
    started = System.monotonic_time(:microsecond)
    deferred = Keyword.get(opts, :defer_properties, false)
    collision_opts = if deferred, do: Keyword.put(opts, :include_properties, false), else: opts

    case snapshot(
           world,
           token,
           snapshot_ets,
           box,
           include_chunks,
           capacity,
           chunk_cache,
           collision_opts
         ) do
      {:ok, snapshot, payloads, next_cache} ->
        snapshot = if deferred, do: Map.delete(snapshot, :property_context), else: snapshot
        send(subscriber, {:canonical_snapshot, request, snapshot})

        if deferred do
          # 延迟属性期间立即回填已物化的 L0 载荷缓存，避免并发玩家与 HTTP 请求在属性组装完成前重复编码同一批区。
          if map_size(payloads) > 0 do
            :ok = GenServer.call(world, {:window_payloads, token, payloads}, 300_000)
          end

          {prop_pid, prop_tag, prop_mon} = spawn_property_worker(token, snapshot_ets, box, opts)

          await_deferred_properties(
            subscriber,
            world,
            token,
            request,
            box,
            snapshot,
            %{},
            next_cache,
            {prop_pid, prop_tag, prop_mon},
            started,
            []
          )
        else
          finish_ok(world, token, payloads, request, snapshot, started, :complete)
          loop(subscriber, world, next_cache)
        end

      {:error, reason} = error ->
        finish_error(world, token, request, reason, error)
    end
  end

  # 同一发送进程维持窗口、同 N 属性、后续增量的严格 FIFO；当更晚的新窗口到达时立即抢占并终止过期的延迟属性构建，
  # 先按原序补发两窗之间的全部增量，再立即装配新窗口碰撞，避免长耗时旧属性构建堵塞新窗口滑窗。
  defp await_deferred_properties(
         subscriber,
         world,
         token,
         request,
         box,
         snapshot,
         payloads,
         next_cache,
         {prop_pid, prop_tag, prop_mon} = worker,
         started,
         buffered_deltas
       ) do
    receive do
      {:canonical_delta, _} = delta ->
        await_deferred_properties(
          subscriber,
          world,
          token,
          request,
          box,
          snapshot,
          payloads,
          next_cache,
          worker,
          started,
          [delta | buffered_deltas]
        )

      {:property_worker, ^prop_tag, {:ok, properties, geometry}} ->
        Process.demonitor(prop_mon, [:flush])
        send(subscriber, {:canonical_window_properties, request, properties, box})
        flush_deltas(subscriber, buffered_deltas)
        remember_geometry(world, token, geometry)
        finish_ok(world, token, payloads, request, snapshot, started, :complete)
        loop(subscriber, world, next_cache)

      {:property_worker, ^prop_tag, {:error, reason}} ->
        Process.demonitor(prop_mon, [:flush])
        finish_error(world, token, request, reason, {:error, reason})

      {:property_worker, _stale_tag, _} ->
        await_deferred_properties(
          subscriber,
          world,
          token,
          request,
          box,
          snapshot,
          payloads,
          next_cache,
          worker,
          started,
          buffered_deltas
        )

      {:DOWN, ^prop_mon, :process, ^prop_pid, reason} ->
        err = {:canonical_assembly, inspect(reason)}
        finish_error(world, token, request, err, {:error, err})

      {:snapshot, _, _, _, _, _, _, _} = next_snapshot ->
        Process.exit(prop_pid, :kill)
        Process.demonitor(prop_mon, [:flush])

        receive do
          {:property_worker, ^prop_tag, _} -> :ok
        after
          0 -> :ok
        end

        flush_deltas(subscriber, buffered_deltas)
        finish_ok(world, token, payloads, request, snapshot, started, :superseded)
        handle_snapshot(next_snapshot, subscriber, world, next_cache)
    end
  end

  defp spawn_property_worker(token, snapshot_ets, box, opts) do
    feed = self()
    tag = make_ref()

    {pid, monitor} =
      spawn_monitor(fn ->
        worker = self()

        # 发送进程退出时立即中断属性工作进程，不留孤儿进程继续占用 CPU。
        spawn_link(fn ->
          Process.monitor(feed)
          Process.monitor(worker)

          receive do
            {:DOWN, _, :process, ^worker, _} -> :ok
            {:DOWN, _, :process, ^feed, _} -> exit(:shutdown)
          end
        end)

        result =
          try do
            with {:ok, view} <- fetch_view(snapshot_ets, token, :properties) do
              {properties, geometry} = WindowSnapshot.build_properties(view, box, opts)
              {:ok, properties, geometry}
            end
          rescue
            error -> {:error, {:canonical_assembly, Exception.message(error)}}
          end

        send(feed, {:property_worker, tag, result})
      end)

    {pid, tag, monitor}
  end

  defp flush_deltas(_subscriber, []), do: :ok

  defp flush_deltas(subscriber, buffered_deltas) do
    buffered_deltas
    |> Enum.reverse()
    |> Enum.each(&send(subscriber, &1))
  end

  defp finish_ok(world, token, payloads, request, snapshot, started, status) do
    :ok = GenServer.call(world, {:window_finished, token, :ok, payloads}, 300_000)

    Logger.info(
      "voxel_window_stage stage=feed_sent request=#{inspect(request)} seq=#{snapshot.transaction_seq} " <>
        "chunks=#{length(snapshot.chunks)} properties=#{status} elapsed_us=#{System.monotonic_time(:microsecond) - started} pid=#{inspect(self())}"
    )

    # 释放本次快照组装／回传的临时堆与 refc 二进制引用，避免发送进程长时间挂住旧窗口内存。
    :erlang.garbage_collect()
  end

  defp finish_error(world, token, request, reason, error) do
    Logger.error("voxel_window_failed request=#{inspect(request)} reason=#{inspect(reason)}")
    GenServer.call(world, {:window_finished, token, error, %{}}, 300_000)
  end

  defp snapshot(world, token, snapshot_ets, box, include_chunks, capacity, chunk_cache, opts) do
    with {:ok, snapshot, payloads} <- assemble(world, token, snapshot_ets, box, opts) do
      # 组装输入（微格、epochs、目录等）不再被调用帧引用。先在发送进程释放它们，避免碰撞投影反复回收整份旧输入。
      # World 不执行这次回收；快照与已排队的增量仍由同一发送进程持有。
      started = System.monotonic_time(:microsecond)
      :erlang.garbage_collect()
      {:memory, bytes} = Process.info(self(), :memory)

      Logger.info(
        "voxel_window_stage stage=feed_input_released seq=#{snapshot.transaction_seq} " <>
          "memory_bytes=#{bytes} elapsed_us=#{System.monotonic_time(:microsecond) - started} pid=#{inspect(self())}"
      )

      {chunks, next_cache} =
        if include_chunks,
          do: CollisionSource.snapshot_chunks_with_cache(snapshot.regions, capacity, chunk_cache),
          else: {[], %{}}

      {:ok, %{snapshot | chunks: chunks}, payloads, next_cache}
    end
  rescue
    error -> {:error, {:canonical_assembly, Exception.message(error)}}
  end

  defp assemble(world, token, snapshot_ets, box, opts) do
    started = System.monotonic_time(:microsecond)

    with {:ok, view} <- fetch_view(snapshot_ets, token, :collision),
         :ok <- log_input(started, 1, view.seq) do
      build_collision_view(world, token, view, box, opts)
    end
  end

  # 延迟属性路径（仅碰撞 L0 载荷）下，多位玩家同盒冷滑窗时整盒合并 `prepare_view + 27 区编码`：
  # 领跑者在释放 singleflight 键前先回填 World.Cache，确保跟随者零 CPU 复用且后续玩家直接命中缓存。
  defp build_collision_view(world, token, view, box, opts) do
    coalesce_id = Map.get(view, :coalesce_id)
    include_props? = Keyword.get(opts, :include_properties, true)

    if not include_props? and coalesce_id != nil and has_uncached_regions?(view, box) do
      case VoxelRegion.ServeGate.coalesce(collision_key(view, box), fn ->
             with {:ok, snap, prepared} <- WindowSnapshot.build(view, box, opts) do
               built = VoxelRegion.World.Payloads.export_cached(prepared)

               if map_size(built) > 0 do
                 :ok = GenServer.call(world, {:window_payloads, token, built}, 300_000)
               end

               {:ok, snap}
             end
           end) do
        {:ok, snap} ->
          # 地权和门锁变化可以不修改任何地形或碰撞。使用本次冻结的投影，不继承领跑者的锁态。
          {:ok, Map.put(restamp_snapshot(snap, view.seq), :movable_view, view.movable_view), %{}}

        error ->
          error
      end
    else
      with {:ok, snapshot, %{cache: _cache, snapshot_geometry: geometry} = prepared} <-
             WindowSnapshot.build(view, box, opts) do
        remember_geometry(world, token, geometry)
        {:ok, snapshot, VoxelRegion.World.Payloads.export_cached(prepared)}
      end
    end
  end

  defp has_uncached_regions?(view, box) do
    payloads = Map.get(view, :payloads, %{})
    Enum.any?(CollisionSource.regions(box), &(not Map.has_key?(payloads, {0, &1})))
  end

  defp restamp_snapshot(%{transaction_seq: seq} = snap, seq), do: snap

  defp restamp_snapshot(snap, seq) do
    %{
      snap
      | transaction_seq: seq,
        regions:
          Enum.map(snap.regions, fn {coord, bytes} ->
            {coord, MmoContracts.Voxel.Codec.stamp_payload_seq(bytes, seq)}
          end)
    }
  end

  defp log_input(started, pulls, seq) do
    Logger.info(
      "voxel_window_stage stage=feed_input seq=#{seq} pulls=#{pulls} elapsed_us=#{System.monotonic_time(:microsecond) - started} pid=#{inspect(self())}"
    )

    :ok
  end

  defp remember_geometry(world, token, geometry) do
    for rows <- Enum.chunk_every(geometry, 16),
        do: :ok = GenServer.call(world, {:window_geometry, token, rows}, 300_000)
  end

  defp fetch_view(snapshot_ets, token, field) do
    try do
      case :ets.lookup(snapshot_ets, {token, field}) do
        [{{^token, ^field}, view}] -> {:ok, view}
        [] -> {:error, :canonical_cancelled}
      end
    rescue
      ArgumentError -> {:error, :canonical_cancelled}
    end
  end

  @doc "合窗键覆盖地形世代和运动碰撞；反弹可能只写碰撞而不写地形。"
  def collision_key(view, box) do
    epochs = Map.get(view, :payload_epoch, %{})
    box_epochs = for c <- CollisionSource.regions(box), do: Map.get(epochs, {0, c}, 0)
    {:collision_window, view.coalesce_id, box, box_epochs, view.snapshot_solids}
  end
end
