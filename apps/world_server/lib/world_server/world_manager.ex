defmodule WorldServer.WorldManager do
  @moduledoc """
  分类：全局系统功能。多世界实例（`WorldProfile`）的动态生命周期管理与路由发布中心（S2）。

  职责边界：
  - 按已校验的 `MmoContracts.WorldProfile` 动态拉起/回收配对的 `{VoxelRegion.World, SceneServer.Movement.Scene}`；
  - 独占维护动态路由只读 ETS 表（`:protected`，`:world_server_dynamic_routes`），供 `WorldServer.Movement.route/1` 与
    `WorldServer.Movement.character_owner/1` 无锁查询；
  - 管理快照与重置（`save_snapshot/2` / `reset_instance/2`）：重置保持 `scene_id`、递增 `scene_epoch`、仅允许非 `:persistent` 世界；
    快照通过 `VoxelRegion.World.compact/1` + `VoxelRegion.World.export_file_snapshot/2` 在 World 单线程回合内落盘并原子切换目录；
  - 自维护活性不变量：开启 `trap_exit` 保证监督停机时清理实例；以 `restart: :temporary` 启动动态 `{World, Scene}` 防止崩溃自重启竞态；
    监视每对进程，任一崩溃自动摘除路由并清理另一半与 `:ephemeral` 临时目录；按 `quota.idle_ttl_s` 定期回收空载实例；
  - CLI 可观测面：`observe/0`、`observe/1`。
  """
  use GenServer
  require Logger

  alias MmoContracts.Session.Profile, as: SessionProfile
  alias MmoContracts.WorldProfile
  alias SceneServer.Movement.Scene
  alias VoxelRegion.{CityBundleStore, FlatStore, OverlayLog, World, WorldRegistry}

  @route_table :world_server_dynamic_routes
  @default_scene_supervisor WorldServer.WorldInstanceSceneSupervisor
  @default_sweep_interval_ms 5_000
  @default_first_scene_id 10_000
  @ready_poll_interval_ms 25
  @ready_timeout_ms 5_000
  @city_ready_timeout_ms 30_000
  @observe_rpc_timeout_ms 500
  @leave_reason_scene_unavailable 11
  @region_size WorldProfile.region_size_m()
  {flat_min_size_m, flat_max_size_m} = WorldProfile.flat_size_bounds()
  {flat_min_depth_m, flat_max_depth_m} = WorldProfile.flat_depth_bounds()
  @flat_min_size_m flat_min_size_m
  @flat_max_size_m flat_max_size_m
  @flat_min_depth_m flat_min_depth_m
  @flat_max_depth_m flat_max_depth_m

  defstruct [
    :route_table,
    :scene_supervisor,
    :base_dir,
    :sweep_interval_ms,
    :sweep_timer,
    :next_scene_id,
    instances: %{},
    monitors: %{}
  ]

  @type instance_summary :: %{
          world_id: String.t(),
          kind: WorldProfile.kind(),
          scene_id: pos_integer(),
          scene_epoch: pos_integer(),
          world_pid: pid(),
          scene_pid: pid(),
          storage_mode: WorldProfile.storage_mode(),
          account_isolation: WorldProfile.account_isolation(),
          profile_revision: non_neg_integer(),
          seq: non_neg_integer() | nil,
          resident_pages: non_neg_integer() | :all | nil,
          online_players: non_neg_integer() | nil,
          idle_ms: non_neg_integer(),
          snapshot_saved?: boolean(),
          started_at_ms: integer()
        }

  # ---- 公共 API

  @doc "启动动态世界实例管理器；生产由 `WorldServer.Application` 监督，测试可传独立 `:name`、`:route_table` 与 `:base_dir`。"
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)

    if name == nil do
      GenServer.start_link(__MODULE__, opts)
    else
      GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @doc """
  按已通过校验的 `WorldProfile` 动态启动一对 `{VoxelRegion.World, SceneServer.Movement.Scene}` 并发布动态路由。

  常用可选参数 `opts`：
  - `:scene_id` — 显式指定 `scene_id`（默认自动从 10000 递增分配，自动避开静态 `:movement_routes`）；
  - `:root` — 覆盖实例磁盘目录（默认 `<base_dir>/<world_id>`）；
  - `:log` — 覆盖 `VoxelRegion.World` 日志后端（默认 `VoxelRegion.OverlayLog.File`）；
  - `:sink` — 覆盖 `Scene` 下行 sink 模块（默认 `SceneServer.Movement.Scene` 默认值）；
  - `:scene_config` — 覆盖为模板推导的 Scene 配置 map（非 `:flat` 模板必填）；
  - `:source` — 覆盖 `RegionStore` 模块（`:flat` 默认 `VoxelRegion.FlatStore`，其余模板必填）。
  """
  @spec start_instance(WorldProfile.t()) :: {:ok, map()} | {:error, term()}
  def start_instance(%WorldProfile{} = profile), do: start_instance(__MODULE__, profile, [])

  @spec start_instance(WorldProfile.t(), keyword()) :: {:ok, map()} | {:error, term()}
  @spec start_instance(GenServer.server(), WorldProfile.t()) :: {:ok, map()} | {:error, term()}
  def start_instance(%WorldProfile{} = profile, opts) when is_list(opts),
    do: start_instance(__MODULE__, profile, opts)

  def start_instance(server, %WorldProfile{} = profile),
    do: start_instance(server, profile, [])

  @spec start_instance(GenServer.server(), WorldProfile.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def start_instance(server, %WorldProfile{} = profile, opts) when is_list(opts) do
    GenServer.call(server, {:start_instance, profile, opts}, 30_000)
  end

  @doc "停止并回收指定 `world_id` 的动态世界实例；停机前驱逐在线玩家并清理路由，`:ephemeral` 模式同步清理临时目录。"
  @spec stop_instance(String.t()) :: :ok | {:error, term()}
  def stop_instance(world_id) when is_binary(world_id),
    do: stop_instance(__MODULE__, world_id, [])

  @spec stop_instance(String.t(), keyword()) :: :ok | {:error, term()}
  @spec stop_instance(GenServer.server(), String.t()) :: :ok | {:error, term()}
  def stop_instance(world_id, opts) when is_binary(world_id) and is_list(opts),
    do: stop_instance(__MODULE__, world_id, opts)

  def stop_instance(server, world_id) when is_binary(world_id),
    do: stop_instance(server, world_id, [])

  @spec stop_instance(GenServer.server(), String.t(), keyword()) :: :ok | {:error, term()}
  def stop_instance(server, world_id, opts)
      when is_binary(world_id) and is_list(opts) do
    GenServer.call(server, {:stop_instance, world_id, opts}, 15_000)
  end

  @doc """
  为动态世界落盘一份原子可复原快照（仅支持 `OverlayLog.File` 后端，写到 `<instance_root>/.snapshot/`）。

  先执行 `VoxelRegion.World.compact/1`，再在 World 单线程回合内导出一致性文件快照并原子替换 `.snapshot` 目录。
  """
  @spec save_snapshot(GenServer.server(), String.t()) :: {:ok, map()} | {:error, term()}
  def save_snapshot(server \\ __MODULE__, world_id) when is_binary(world_id) do
    GenServer.call(server, {:save_snapshot, world_id}, 60_000)
  end

  @doc """
  将非 `:persistent` 的动态世界实例重置回已保存快照（无快照时回退到干净模板初态）。

  - 保持 `scene_id` 不变，递增 `scene_epoch`；
  - 若实例内仍有在线玩家：默认返回 `{:error, :players_online}`，传入 `force: true` 时先通过 `Scene.leave/3` 干净驱逐再重置；
  - `:persistent` 世界显式拒绝（`{:error, :reset_forbidden_for_persistent_world}`）。
  """
  @spec reset_instance(String.t()) :: {:ok, map()} | {:error, term()}
  def reset_instance(world_id) when is_binary(world_id),
    do: reset_instance(__MODULE__, world_id, [])

  @spec reset_instance(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  @spec reset_instance(GenServer.server(), String.t()) :: {:ok, map()} | {:error, term()}
  def reset_instance(world_id, opts) when is_binary(world_id) and is_list(opts),
    do: reset_instance(__MODULE__, world_id, opts)

  def reset_instance(server, world_id) when is_binary(world_id),
    do: reset_instance(server, world_id, [])

  @spec reset_instance(GenServer.server(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def reset_instance(server, world_id, opts)
      when is_binary(world_id) and is_list(opts) do
    GenServer.call(server, {:reset_instance, world_id, opts}, 30_000)
  end

  @doc "CLI 可观测面：列出所有运行中的动态世界实例摘要。"
  @spec observe(GenServer.server()) :: %{
          instances: [instance_summary()],
          count: non_neg_integer()
        }
  def observe(server \\ __MODULE__) do
    GenServer.call(server, :observe, 10_000)
  end

  @doc "CLI 可观测面：按 `world_id` 查询单个动态世界实例的详细状态。"
  @spec observe_world(GenServer.server(), String.t()) ::
          {:ok, instance_summary()} | {:error, :unknown_world}
  def observe_world(server \\ __MODULE__, world_id) when is_binary(world_id) do
    GenServer.call(server, {:observe_world, world_id}, 10_000)
  end

  @doc "无锁只读查询动态路由（供 `WorldServer.Movement.route/1` 消费）；非整数或表不存在返回 `:error`。"
  @spec lookup_route(term(), atom() | :ets.tid()) :: {:ok, map()} | :error
  def lookup_route(scene_id, table \\ @route_table)

  def lookup_route(scene_id, table) when is_integer(scene_id) do
    case :ets.lookup(table, scene_id) do
      [{^scene_id, route}] -> {:ok, route}
      [] -> :error
    end
  rescue
    ArgumentError -> :error
  end

  def lookup_route(_, _), do: :error

  @doc "无锁按 `world_id` 查询动态路由，返回 `{:ok, {scene_id, route}}` 或 `:error`。"
  @spec lookup_route_by_world(String.t(), atom() | :ets.tid()) ::
          {:ok, {pos_integer(), map()}} | :error
  def lookup_route_by_world(world_id, table \\ @route_table) when is_binary(world_id) do
    case :ets.lookup(table, {:by_world, world_id}) do
      [{{:by_world, ^world_id}, value}] -> {:ok, value}
      [] -> :error
    end
  rescue
    ArgumentError -> :error
  end

  @doc "无锁列出当前全部动态 `%{scene_id => route}` 快照（供 `WorldServer.Movement.character_owner/1` 遍历）。"
  @spec list_routes(atom() | :ets.tid()) :: %{optional(pos_integer()) => map()}
  def list_routes(table \\ @route_table) do
    :ets.foldl(
      fn
        {scene_id, route}, acc when is_integer(scene_id) -> Map.put(acc, scene_id, route)
        _, acc -> acc
      end,
      %{},
      table
    )
  rescue
    ArgumentError -> %{}
  end

  @doc "按场景编号返回常驻共享世界，主世界始终在首位。"
  def catalog_entries do
    id = Application.fetch_env!(:auth_server, :voxel_scene_id)

    routes = Application.get_env(:world_server, :movement_routes, %{})
    primary = catalog_entry("main", id, routes, {"青岚", "星泉大陆 · 正式主世界", "主世界"}, nil)

    others =
      for {scene_id,
           %{
             world_profile: %{
               isolation: %{account_isolation: :shared_mmo},
               quota: %{idle_ttl_s: :infinity}
             }
           } = r} <- Enum.sort(list_routes()) do
        labels =
          case r.world_profile.template do
            {:city_bundle, c} -> {c.display_name, c.subtitle, c.badge}
            _ -> {r.world_id, "", ""}
          end

        catalog_entry(r.world_id, scene_id, %{scene_id => r}, labels, r.fine32)
      end

    [primary | others]
  end

  defp catalog_entry(world_id, scene_id, routes, {name, subtitle, badge}, file) do
    {status, count} =
      Enum.reduce(routes, {"offline", 0}, fn {id, route}, {status, total} = acc ->
        case safe_scene_observe(route.scene_ref, @observe_rpc_timeout_ms) do
          {:ok, %{initialized: ready, failure: failure, character_count: n}} ->
            online = id == scene_id and ready and is_nil(failure)
            {if(online, do: "online", else: status), total + n}

          _ ->
            acc
        end
      end)

    %{
      world_id: world_id,
      scene_id: scene_id,
      name: name,
      subtitle: subtitle,
      badge: badge,
      status: status,
      online_players: count,
      fine32: file != nil,
      fine32_version: if(file, do: file.version, else: ""),
      fine32_bytes: if(file, do: file.bytes, else: 0)
    }
  end

  defp fine32_metadata({:city_bundle, %{fine32_path: path}}) when is_binary(path) do
    {ctx, bytes} =
      Enum.reduce(File.stream!(path, 1024 * 1024), {:crypto.hash_init(:sha256), 0}, fn chunk,
                                                                                       {ctx, n} ->
        {:crypto.hash_update(ctx, chunk), n + byte_size(chunk)}
      end)

    version = :crypto.hash_final(ctx) |> binary_part(0, 8) |> Base.encode16(case: :lower)
    {:ok, %{path: path, version: version, bytes: bytes}}
  rescue
    e in File.Error -> {:error, {:fine32_unreadable, e.reason}}
  end

  defp fine32_metadata(_), do: {:ok, nil}

  @doc "为有界平坦广场模板推导合法的 `Scene.config!/1` 输入 map（纯函数，与 `WorldProfile.flat_l0_box/2` 共享三维 L0 公式）。"
  @spec build_flat_scene_config(pos_integer(), pos_integer(), map()) :: map()
  def build_flat_scene_config(size_m, floor_depth_m \\ 16, movement_profile_overrides \\ %{})
      when is_integer(size_m) and size_m >= @flat_min_size_m and size_m <= @flat_max_size_m and
             rem(size_m, 2) == 0 and is_integer(floor_depth_m) and
             floor_depth_m >= @flat_min_depth_m and floor_depth_m <= @flat_max_depth_m do
    half = div(size_m, 2)

    {{rx_min, l0_min_y, rz_min}, {rx_max, l0_max_y, rz_max}} =
      WorldProfile.flat_l0_box(size_m, floor_depth_m)

    # 留足 4 m 底部余量，确保 bounds_min_y < travel_min_y < spawn_min_y < probe_y 对全范围 floor_depth_m 成立
    travel_min_y = -(floor_depth_m + 4.0)
    margin = 2.0
    travel_xz = half - margin

    # 出生探针严格落在 travel 内（距边界至少 1 m，size_m=16 时 travel_xz=6.0, offset=2.5）
    probe_offset = min(2.5, max(travel_xz - 1.0, 0.5))
    spawn_min_y = -(floor_depth_m * 0.5)

    profile =
      SessionProfile.default_map()
      |> apply_movement_overrides(movement_profile_overrides)

    %{
      "schema" => "voxim-m1-demo-v1",
      "l0_min" => [rx_min, l0_min_y, rz_min],
      "l0_max_exclusive" => [rx_max, l0_max_y, rz_max],
      "travel_min_m" => [-travel_xz, travel_min_y, -travel_xz],
      "travel_max_exclusive_m" => [travel_xz, 60.0, travel_xz],
      "spawn_probes_m" => [
        [0.0, 4.0, 0.0],
        [probe_offset, 4.0, 0.5],
        [-probe_offset, 4.0, 0.5],
        [0.5, 4.0, probe_offset],
        [0.5, 4.0, -probe_offset],
        [probe_offset, 4.0, -probe_offset],
        [-probe_offset, 4.0, probe_offset],
        [-probe_offset, 4.0, -probe_offset]
      ],
      "spawn_min_y_m" => spawn_min_y,
      "profile" => profile
    }
  end

  # ---- GenServer 回调

  @impl true
  def init(opts) do
    # 捕获退出信号，确保监督树关停时 terminate/2 得以执行并回收全部动态 {World, Scene} 与临时目录。
    Process.flag(:trap_exit, true)

    table =
      case Keyword.fetch(opts, :route_table) do
        {:ok, name} when is_atom(name) and name != nil ->
          :ets.new(name, [:set, :protected, :named_table, read_concurrency: true])

        :error ->
          if Keyword.get(opts, :name, __MODULE__) == __MODULE__ do
            :ets.new(@route_table, [:set, :protected, :named_table, read_concurrency: true])
          else
            :ets.new(@route_table, [:set, :protected, read_concurrency: true])
          end
      end

    base_dir =
      Keyword.get_lazy(opts, :base_dir, fn ->
        Application.get_env(
          :world_server,
          :world_instances_dir,
          Path.join(System.tmp_dir!(), "voxim_world_instances")
        )
      end)

    sweep_interval_ms =
      Keyword.get(
        opts,
        :sweep_interval_ms,
        Application.get_env(:world_server, :world_sweep_interval_ms, @default_sweep_interval_ms)
      )

    scene_supervisor = Keyword.get(opts, :scene_supervisor, @default_scene_supervisor)
    first_scene_id = Keyword.get(opts, :first_scene_id, @default_first_scene_id)

    sweep_timer = schedule_sweep(sweep_interval_ms)

    state = %__MODULE__{
      route_table: table,
      scene_supervisor: scene_supervisor,
      base_dir: base_dir,
      sweep_interval_ms: sweep_interval_ms,
      sweep_timer: sweep_timer,
      next_scene_id: first_scene_id,
      instances: %{},
      monitors: %{}
    }

    worlds =
      Keyword.get(
        opts,
        :parallel_worlds,
        Application.get_env(:world_server, :parallel_worlds, [])
      )

    Enum.reduce_while(worlds, {:ok, state}, fn attrs, {:ok, s} ->
      {scene_id, profile} = Map.pop!(attrs, :scene_id)

      with {:ok, valid} <- WorldProfile.mmo_default(profile),
           {:ok, _, next} <- start_pair(s, valid, scene_id: scene_id, log: OverlayLog.Db) do
        {:cont, {:ok, next}}
      else
        {:error, reason} ->
          Logger.error("parallel_world_failed scene_id=#{scene_id} reason=#{inspect(reason)}")
          terminate(reason, s)
          {:halt, {:stop, {:parallel_world_failed, scene_id, reason}}}
      end
    end)
  end

  defp start_pair(state, valid, opts) do
    with :ok <- ensure_not_running(state, valid.world_id),
         {:ok, scene_id, next_scene_id} <- allocate_scene_id(state, opts),
         :ok <- prepare_instance_dir(valid, state.base_dir, opts),
         {:ok, entry} <- boot_pair(state, valid, scene_id, 1, opts) do
      state =
        state
        |> Map.put(:next_scene_id, next_scene_id)
        |> register_entry(entry)

      Logger.info(
        "world_instance_started world_id=#{valid.world_id} scene_id=#{entry.scene_id} " <>
          "kind=#{valid.kind} scene_epoch=#{entry.scene_epoch} " <>
          "storage_mode=#{valid.isolation.storage_mode} account_isolation=#{valid.isolation.account_isolation}"
      )

      {:ok, entry, state}
    end
  end

  @impl true
  def handle_call({:start_instance, profile, opts}, _from, state) do
    with {:ok, valid} <- WorldProfile.validate(profile),
         {:ok, entry, next} <- start_pair(state, valid, opts) do
      {:reply, {:ok, summarize_entry(entry, now_ms())}, next}
    else
      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  def handle_call({:stop_instance, world_id, opts}, _from, state) do
    case Map.fetch(state.instances, world_id) do
      :error ->
        {:reply, {:error, :unknown_world}, state}

      {:ok, entry} ->
        reason = Keyword.get(opts, :reason, :requested)
        state = teardown_entry(state, entry, reason)
        {:reply, :ok, state}
    end
  end

  def handle_call({:save_snapshot, world_id}, _from, state) do
    case Map.fetch(state.instances, world_id) do
      :error ->
        {:reply, {:error, :unknown_world}, state}

      {:ok, entry} ->
        case do_save_snapshot(entry) do
          {:ok, meta} ->
            updated = %{entry | snapshot_saved_at_us: meta.saved_at_us}
            state = put_in(state.instances[world_id], updated)

            Logger.info(
              "world_instance_snapshot_saved world_id=#{world_id} seq=#{meta.seq} files=#{length(meta.files)}"
            )

            {:reply, {:ok, meta}, state}

          {:error, _} = error ->
            {:reply, error, state}
        end
    end
  end

  def handle_call({:reset_instance, world_id, opts}, _from, state) do
    case Map.fetch(state.instances, world_id) do
      :error ->
        {:reply, {:error, :unknown_world}, state}

      {:ok, %{profile: %{isolation: %{storage_mode: :persistent}}}} ->
        {:reply, {:error, :reset_forbidden_for_persistent_world}, state}

      {:ok, %{log_mod: log_mod}} when log_mod != OverlayLog.File ->
        {:reply, {:error, :unsupported_log_backend}, state}

      {:ok, entry} ->
        force? = Keyword.get(opts, :force, false)

        case check_reset_occupancy(entry.scene_pid, force?) do
          {:error, reason} ->
            {:reply, {:error, reason}, state}

          :ok ->
            # 1. 先摘除路由切断新入场，再获取实时在线成员并驱逐，最后停掉旧 {Scene, World}
            state = unregister_entry(state, entry)
            evict_online_players(entry.scene_pid, @leave_reason_scene_unavailable)
            stop_pair(state.scene_supervisor, entry)

            Logger.info(
              "world_instance_stopped world_id=#{world_id} scene_id=#{entry.scene_id} reason=reset"
            )

            # 2. 经 VoxelRegion.World 公共 API 清空可变日志并按需从快照恢复（无快照则回退干净模板初态）
            case World.restore_file_snapshot(entry.instance_root, entry.snapshot_dir) do
              {:ok, from_snapshot?} ->
                next_epoch = entry.scene_epoch + 1

                # 3. 以相同 scene_id + 新 scene_epoch 重拉 {World, Scene}
                case boot_pair(state, entry.profile, entry.scene_id, next_epoch, entry.boot_opts) do
                  {:ok, fresh} ->
                    state = register_entry(state, fresh)

                    Logger.info(
                      "world_instance_reset world_id=#{world_id} scene_id=#{fresh.scene_id} " <>
                        "scene_epoch=#{fresh.scene_epoch} from_snapshot=#{from_snapshot?}"
                    )

                    {:reply, {:ok, summarize_entry(fresh, now_ms())}, state}

                  {:error, reason} ->
                    if entry.profile.isolation.storage_mode == :ephemeral do
                      _ = File.rm_rf(entry.instance_root)
                    end

                    {:reply, {:error, {:reset_reboot_failed, reason}}, state}
                end

              {:error, reason} ->
                if entry.profile.isolation.storage_mode == :ephemeral do
                  _ = File.rm_rf(entry.instance_root)
                end

                {:reply, {:error, {:reset_restore_failed, reason}}, state}
            end
        end
    end
  end

  def handle_call(:observe, _from, state) do
    now = now_ms()

    summaries =
      state.instances
      |> Map.values()
      |> Enum.sort_by(& &1.world_id)
      |> Enum.map(&summarize_entry(&1, now))

    {:reply, %{instances: summaries, count: length(summaries)}, state}
  end

  def handle_call({:observe_world, world_id}, _from, state) do
    case Map.fetch(state.instances, world_id) do
      {:ok, entry} -> {:reply, {:ok, summarize_entry(entry, now_ms())}, state}
      :error -> {:reply, {:error, :unknown_world}, state}
    end
  end

  @impl true
  def handle_info(:sweep_idle, state) do
    state = sweep_idle_instances(state, now_ms())
    {:noreply, %{state | sweep_timer: schedule_sweep(state.sweep_interval_ms)}}
  end

  def handle_info({:DOWN, ref, :process, pid, reason}, state) do
    case Map.pop(state.monitors, ref) do
      {nil, _} ->
        {:noreply, state}

      {{world_id, role}, monitors} ->
        state = %{state | monitors: monitors}

        case Map.fetch(state.instances, world_id) do
          {:ok, entry} ->
            Logger.warning(
              "world_instance_process_down world_id=#{world_id} role=#{role} " <>
                "pid=#{inspect(pid)} reason=#{inspect(reason)}"
            )

            {:noreply, teardown_entry(state, entry, {:crash, role, reason})}

          :error ->
            {:noreply, state}
        end
    end
  end

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if state.sweep_timer, do: Process.cancel_timer(state.sweep_timer)

    Enum.each(state.instances, fn {_world_id, entry} ->
      unpublish_route(state.route_table, entry)
      evict_online_players(entry.scene_pid, @leave_reason_scene_unavailable)
      stop_pair(state.scene_supervisor, entry)

      if entry.profile.isolation.storage_mode == :ephemeral do
        _ = File.rm_rf(entry.instance_root)
      end
    end)

    try do
      :ets.delete(state.route_table)
    rescue
      ArgumentError -> :ok
    end

    :ok
  end

  # ---- 实例启动与停机

  defp ensure_not_running(state, world_id) do
    cond do
      Map.has_key?(state.instances, world_id) ->
        {:error, :already_started}

      WorldRegistry.whereis(world_id) != nil ->
        {:error, :world_already_registered}

      true ->
        :ok
    end
  end

  defp allocate_scene_id(state, opts) do
    static_routes = Application.get_env(:world_server, :movement_routes, %{})

    case Keyword.fetch(opts, :scene_id) do
      {:ok, id} when is_integer(id) and id > 0 ->
        if scene_id_in_use?(state, static_routes, id) do
          {:error, :scene_id_in_use}
        else
          {:ok, id, max(state.next_scene_id, id + 1)}
        end

      {:ok, _} ->
        {:error, :invalid_scene_id}

      :error ->
        id = next_free_scene_id(state, static_routes, state.next_scene_id)
        {:ok, id, id + 1}
    end
  end

  defp next_free_scene_id(state, static_routes, candidate) do
    if scene_id_in_use?(state, static_routes, candidate) do
      next_free_scene_id(state, static_routes, candidate + 1)
    else
      candidate
    end
  end

  defp scene_id_in_use?(state, static_routes, id) do
    Map.has_key?(static_routes, id) or
      Enum.any?(state.instances, fn {_, e} -> e.scene_id == id end)
  end

  defp prepare_instance_dir(profile, base_dir, opts) do
    instance_root = Keyword.get(opts, :root, Path.join(base_dir, profile.world_id))

    if profile.isolation.storage_mode == :ephemeral and File.exists?(instance_root) do
      case File.rm_rf(instance_root) do
        {:ok, _} -> :ok
        {:error, reason, _} -> {:error, {:ephemeral_cleanup_failed, reason}}
      end
    else
      :ok
    end
  end

  defp boot_pair(state, %WorldProfile{} = profile, scene_id, scene_epoch, opts) do
    world_id = profile.world_id
    instance_root = Keyword.get(opts, :root, Path.join(state.base_dir, world_id))
    snapshot_dir = Path.join(instance_root, ".snapshot")
    log_mod = Keyword.get(opts, :log, OverlayLog.File)

    with {:ok, fine32} <- fine32_metadata(profile.template),
         {:ok, source, source_opts} <- resolve_source_opts(profile, instance_root, opts),
         {:ok, scene_config} <- resolve_scene_config(profile, opts),
         :ok <- File.mkdir_p(instance_root),
         edit_bounds = edit_bounds_from_config(scene_config),
         # 与主世界相同，只有显式配置有限液体域才激活海水模拟，避免将整座港口视作沙盒水槽。
         liquid_bounds =
           Keyword.get_lazy(opts, :liquid_bounds, fn ->
             if match?({:city_bundle, _}, profile.template), do: nil, else: edit_bounds
           end),
         world_opts =
           ([
              root: instance_root,
              source: source,
              log: log_mod,
              world_id: world_id,
              world_profile: profile,
              restart: :temporary
            ]
            |> maybe_put_opt(:liquid_bounds, liquid_bounds)) ++ source_opts,
         {:ok, world_pid} <- WorldRegistry.start_world(world_id, world_opts) do
      scene_opts =
        [
          scene_id: scene_id,
          scene_epoch: scene_epoch,
          world_ref: world_pid,
          world_profile: profile,
          config: initial_scene_config(profile.template, scene_config)
        ]
        |> maybe_put_opt(:sink, Keyword.get(opts, :sink))

      scene_child_spec = Supervisor.child_spec({Scene, scene_opts}, restart: :temporary)

      case DynamicSupervisor.start_child(state.scene_supervisor, scene_child_spec) do
        {:ok, scene_pid} ->
          budget =
            if match?({:city_bundle, _}, profile.template),
              do: @city_ready_timeout_ms,
              else: @ready_timeout_ms

          case wait_scene_ready(scene_pid, now_ms() + budget) do
            :ok ->
              now = now_ms()

              {:ok,
               %{
                 world_id: world_id,
                 profile: profile,
                 fine32: fine32,
                 scene_id: scene_id,
                 scene_epoch: scene_epoch,
                 world_pid: world_pid,
                 scene_pid: scene_pid,
                 edit_bounds: edit_bounds,
                 log_mod: log_mod,
                 world_monitor: nil,
                 scene_monitor: nil,
                 instance_root: instance_root,
                 snapshot_dir: snapshot_dir,
                 snapshot_saved_at_us: snapshot_mtime_us(snapshot_dir),
                 boot_opts: opts,
                 started_at_ms: now,
                 idle_since_ms: now
               }}

            {:error, reason} ->
              _ = stop_child_scene(state.scene_supervisor, scene_pid)
              _ = WorldRegistry.stop_world(world_id)
              {:error, {:scene_not_ready, reason}}
          end

        {:error, reason} ->
          _ = WorldRegistry.stop_world(world_id)
          {:error, {:scene_start_failed, reason}}
      end
    end
  end

  # 流送城市仅用出生点的完整 XYZ 窗口初始化碰撞，世界编辑边界仍取整包。
  defp initial_scene_config(
         {:city_bundle, _},
         %{"collision_window_radius_tiles" => r, "spawn_probes_m" => [pos | _]} = raw
       )
       when r > 0 do
    {lo, hi} = VoxelRegion.CollisionStream.box(List.to_tuple(pos), r)
    %{raw | "l0_min" => Tuple.to_list(lo), "l0_max_exclusive" => Tuple.to_list(hi)}
  end

  defp initial_scene_config(_, raw), do: raw

  defp resolve_source_opts(%WorldProfile{template: {:flat, flat_opts}}, _root, opts) do
    source = Keyword.get(opts, :source, FlatStore)
    size_m = Map.fetch!(flat_opts, :size_m)
    floor_depth_m = Map.get(flat_opts, :floor_depth_m, 16)
    {:ok, source, [size_m: size_m, floor_depth_m: floor_depth_m]}
  end

  defp resolve_source_opts(%WorldProfile{template: {:city_bundle, city}}, _root, opts) do
    # 青岚作者目录引用自身运行目录的子定义，城市不能继承跨世界引用。
    catalog = Application.get_env(:world_server, :city_prefab_catalog_path)
    source_opts = Keyword.get(opts, :source_opts, bundle_dir: city.bundle_dir)

    {:ok, Keyword.get(opts, :source, CityBundleStore),
     [prefab_catalog_path: catalog] ++ source_opts}
  end

  defp resolve_source_opts(_profile, _root, opts) do
    case Keyword.fetch(opts, :source) do
      {:ok, source} -> {:ok, source, Keyword.get(opts, :source_opts, [])}
      :error -> {:error, :missing_source}
    end
  end

  defp resolve_scene_config(%WorldProfile{template: {:flat, flat_opts}} = profile, opts) do
    case Keyword.fetch(opts, :scene_config) do
      {:ok, config} when is_map(config) ->
        {:ok, config}

      {:ok, _} ->
        {:error, :invalid_scene_config}

      :error ->
        size_m = Map.fetch!(flat_opts, :size_m)
        floor_depth_m = Map.get(flat_opts, :floor_depth_m, 16)
        {:ok, build_flat_scene_config(size_m, floor_depth_m, profile.movement_profile)}
    end
  end

  defp resolve_scene_config(%WorldProfile{template: {:city_bundle, city}} = profile, opts) do
    case Keyword.fetch(opts, :scene_config) do
      :error -> CityBundleStore.scene(city.bundle_dir, profile.world_id)
      result -> result
    end
  end

  defp resolve_scene_config(_profile, opts) do
    case Keyword.fetch(opts, :scene_config) do
      {:ok, config} when is_map(config) -> {:ok, config}
      {:ok, _} -> {:error, :invalid_scene_config}
      :error -> {:error, :missing_scene_config}
    end
  end

  # 冷启动可能正安装首份碰撞，观察 RPC 与轮询共享同一个单调时钟期限。
  defp wait_scene_ready(scene_pid, deadline) do
    remaining = deadline - now_ms()

    if remaining <= 0 do
      {:error, :timeout}
    else
      case safe_scene_observe(scene_pid, remaining) do
        {:ok, %{initialized: true, failure: nil}} ->
          :ok

        {:ok, %{failure: failure}} when failure != nil ->
          {:error, failure}

        {:ok, _} ->
          Process.sleep(min(@ready_poll_interval_ms, remaining))
          wait_scene_ready(scene_pid, deadline)

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp register_entry(state, entry) do
    world_mon = Process.monitor(entry.world_pid)
    scene_mon = Process.monitor(entry.scene_pid)
    entry = %{entry | world_monitor: world_mon, scene_monitor: scene_mon}

    publish_route(state.route_table, entry)

    monitors =
      state.monitors
      |> Map.put(world_mon, {entry.world_id, :world})
      |> Map.put(scene_mon, {entry.world_id, :scene})

    %{
      state
      | instances: Map.put(state.instances, entry.world_id, entry),
        monitors: monitors
    }
  end

  defp unregister_entry(state, entry) do
    if entry.world_monitor, do: Process.demonitor(entry.world_monitor, [:flush])
    if entry.scene_monitor, do: Process.demonitor(entry.scene_monitor, [:flush])

    unpublish_route(state.route_table, entry)

    monitors =
      state.monitors
      |> Map.delete(entry.world_monitor)
      |> Map.delete(entry.scene_monitor)

    %{
      state
      | instances: Map.delete(state.instances, entry.world_id),
        monitors: monitors
    }
  end

  defp teardown_entry(state, entry, reason) do
    # 先摘除 ETS 动态路由切断新入场，再驱逐存量在线玩家并停机，防止驱逐窗口准入竞态。
    state = unregister_entry(state, entry)
    evict_online_players(entry.scene_pid, @leave_reason_scene_unavailable)
    stop_pair(state.scene_supervisor, entry)

    if entry.profile.isolation.storage_mode == :ephemeral do
      _ = File.rm_rf(entry.instance_root)
    end

    Logger.info(
      "world_instance_stopped world_id=#{entry.world_id} scene_id=#{entry.scene_id} reason=#{inspect(reason)}"
    )

    state
  end

  defp stop_pair(scene_supervisor, entry) do
    _ = stop_child_scene(scene_supervisor, entry.scene_pid)
    _ = WorldRegistry.stop_world(entry.world_id)
    :ok
  end

  defp stop_child_scene(scene_supervisor, scene_pid) do
    if Process.alive?(scene_pid) do
      DynamicSupervisor.terminate_child(scene_supervisor, scene_pid)
    else
      :ok
    end
  catch
    :exit, _ -> :ok
  end

  # ---- 玩家驱逐（停机/强制重置前干净断开 Gate Sink 与 Player）

  defp check_reset_occupancy(_scene_pid, true), do: :ok

  defp check_reset_occupancy(scene_pid, false) do
    case online_characters(scene_pid, @observe_rpc_timeout_ms) do
      {:ok, []} -> :ok
      {:ok, [_ | _]} -> {:error, :players_online}
      {:error, _reason} -> {:error, :scene_unavailable}
    end
  end

  defp evict_online_players(scene_pid, leave_reason) do
    case online_characters(scene_pid, 1_000) do
      {:ok, characters} -> evict_characters(scene_pid, characters, leave_reason)
      {:error, _} -> :ok
    end
  end

  defp online_characters(scene_pid, timeout_ms) do
    case safe_scene_observe(scene_pid, timeout_ms) do
      {:ok, %{characters: chars}} when is_list(chars) -> {:ok, chars}
      {:ok, _} -> {:ok, []}
      {:error, reason} -> {:error, reason}
    end
  end

  defp evict_characters(_scene_pid, [], _leave_reason), do: :ok

  defp evict_characters(scene_pid, characters, leave_reason) do
    Enum.each(characters, fn
      %{identity: identity} when identity != nil ->
        try do
          _ = Scene.leave(scene_pid, identity, leave_reason, 5_000)
        catch
          :exit, _ -> :ok
        end

      _ ->
        :ok
    end)
  end

  # ---- 快照与重置

  defp do_save_snapshot(%{log_mod: log_mod}) when log_mod != OverlayLog.File do
    {:error, :unsupported_log_backend}
  end

  defp do_save_snapshot(entry) do
    tmp_dir = "#{entry.snapshot_dir}.tmp.#{:erlang.unique_integer([:positive, :monotonic])}"
    prev_dir = "#{entry.snapshot_dir}.prev.#{:erlang.unique_integer([:positive, :monotonic])}"

    with :ok <- safe_world_compact(entry.world_pid),
         {:ok, %{seq: seq, files: copied}} <- safe_world_export_snapshot(entry.world_pid, tmp_dir),
         :ok <- atomic_swap_dir(tmp_dir, entry.snapshot_dir, prev_dir) do
      saved_at_us = System.system_time(:microsecond)

      {:ok,
       %{
         world_id: entry.world_id,
         seq: seq,
         snapshot_dir: entry.snapshot_dir,
         files: copied,
         saved_at_us: saved_at_us
       }}
    else
      {:error, _} = error ->
        _ = File.rm_rf(tmp_dir)
        error
    end
  end

  # 两阶段原子目录替换：先将旧快照改名为 prev，再将 tmp 改名为正式快照，成功后删除 prev；失败回滚旧快照。
  defp atomic_swap_dir(tmp_dir, target_dir, prev_dir) do
    had_prev? = File.dir?(target_dir)

    with :ok <- if(had_prev?, do: File.rename(target_dir, prev_dir), else: :ok) do
      case File.rename(tmp_dir, target_dir) do
        :ok ->
          if had_prev?, do: _ = File.rm_rf(prev_dir)
          :ok

        {:error, reason} ->
          if had_prev?, do: _ = File.rename(prev_dir, target_dir)
          {:error, {:snapshot_swap_failed, reason}}
      end
    else
      {:error, reason} ->
        {:error, {:snapshot_backup_failed, reason}}
    end
  end

  # ---- 空载超时回收

  defp sweep_idle_instances(state, now) do
    Enum.reduce(state.instances, state, fn {world_id, _entry}, acc ->
      # 防止前面循环已摘除
      case Map.fetch(acc.instances, world_id) do
        :error ->
          acc

        {:ok, %{profile: %{quota: %{idle_ttl_s: :infinity}}}} ->
          acc

        {:ok, current} ->
          ttl_s = current.profile.quota.idle_ttl_s

          case online_count(current.scene_pid, @observe_rpc_timeout_ms) do
            {:error, _reason} ->
              # Scene 繁忙或短暂超时时绝不伪装成 0 人在线误回收活房间。
              acc

            {:ok, online} when online > 0 ->
              put_in(acc.instances[world_id], %{current | idle_since_ms: nil})

            {:ok, 0} ->
              cond do
                current.idle_since_ms == nil ->
                  put_in(acc.instances[world_id], %{current | idle_since_ms: now})

                now - current.idle_since_ms >= ttl_s * 1_000 ->
                  teardown_entry(acc, current, :idle_ttl_expired)

                true ->
                  acc
              end
          end
      end
    end)
  end

  # ---- 路由发布与汇总

  defp publish_route(table, entry) do
    route = %{
      scene_ref: entry.scene_pid,
      scene_epoch: entry.scene_epoch,
      world_ref: entry.world_pid,
      world_id: entry.world_id,
      world_profile: entry.profile,
      fine32: entry.fine32,
      edit_bounds: entry.edit_bounds
    }

    :ets.insert(table, [
      {entry.scene_id, route},
      {{:by_world, entry.world_id}, {entry.scene_id, route}}
    ])
  end

  defp edit_bounds_from_config(%{"l0_min" => [x0, y0, z0], "l0_max_exclusive" => [x1, y1, z1]}) do
    {{x0 * @region_size, y0 * @region_size, z0 * @region_size},
     {x1 * @region_size, y1 * @region_size, z1 * @region_size}}
  end

  defp edit_bounds_from_config(_), do: nil

  defp unpublish_route(table, entry) do
    :ets.delete(table, entry.scene_id)
    :ets.delete(table, {:by_world, entry.world_id})
  end

  defp summarize_entry(entry, now) do
    online =
      case online_count(entry.scene_pid, @observe_rpc_timeout_ms) do
        {:ok, count} -> count
        {:error, _} -> nil
      end

    {seq, resident_pages} = safe_world_stats(entry.world_pid, @observe_rpc_timeout_ms)

    idle_ms =
      cond do
        is_integer(online) and online > 0 -> 0
        online == nil -> 0
        entry.idle_since_ms == nil -> 0
        true -> max(now - entry.idle_since_ms, 0)
      end

    %{
      world_id: entry.world_id,
      kind: entry.profile.kind,
      scene_id: entry.scene_id,
      scene_epoch: entry.scene_epoch,
      world_pid: entry.world_pid,
      scene_pid: entry.scene_pid,
      storage_mode: entry.profile.isolation.storage_mode,
      account_isolation: entry.profile.isolation.account_isolation,
      profile_revision: entry.profile.profile_revision,
      seq: seq,
      resident_pages: resident_pages,
      online_players: online,
      idle_ms: idle_ms,
      snapshot_saved?: entry.snapshot_saved_at_us != nil or File.dir?(entry.snapshot_dir),
      started_at_ms: entry.started_at_ms
    }
  end

  defp snapshot_mtime_us(snapshot_dir) do
    case File.stat(snapshot_dir, time: :posix) do
      {:ok, %{type: :directory, mtime: mtime}} -> mtime * 1_000_000
      _ -> nil
    end
  end

  defp online_count(scene_pid, timeout_ms) do
    case safe_scene_observe(scene_pid, timeout_ms) do
      {:ok, %{character_count: n}} when is_integer(n) -> {:ok, n}
      {:ok, %{characters: list}} when is_list(list) -> {:ok, length(list)}
      {:ok, _} -> {:ok, 0}
      {:error, reason} -> {:error, reason}
    end
  end

  defp safe_scene_observe(scene_pid, timeout_ms) do
    {:ok, Scene.observe(scene_pid, timeout_ms)}
  catch
    :exit, reason -> {:error, reason}
  end

  defp safe_world_stats(world_pid, timeout_ms) do
    seq =
      try do
        World.seq(world_pid, timeout_ms)
      catch
        :exit, _ -> nil
      end

    resident_pages =
      try do
        case World.stats(world_pid, timeout_ms) do
          %{resident_pages: rp} -> rp
          _ -> nil
        end
      catch
        :exit, _ -> nil
      end

    {seq, resident_pages}
  end

  defp safe_world_compact(world_pid) do
    World.compact(world_pid)
  catch
    :exit, reason -> {:error, {:world_compact_exit, reason}}
  end

  defp safe_world_export_snapshot(world_pid, target_dir) do
    World.export_file_snapshot(world_pid, target_dir)
  catch
    :exit, reason -> {:error, {:world_snapshot_exit, reason}}
  end

  defp schedule_sweep(interval_ms) when is_integer(interval_ms) and interval_ms > 0 do
    Process.send_after(self(), :sweep_idle, interval_ms)
  end

  defp schedule_sweep(_), do: nil

  defp now_ms, do: System.monotonic_time(:millisecond)

  defp maybe_put_opt(opts, _key, nil), do: opts
  defp maybe_put_opt(opts, key, value), do: Keyword.put(opts, key, value)

  defp apply_movement_overrides(base, nil), do: base

  defp apply_movement_overrides(base, %SessionProfile{} = mp) do
    mp |> Map.from_struct() |> then(&apply_movement_overrides(base, &1))
  end

  defp apply_movement_overrides(base, overrides) when is_map(overrides) do
    Enum.reduce(overrides, base, fn {k, v}, acc ->
      Map.put(acc, Atom.to_string(k), v)
    end)
  end
end
