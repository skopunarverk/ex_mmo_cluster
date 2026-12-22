defmodule WorldServer.FloatingIsland do
  @moduledoc """
  分类：全局系统功能。浮空岛定时换泊协调器（切片 F3）。

  设计稿：`docs/10-active/floating-island/2026-12-07-galaxia-floating-island-design.md`。
  职责正交单一：
  1. 复用全服唯一昼夜钟 `MmoContracts.WorldTime` 与纯路径契约 `MmoContracts.FloatingIsland`，
     自维护换泊定时器与冷启动对齐；
  2. 换泊前**必须先向主世界提交幂等航道清障事务**（`clear_airway`），**仅在清障持久化成功后**
     才推进 `active_step` / `active_anchor` 并通知订阅者；清障失败显式停留在旧锚点并排退避重试，
     绝不产生“岛已落位而旧障碍仍在”的重叠半态；
  3. 离开旧锚点不对主世界做删除，原直达大桥保留为断桥；
  4. 监视全部订阅进程，进程退出自动摘除（自维护活性）。
  """

  use GenServer
  require Logger

  alias MmoContracts.{FloatingIsland, ServerTime, WorldTime}

  @default_retry_ms 5_000
  @max_timer_ms 3_600_000
  @default_name __MODULE__.Galaxia

  @doc "查询当前集群活跃的默认浮空岛协调器进程（优先本节点，再查 `:global`，未启用浮空岛时返回 `nil`）。"
  @spec active() :: pid() | nil
  def active, do: Process.whereis(@default_name) || global_whereis(@default_name)

  defp global_whereis(name) do
    case :global.whereis_name(name) do
      pid when is_pid(pid) -> pid
      :undefined -> nil
    end
  end

  @doc "默认协调器注册名，供 `WorldServer.FloatingIsland.Boot` 与测试使用。"
  def default_name, do: @default_name

  @doc "读取只读路由信息（含 `%MmoContracts.FloatingIsland{}`、实时锚点、主/岛世界引用）。"
  @spec routing_info(GenServer.server()) :: map()
  def routing_info(server), do: GenServer.call(server, :routing_info)

  @doc "将权威快照投影为 Hello 62 `:control` 流 `Session.FloatingIslandState`（kind 37）。"
  def wire_state_msg(identity, snap), do: FloatingIsland.wire_state_msg(identity, snap)

  @doc """
  合并主世界与浮空岛传送信标目录，并投影为 `0x87` 兼容条目：
  - 主世界信标保持原 `id` 与坐标不变；
  - 浮空岛信标使用 `\"<island_id>:<id>\"` 作为线 ID，`core` 换算为实时主世界坐标 `world_core_m`。
  """
  @spec merged_wire_beacon_directory(GenServer.server(), integer()) :: [map()]
  def merged_wire_beacon_directory(server, cid) when is_integer(cid) do
    server
    |> beacon_directory(cid)
    |> Enum.map(fn entry ->
      wire_id =
        if entry.world_id == "main" do
          entry.id
        else
          "#{entry.world_id}:#{entry.id}"
        end

      %{
        id: wire_id,
        name: entry.name,
        core: entry.world_core_m,
        attuned: entry.attuned
      }
    end)
  end

  @doc "解析 `0x87` 线信标 ID 为 `{world_id, raw_beacon_id}`。"
  def parse_wire_beacon_id(wire_id, island_id),
    do: FloatingIsland.parse_wire_beacon_id(wire_id, island_id)

  @doc "运维/验收确定性推进至目标换泊步号（严格复用与定时换泊同一清障 -> 切锚 -> 广播管线）。"
  @spec force_step(GenServer.server(), non_neg_integer()) ::
          {:ok, snapshot()} | {:error, term(), snapshot()}
  def force_step(server, target_step) when is_integer(target_step) and target_step >= 0,
    do: GenServer.call(server, {:force_step, target_step}, 60_000)

  @type snapshot :: %{
          island_id: String.t(),
          active_step: non_neg_integer(),
          active_anchor: FloatingIsland.vec3i(),
          waypoint_index: non_neg_integer(),
          next_step: pos_integer(),
          next_move_at_us: integer(),
          status: :ok | {:clearance_failed, term()},
          last_clearance: map() | nil
        }

  @doc """
  启动一座浮空岛的定时换泊协调器。

  选项：
  - `:island`（必填）：已校验的 `%MmoContracts.FloatingIsland{}`；
  - `:main_world`（必填）：主世界引用（`pid` / 注册名），用于航道障碍拆除；
  - `:island_world`（可选）：浮空岛独立世界引用，仅作观测与元数据记录；
  - `:initial_step`（可选）：冷启动已知已生效步号，缺省 0；
  - `:margin_m`（可选）：航道清障安全余量米数，缺省 0；
  - `:clock_fn`（可选）：`(() -> integer())` 返回 Unix 微秒，默认 `&MmoContracts.ServerTime.server_us/0`；
  - `:clock_params`（可选）：世界钟三元组，默认读取 `MmoContracts.WorldTime.configured_params/0`；
  - `:clear_fn`（可选）：`(main_world, key, island, step, opts -> {:ok, receipt} | {:error, reason})`，
    默认 `&VoxelRegion.World.clear_airway/5`；
  - `:auto_schedule`（可选）：是否启动定时唤醒，默认 `true`；
  - `:retry_ms`（可选）：清障失败后退避重试毫秒数，默认 `5000`。
  """
  def start_link(opts) when is_list(opts) do
    name = Keyword.get(opts, :name)

    with :ok <- admit_seam(opts) do
      GenServer.start_link(__MODULE__, opts, if(name, do: [name: name], else: []))
    end
  end

  # 只有绑定独立岛世界时才启用跨域拼接。两边须在广播首个锚点前完成接纳（多 WorldShard 时接纳全部主世界分片）。
  defp admit_seam(opts) do
    case Keyword.get(opts, :island_world) do
      nil ->
        :ok

      island ->
        main_worlds = VoxelRegion.ShardRouter.all_shard_servers(Keyword.fetch!(opts, :main_world))

        with :ok <-
               Enum.reduce_while(main_worlds, :ok, fn w, :ok ->
                 case VoxelRegion.World.admit_island_seam(w) do
                   :ok -> {:cont, :ok}
                   error -> {:halt, error}
                 end
               end),
             do: VoxelRegion.World.admit_island_seam(island)
    end
  end

  @doc "只读观测当前浮空岛权威锚点、步号、下次换泊时刻与最近一次清障回执。"
  @spec current_state(GenServer.server()) :: snapshot()
  def current_state(server), do: GenServer.call(server, :current_state)

  @doc "立即按当前世界钟推进换泊与清障（同步返回最新快照或失败原因，供运维 CLI 与确定性测试使用）。"
  @spec sync_now(GenServer.server()) :: {:ok, snapshot()} | {:error, term(), snapshot()}
  def sync_now(server), do: GenServer.call(server, :sync_now, 60_000)

  @doc "订阅锚点变更：立即返回当前快照，后续每次换泊成功推 `{:floating_island_anchor, snapshot}`；断连自动摘除。"
  @spec subscribe(GenServer.server(), pid()) :: {:ok, snapshot()}
  def subscribe(server, pid \\ self()) when is_pid(pid),
    do: GenServer.call(server, {:subscribe, pid})

  @doc "显式退订锚点变更。"
  @spec unsubscribe(GenServer.server(), pid()) :: :ok
  def unsubscribe(server, pid \\ self()) when is_pid(pid),
    do: GenServer.call(server, {:unsubscribe, pid})

  @doc """
  合并主世界与本浮空岛世界的传送信标目录（F4），每条记录附带 `world_id` 与按实时锚点换算的
  主世界统一坐标 `world_core_m`（不阻塞协调器进程）。

  列入 `:public_beacons` 的浮空岛信标对所有角色返回 `attuned: true`，作为公共登岛入口。
  """
  @spec beacon_directory(GenServer.server(), integer()) :: [map()]
  def beacon_directory(server, cid) when is_integer(cid) do
    %{
      island: island,
      active_anchor: anchor,
      main_world: main_w,
      island_world: island_w,
      public_beacons: public_beacons
    } = GenServer.call(server, :routing_info)

    main_entries =
      main_w
      |> VoxelRegion.World.beacon_directory(cid)
      |> Enum.map(fn entry ->
        Map.merge(entry, %{world_id: "main", world_core_m: entry.core})
      end)

    island_entries =
      if island_w != nil do
        island_w
        |> VoxelRegion.World.beacon_directory(cid)
        |> Enum.map(fn entry ->
          {:ok, world_core} =
            FloatingIsland.resolve_world_position(island.id, entry.core, island.id, anchor)

          attuned = entry.attuned or MapSet.member?(public_beacons, entry.id)

          Map.merge(entry, %{
            world_id: island.id,
            world_core_m: world_core,
            attuned: attuned
          })
        end)
      else
        []
      end

    Enum.sort_by(main_entries ++ island_entries, &{&1.world_id, &1.id})
  end

  @doc """
  跨世界传送信标出发校验（F4）：在源世界核对源信标完好且可达、在目的世界核对目的信标完好且已调谐
  （列入 `:public_beacons` 的浮空岛信标豁免调谐要求），并按协调器当前实时 `active_anchor` 计算三维欧氏距离与读条秒数。
  """
  @spec prepare_cross_world_beacon(
          GenServer.server(),
          %{cid: integer(), position: FloatingIsland.vec3f()},
          %{from_world: String.t(), from: String.t(), to_world: String.t(), to: String.t()}
        ) ::
          {:ok, %{windup_s: float(), distance_m: float(), anchor: FloatingIsland.vec3i()}}
          | {:error, term()}
  def prepare_cross_world_beacon(
        server,
        actor,
        %{from_world: from_w, from: from_id, to_world: to_w, to: to_id}
      ) do
    info = GenServer.call(server, :routing_info)
    check_attuned? = not public_beacon?(info, to_w, to_id)

    with :ok <- if(from_w == to_w and from_id == to_id, do: {:error, :same_beacon}, else: :ok),
         {:ok, source} <- check_world_beacon_source(info, from_w, actor, from_id),
         {:ok, dest} <-
           check_world_beacon_destination(info, to_w, actor.cid, to_id,
             check_attuned: check_attuned?
           ),
         {:ok, dist_m} <-
           FloatingIsland.cross_world_distance_m(
             from_w,
             source.core_m,
             to_w,
             dest.core_m,
             info.island.id,
             info.active_anchor
           ) do
      windup_s = source.windup_base_s + source.windup_per_km_s * (dist_m / 1000.0)
      {:ok, %{windup_s: windup_s, distance_m: dist_m, anchor: info.active_anchor}}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "跨世界传送信标读条结束提交（F4）：复核目的信标仍完好，返回目的世界、落点探针与实时锚点。"
  @spec commit_cross_world_beacon(
          GenServer.server(),
          %{cid: integer()},
          %{to_world: String.t(), to: String.t()}
        ) ::
          {:ok,
           %{
             world_id: String.t(),
             landing: FloatingIsland.vec3f(),
             anchor: FloatingIsland.vec3i()
           }}
          | {:error, term()}
  def commit_cross_world_beacon(server, actor, %{to_world: to_w, to: to_id}) do
    info = GenServer.call(server, :routing_info)

    with {:ok, %{landing: landing}} <-
           check_world_beacon_destination(info, to_w, actor.cid, to_id, check_attuned: false) do
      {:ok, %{world_id: to_w, landing: landing, anchor: info.active_anchor}}
    end
  end

  @doc "按当前实时锚点裁决角色是否应发生岛缘坠落/跨桥切域（F4 / F6）。"
  @spec evaluate_transition(
          GenServer.server(),
          String.t(),
          FloatingIsland.vec3f(),
          FloatingIsland.vec3f(),
          keyword()
        ) :: :stay | {:transfer, map()}
  def evaluate_transition(server, current_world, pos, vel, opts \\ []) do
    %{island: island, active_anchor: anchor} = GenServer.call(server, :routing_info)
    FloatingIsland.domain_transition(current_world, pos, vel, island, anchor, opts)
  end

  defp check_world_beacon_source(info, "main", actor, beacon_id) when info.main_world != nil do
    find_across_shards(VoxelRegion.ShardRouter.all_shard_servers(info.main_world), fn srv ->
      VoxelRegion.World.beacon_check_source(srv, actor, beacon_id)
    end)
  end

  defp check_world_beacon_source(info, world_id, actor, beacon_id) do
    with {:ok, pid} <- resolve_world_ref(info, world_id),
         do: VoxelRegion.World.beacon_check_source(pid, actor, beacon_id)
  end

  defp check_world_beacon_destination(info, "main", cid, beacon_id, opts)
       when info.main_world != nil do
    find_across_shards(VoxelRegion.ShardRouter.all_shard_servers(info.main_world), fn srv ->
      VoxelRegion.World.beacon_check_destination(srv, cid, beacon_id, opts)
    end)
  end

  defp check_world_beacon_destination(info, world_id, cid, beacon_id, opts) do
    with {:ok, pid} <- resolve_world_ref(info, world_id),
         do: VoxelRegion.World.beacon_check_destination(pid, cid, beacon_id, opts)
  end

  defp find_across_shards(servers, fun) do
    Enum.reduce_while(servers, {:error, :unknown_beacon}, fn srv, _acc ->
      case fun.(srv) do
        {:error, :unknown_beacon} -> {:cont, {:error, :unknown_beacon}}
        other -> {:halt, other}
      end
    end)
  end

  defp resolve_world_ref(%{main_world: main_w}, "main") when main_w != nil, do: {:ok, main_w}

  defp resolve_world_ref(%{island: %{id: id}, island_world: island_w}, id) when island_w != nil,
    do: {:ok, island_w}

  defp resolve_world_ref(_info, _world_id), do: {:error, :unknown_world}

  defp public_beacon?(%{island: %{id: id}, public_beacons: set}, world_id, beacon_id)
       when world_id == id do
    MapSet.member?(set, beacon_id)
  end

  defp public_beacon?(_info, _world_id, _beacon_id), do: false

  # 把本地注册名解析为集群可跨节点投递的 PID（如 peer Scene 节点调主节点 VoxelRegion.World）。
  defp resolve_pid(pid) when is_pid(pid), do: pid

  defp resolve_pid(name) when is_atom(name) and not is_nil(name),
    do: Process.whereis(name) || name

  defp resolve_pid(other), do: other

  defp normalize_public_beacons(nil), do: MapSet.new()
  defp normalize_public_beacons(%MapSet{} = set), do: set

  defp normalize_public_beacons(list) when is_list(list) do
    list
    |> Enum.map(&to_string/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> MapSet.new()
  end

  @impl true
  def init(opts) do
    %FloatingIsland{} = island = Keyword.fetch!(opts, :island)
    main_world = Keyword.fetch!(opts, :main_world)
    initial_step = Keyword.get(opts, :initial_step, 0)
    true = is_integer(initial_step) and initial_step >= 0

    case Keyword.get(opts, :register_global, false) do
      true -> :global.re_register_name(Keyword.get(opts, :name, @default_name), self())
      key when is_atom(key) and key != false -> :global.re_register_name(key, self())
      _ -> :ok
    end

    state = %{
      island: island,
      main_world: main_world,
      island_world: Keyword.get(opts, :island_world),
      public_beacons: normalize_public_beacons(Keyword.get(opts, :public_beacons)),
      margin_m: Keyword.get(opts, :margin_m, 0),
      clock_fn: Keyword.get(opts, :clock_fn, &ServerTime.server_us/0),
      clock_params: Keyword.get(opts, :clock_params, WorldTime.configured_params()),
      clear_fn: Keyword.get(opts, :clear_fn, &VoxelRegion.World.clear_airway/5),
      auto_schedule: Keyword.get(opts, :auto_schedule, true),
      retry_ms: Keyword.get(opts, :retry_ms, @default_retry_ms),
      active_step: initial_step,
      active_anchor: FloatingIsland.anchor_at_step(island, initial_step),
      status: :ok,
      last_clearance: nil,
      subscribers: %{},
      timer_ref: nil
    }

    {_result, state} = align_to_clock(state)
    {:ok, schedule_next(state)}
  end

  @impl true
  def handle_call(:current_state, _from, state) do
    {:reply, build_snapshot(state), state}
  end

  def handle_call(:routing_info, _from, state) do
    {:reply,
     %{
       island: state.island,
       active_anchor: state.active_anchor,
       main_world: resolve_pid(state.main_world),
       island_world: resolve_pid(state.island_world),
       public_beacons: state.public_beacons
     }, state}
  end

  def handle_call(:sync_now, _from, state) do
    {result, state} = align_to_clock(state)
    state = schedule_next(state)
    snap = build_snapshot(state)

    case result do
      :ok -> {:reply, {:ok, snap}, state}
      {:error, reason} -> {:reply, {:error, reason, snap}, state}
    end
  end

  def handle_call({:force_step, target_step}, _from, state) do
    {result, state} = advance_to_step(state, target_step)
    state = schedule_next(state)
    snap = build_snapshot(state)

    case result do
      :ok -> {:reply, {:ok, snap}, state}
      {:error, reason} -> {:reply, {:error, reason, snap}, state}
    end
  end

  def handle_call({:subscribe, pid}, _from, state) do
    state =
      if Map.has_key?(state.subscribers, pid) do
        state
      else
        ref = Process.monitor(pid)
        %{state | subscribers: Map.put(state.subscribers, pid, ref)}
      end

    {:reply, {:ok, build_snapshot(state)}, state}
  end

  def handle_call({:unsubscribe, pid}, _from, state) do
    case Map.pop(state.subscribers, pid) do
      {nil, _} ->
        {:reply, :ok, state}

      {ref, rest} ->
        Process.demonitor(ref, [:flush])
        {:reply, :ok, %{state | subscribers: rest}}
    end
  end

  @impl true
  def handle_info(:scheduled_tick, state) do
    {_result, state} = align_to_clock(%{state | timer_ref: nil})
    {:noreply, schedule_next(state)}
  end

  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    case Map.get(state.subscribers, pid) do
      ^ref -> {:noreply, %{state | subscribers: Map.delete(state.subscribers, pid)}}
      _ -> {:noreply, state}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  # ---- 内部换泊编排与自维护定时

  defp align_to_clock(state) do
    now_us = state.clock_fn.()
    target_step = FloatingIsland.step_at(state.island, now_us, state.clock_params)
    advance_to_step(state, target_step)
  end

  defp advance_to_step(state, target_step) do
    if target_step <= state.active_step do
      {:ok, %{state | status: :ok}}
    else
      plan =
        FloatingIsland.transition_plan(
          state.island,
          state.active_step,
          target_step,
          state.margin_m
        )

      if plan.moved? do
        key = clearance_key(state.island.id, target_step)

        case safe_clear(state, key, target_step) do
          {:ok, receipt} ->
            next = %{
              state
              | active_step: target_step,
                active_anchor: plan.to_anchor,
                status: :ok,
                last_clearance: receipt
            }

            Logger.info(
              "floating_island_moved island=#{state.island.id} from_step=#{plan.from_step} " <>
                "to_step=#{target_step} from_anchor=#{inspect(plan.from_anchor)} " <>
                "to_anchor=#{inspect(plan.to_anchor)} cleared_cells=#{Map.get(receipt, :cleared_cells, 0)}"
            )

            broadcast(next)
            {:ok, next}

          {:error, reason} ->
            Logger.warning(
              "floating_island_move_blocked island=#{state.island.id} active_step=#{state.active_step} " <>
                "target_step=#{target_step} reason=#{inspect(reason)}"
            )

            {{:error, reason}, %{state | status: {:clearance_failed, reason}}}
        end
      else
        next = %{
          state
          | active_step: target_step,
            active_anchor: plan.to_anchor,
            status: :ok
        }

        broadcast(next)
        {:ok, next}
      end
    end
  end

  defp safe_clear(state, key, target_step) do
    anchor = FloatingIsland.anchor_at_step(state.island, target_step)
    box = FloatingIsland.clearance_bounds(state.island, anchor, state.margin_m)
    targets = VoxelRegion.ShardRouter.servers_overlapping_box(box, state.main_world)

    Enum.reduce_while(targets, {:ok, nil}, fn world_ref, {:ok, acc} ->
      case state.clear_fn.(world_ref, key, state.island, target_step, margin_m: state.margin_m) do
        {:ok, receipt} -> {:cont, {:ok, merge_clearance_receipts(acc, receipt)}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  catch
    :exit, reason -> {:error, {:main_world_exit, reason}}
  end

  defp merge_clearance_receipts(nil, receipt), do: receipt

  defp merge_clearance_receipts(a, b) when is_map(a) and is_map(b) do
    %{
      b
      | cleared_cells: Map.get(a, :cleared_cells, 0) + Map.get(b, :cleared_cells, 0),
        cleared_instances: Map.get(a, :cleared_instances, 0) + Map.get(b, :cleared_instances, 0),
        cleared_attachments:
          Map.get(a, :cleared_attachments, 0) + Map.get(b, :cleared_attachments, 0),
        cleared_liquid_cells:
          Map.get(a, :cleared_liquid_cells, 0) + Map.get(b, :cleared_liquid_cells, 0)
    }
  end

  defp merge_clearance_receipts(_a, b), do: b

  defp schedule_next(%{auto_schedule: false} = state), do: state

  defp schedule_next(state) do
    if state.timer_ref, do: Process.cancel_timer(state.timer_ref)

    delay_ms =
      case state.status do
        {:clearance_failed, _} ->
          state.retry_ms

        :ok ->
          now_us = state.clock_fn.()

          next_us =
            FloatingIsland.move_at_us(state.island, state.active_step + 1, state.clock_params)

          raw_ms = div(max(next_us - now_us, 1_000) + 999, 1_000)
          min(raw_ms, @max_timer_ms)
      end

    ref = Process.send_after(self(), :scheduled_tick, delay_ms)
    %{state | timer_ref: ref}
  end

  defp broadcast(state) do
    snap = build_snapshot(state)
    Enum.each(Map.keys(state.subscribers), &send(&1, {:floating_island_anchor, snap}))
  end

  defp build_snapshot(state) do
    %{
      island_id: state.island.id,
      active_step: state.active_step,
      active_anchor: state.active_anchor,
      waypoint_index: FloatingIsland.waypoint_index(state.island, state.active_step),
      next_step: state.active_step + 1,
      next_move_at_us:
        FloatingIsland.move_at_us(state.island, state.active_step + 1, state.clock_params),
      status: state.status,
      last_clearance: state.last_clearance
    }
  end

  defp clearance_key(island_id, step), do: "#{island_id}:step:#{step}"
end
