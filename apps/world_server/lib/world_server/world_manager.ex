defmodule WorldServer.WorldManager do
  @moduledoc """
  分类：全局系统功能（多世界动态实例管理器，S2）。

  决策稿：`docs/10-active/cross-cutting/2026-12-17-modular-sandbox-world-profile-design.md`。
  职责正交单一：
  - 按已校验的 `MmoContracts.WorldProfile` 原子拉起并管理一对 `{VoxelRegion.World, SceneServer.Movement.Scene}`（`WorldInstance`）；
  - 独占维护动态路由只读 ETS 表（`WorldServer.Movement.route/1` 与 `route_by_world/1` 无锁查询），绝不并发篡改全局 `Application.put_env`；
  - 自维护活性不变量：监视每个实例的 `World` 与 `Scene` 进程（单侧崩溃自动回收对端并摘除路由），并按 `quota.idle_ttl_s` 定时回收空闲沙盒世界；
  - 提供快照保存（`save_snapshot/2`）、一键回档重置（`reset_instance/2`，显式拒绝 `:persistent` 世界）与只读 CLI 观测（`observe/0,1`）。
  """

  use GenServer
  require Logger

  alias MmoContracts.WorldProfile
  alias SceneServer.Movement.Scene
  alias VoxelRegion.{FlatStore, OverlayLog, World, WorldRegistry}

  @default_route_table :world_server_dynamic_routes
  @default_scene_supervisor WorldServer.WorldInstanceSceneSupervisor
  @default_base_scene_id 10_000
  @default_sweep_ms 5_000
  @scene_ready_attempts 200
  @scene_ready_sleep_ms 25

  @mutable_files ["overlay.log", "overlay.log.checkpoint", "pages.etf"]

  # ---- 公共 API

  @doc "启动多世界实例管理器；测试可注入独立的 `name`、`route_table`、`scene_supervisor`、`base_dir` 与 `clock_fn`。"
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, if(name, do: [name: name], else: []))
  end

  @doc "按 `WorldProfile` 动态启动一对隔离的 `{VoxelRegion.World, Scene}` 并登记路由。"
  @spec start_instance(GenServer.server(), WorldProfile.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def start_instance(manager \\ __MODULE__, %WorldProfile{} = profile, opts \\ [])
      when is_list(opts) do
    GenServer.call(manager, {:start_instance, profile, opts}, 60_000)
  end

  @doc "停止并摘除指定动态世界实例；`:ephemeral` 世界同时回收其临时目录。"
  @spec stop_instance(GenServer.server(), String.t(), atom()) :: :ok | {:error, :unknown_world}
  def stop_instance(manager \\ __MODULE__, world_id, reason \\ :operator)
      when is_binary(world_id) and is_atom(reason) do
    GenServer.call(manager, {:stop_instance, world_id, reason}, 30_000)
  end

  @doc "压实并保存当前世界的可变快照（`overlay.log*` / `pages.etf` / `prefabs/`），供后续一键重置回档。"
  @spec save_snapshot(GenServer.server(), String.t()) :: {:ok, map()} | {:error, term()}
  def save_snapshot(manager \\ __MODULE__, world_id) when is_binary(world_id) do
    GenServer.call(manager, {:save_snapshot, world_id}, 60_000)
  end

  @doc "一键重置世界至最近快照（无快照则回到纯净模板基线），保持原 `scene_id` 并递增 `scene_epoch`；拒绝 `:persistent` 世界。"
  @spec reset_instance(GenServer.server(), String.t()) :: {:ok, map()} | {:error, term()}
  def reset_instance(manager \\ __MODULE__, world_id) when is_binary(world_id) do
    GenServer.call(manager, {:reset_instance, world_id}, 60_000)
  end

  @doc "只读 CLI 观测全部动态世界实例摘要。"
  @spec observe() :: [map()]
  def observe, do: observe(__MODULE__)

  @doc "只读 CLI 观测：传入字符串 `world_id` 时查单实例详情，传入 manager 服务器时查全部摘要。"
  @spec observe(GenServer.server() | String.t()) ::
          [map()] | {:ok, map()} | {:error, :unknown_world}
  def observe(world_id) when is_binary(world_id), do: observe(__MODULE__, world_id)
  def observe(manager), do: GenServer.call(manager, :observe)

  @doc "只读 CLI 观测指定管理器上的单个动态世界实例详情。"
  @spec observe(GenServer.server(), String.t()) :: {:ok, map()} | {:error, :unknown_world}
  def observe(manager, world_id) when is_binary(world_id),
    do: GenServer.call(manager, {:observe, world_id})

  @doc "触发一次立即空闲扫描（供确定性测试与运维 CLI 使用，复用与定时器同一路径）。"
  @spec sweep_idle_now(GenServer.server()) :: :ok
  def sweep_idle_now(manager \\ __MODULE__), do: GenServer.call(manager, :sweep_idle_now, 30_000)

  @doc "无锁 ETS 查询动态 `scene_id` 路由（供 `WorldServer.Movement.route/1` 调用）。"
  @spec lookup_route(integer(), atom() | :ets.tid()) :: {:ok, map()} | :error
  def lookup_route(scene_id, table \\ @default_route_table) when is_integer(scene_id) do
    case :ets.lookup(table, {:scene, scene_id}) do
      [{_, route}] -> {:ok, route}
      [] -> :error
    end
  rescue
    ArgumentError -> :error
  end

  @doc "无锁 ETS 按 `world_id` 查询 `{scene_id, route}`。"
  @spec lookup_route_by_world(String.t(), atom() | :ets.tid()) ::
          {:ok, integer(), map()} | {:error, :unknown_world}
  def lookup_route_by_world(world_id, table \\ @default_route_table) when is_binary(world_id) do
    with [{_, scene_id}] <- :ets.lookup(table, {:world, world_id}),
         [{_, route}] <- :ets.lookup(table, {:scene, scene_id}) do
      {:ok, scene_id, route}
    else
      _ -> {:error, :unknown_world}
    end
  rescue
    ArgumentError -> {:error, :unknown_world}
  end

  @doc "无锁列出当前全部动态路由 `%{scene_id => route}`（供 `WorldServer.Movement.character_owner/1` 遍历）。"
  @spec list_routes(atom() | :ets.tid()) :: %{optional(integer()) => map()}
  def list_routes(table \\ @default_route_table) do
    :ets.select(table, [{{{:scene, :"$1"}, :"$2"}, [], [{{:"$1", :"$2"}}]}])
    |> Map.new()
  rescue
    ArgumentError -> %{}
  end

  @doc "根据 `WorldProfile.template` 构造匹配的默认 `Scene` 几何与移动基础配置。"
  @spec build_scene_config(WorldProfile.t(), keyword()) :: map()
  def build_scene_config(profile, opts \\ [])

  def build_scene_config(%WorldProfile{template: {:flat, %{size_m: size_m}}}, opts) do
    half = div(size_m, 2)
    region_min = Integer.floor_div(-half, 64)
    region_max = Integer.floor_div(half - 1, 64) + 1
    margin = min(2.0, half / 2.0)

    %{
      "schema" => "voxim-m1-demo-v1",
      "l0_min" => [region_min, -1, region_min],
      "l0_max_exclusive" => [region_max, 1, region_max],
      "travel_min_m" => [-half + margin, -16.0, -half + margin],
      "travel_max_exclusive_m" => [half - margin, 60.0, half - margin],
      "spawn_probes_m" => [
        [0.5, 4.0, 0.5],
        [2.5, 4.0, 0.5],
        [-2.5, 4.0, 0.5],
        [0.5, 4.0, 2.5],
        [0.5, 4.0, -2.5],
        [2.5, 4.0, 2.5],
        [-2.5, 4.0, -2.5],
        [2.5, 4.0, -2.5]
      ],
      "spawn_min_y_m" => -12.0,
      "profile" => Keyword.get(opts, :default_movement_profile, default_movement_profile_map())
    }
  end

  def build_scene_config(%WorldProfile{}, opts) do
    Keyword.fetch!(opts, :scene_config)
  end

  # ---- GenServer 回调

  @impl true
  def init(opts) do
    route_table_opt = Keyword.get(opts, :route_table, @default_route_table)

    route_table =
      case route_table_opt do
        :anonymous ->
          :ets.new(:world_server_dynamic_routes_anon, [:public, :set, read_concurrency: true])

        name when is_atom(name) ->
          :ets.new(name, [:named_table, :public, :set, read_concurrency: true])
      end

    base_dir =
      Keyword.get(
        opts,
        :base_dir,
        Application.get_env(
          :world_server,
          :sandbox_worlds_dir,
          Path.join(System.tmp_dir!(), "voxim_worlds")
        )
      )

    File.mkdir_p!(base_dir)
    sweep_ms = Keyword.get(opts, :sweep_interval_ms, @default_sweep_ms)
    clock_fn = Keyword.get(opts, :clock_fn, fn -> System.monotonic_time(:millisecond) end)

    state = %{
      route_table: route_table,
      scene_supervisor: Keyword.get(opts, :scene_supervisor, @default_scene_supervisor),
      base_dir: base_dir,
      next_scene_id: Keyword.get(opts, :base_scene_id, @default_base_scene_id),
      sweep_ms: sweep_ms,
      clock_fn: clock_fn,
      instances: %{},
      monitors: %{}
    }

    if is_integer(sweep_ms) and sweep_ms > 0 do
      Process.send_after(self(), :sweep_idle, sweep_ms)
    end

    {:ok, state}
  end

  @impl true
  def handle_call({:start_instance, %WorldProfile{} = profile, opts}, _from, state) do
    with {:ok, valid} <- WorldProfile.validate(profile),
         :ok <- ensure_startable(state, valid.world_id) do
      scene_id = state.next_scene_id
      instance_root = Path.join(state.base_dir, valid.world_id)
      File.mkdir_p!(instance_root)

      case boot_pair(state, valid, scene_id, 1, instance_root, opts) do
        {:ok, entry, monitors} ->
          publish_route(state.route_table, entry)

          Logger.info(
            "world_instance_started world_id=#{entry.world_id} kind=#{entry.profile.kind} " <>
              "scene_id=#{entry.scene_id} scene_epoch=#{entry.scene_epoch}"
          )

          next = %{
            state
            | next_scene_id: scene_id + 1,
              instances: Map.put(state.instances, entry.world_id, entry),
              monitors: Map.merge(state.monitors, monitors)
          }

          {:reply, {:ok, instance_summary(entry, state.clock_fn.())}, next}

        {:error, reason} ->
          if valid.isolation.storage_mode == :ephemeral, do: File.rm_rf!(instance_root)
          {:reply, {:error, reason}, state}
      end
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call({:stop_instance, world_id, reason}, _from, state) do
    case Map.fetch(state.instances, world_id) do
      {:ok, entry} ->
        next = teardown_instance(state, entry, reason)
        {:reply, :ok, next}

      :error ->
        {:reply, {:error, :unknown_world}, state}
    end
  end

  def handle_call({:save_snapshot, world_id}, _from, state) do
    case Map.fetch(state.instances, world_id) do
      :error ->
        {:reply, {:error, :unknown_world}, state}

      {:ok, %{profile: %{isolation: %{storage_mode: :ephemeral}}}} ->
        {:reply, {:error, :snapshot_not_supported}, state}

      {:ok, entry} ->
        case do_save_snapshot(entry) do
          {:ok, meta} ->
            updated = %{entry | snapshot_saved_at_us: meta.saved_at_us}

            Logger.info(
              "world_snapshot_saved world_id=#{world_id} seq=#{meta.seq} files=#{length(meta.files)}"
            )

            {:reply, {:ok, meta},
             %{state | instances: Map.put(state.instances, world_id, updated)}}

          {:error, _} = error ->
            {:reply, error, state}
        end
    end
  end

  def handle_call({:reset_instance, world_id}, _from, state) do
    case Map.fetch(state.instances, world_id) do
      :error ->
        {:reply, {:error, :unknown_world}, state}

      {:ok, %{profile: %{isolation: %{storage_mode: :persistent}}}} ->
        {:reply, {:error, :reset_not_permitted}, state}

      {:ok, entry} ->
        next_epoch = entry.scene_epoch + 1
        state_after_stop = teardown_pair_keep_dir(state, entry)
        restore_mutable_from_snapshot!(entry)

        case boot_pair(
               state_after_stop,
               entry.profile,
               entry.scene_id,
               next_epoch,
               entry.instance_root,
               entry.boot_opts
             ) do
          {:ok, restarted, monitors} ->
            restarted = %{restarted | snapshot_saved_at_us: entry.snapshot_saved_at_us}
            publish_route(state_after_stop.route_table, restarted)

            Logger.info(
              "world_instance_reset world_id=#{world_id} scene_id=#{restarted.scene_id} " <>
                "scene_epoch=#{restarted.scene_epoch} from_snapshot=#{entry.snapshot_saved_at_us != nil}"
            )

            next = %{
              state_after_stop
              | instances: Map.put(state_after_stop.instances, world_id, restarted),
                monitors: Map.merge(state_after_stop.monitors, monitors)
            }

            {:reply, {:ok, instance_summary(restarted, state.clock_fn.())}, next}

          {:error, reason} ->
            {:reply, {:error, reason}, state_after_stop}
        end
    end
  end

  def handle_call(:observe, _from, state) do
    now = state.clock_fn.()

    summaries =
      state.instances
      |> Map.values()
      |> Enum.sort_by(& &1.scene_id)
      |> Enum.map(&instance_summary(&1, now))

    {:reply, summaries, state}
  end

  def handle_call({:observe, world_id}, _from, state) do
    case Map.fetch(state.instances, world_id) do
      {:ok, entry} -> {:reply, {:ok, instance_summary(entry, state.clock_fn.())}, state}
      :error -> {:reply, {:error, :unknown_world}, state}
    end
  end

  def handle_call(:sweep_idle_now, _from, state) do
    {:reply, :ok, sweep_idle(state)}
  end

  @impl true
  def handle_info(:sweep_idle, state) do
    next = sweep_idle(state)

    if is_integer(state.sweep_ms) and state.sweep_ms > 0 do
      Process.send_after(self(), :sweep_idle, state.sweep_ms)
    end

    {:noreply, next}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case Map.pop(state.monitors, ref) do
      {nil, _} ->
        {:noreply, state}

      {{world_id, role}, monitors} ->
        state = %{state | monitors: monitors}

        case Map.fetch(state.instances, world_id) do
          {:ok, entry} ->
            Logger.warning(
              "world_instance_process_down world_id=#{world_id} role=#{role} reason=#{inspect(reason)}"
            )

            {:noreply, teardown_instance(state, entry, :crash)}

          :error ->
            {:noreply, state}
        end
    end
  end

  @impl true
  def terminate(_reason, state) do
    Enum.each(state.instances, fn {_id, entry} ->
      unpublish_route(state.route_table, entry)
      stop_child_scene(state.scene_supervisor, entry.scene_pid)
      _ = WorldRegistry.stop_world(entry.world_id)
      if entry.profile.isolation.storage_mode == :ephemeral, do: File.rm_rf!(entry.instance_root)
    end)

    :ok
  end

  # ---- 内部编排辅助

  defp ensure_startable(_state, "main"), do: {:error, :reserved_world_id}

  defp ensure_startable(state, world_id) do
    cond do
      Map.has_key?(state.instances, world_id) -> {:error, :already_started}
      WorldRegistry.whereis(world_id) != nil -> {:error, :already_started}
      true -> :ok
    end
  end

  defp boot_pair(state, %WorldProfile{} = profile, scene_id, scene_epoch, instance_root, opts) do
    {source, source_opts} = resolve_source(profile, opts)

    world_opts =
      [
        source: source,
        root: instance_root,
        log: Keyword.get(opts, :log, OverlayLog.File),
        world_profile: profile,
        residency_idle_s: Keyword.get(opts, :residency_idle_s, 300)
      ]
      |> Keyword.merge(source_opts)
      |> maybe_put(:property_catalog_path, Keyword.get(opts, :property_catalog_path))
      |> maybe_put(:thermal_environment_path, Keyword.get(opts, :thermal_environment_path))
      |> maybe_put(:magic_catalog_path, Keyword.get(opts, :magic_catalog_path))
      |> maybe_put(:prefab_catalog_path, Keyword.get(opts, :prefab_catalog_path))
      |> maybe_put(:production_materials, Keyword.get(opts, :production_materials))
      |> maybe_put(:liquid_bounds, Keyword.get(opts, :liquid_bounds))

    with {:ok, world_pid} <- WorldRegistry.start_world(profile.world_id, world_opts),
         {:ok, world_dir} <- fetch_world_dir(world_pid) do
      scene_config =
        Keyword.get_lazy(opts, :scene_config, fn -> build_scene_config(profile, opts) end)

      scene_opts =
        [
          scene_id: scene_id,
          scene_epoch: scene_epoch,
          world_ref: world_pid,
          world_api: World,
          world_profile: profile,
          config: scene_config
        ]
        |> maybe_put(:clock, Keyword.get(opts, :scene_clock))
        |> maybe_put(:sink, Keyword.get(opts, :sink))
        |> maybe_put(:weather_ref, Keyword.get(opts, :weather_ref))

      case DynamicSupervisor.start_child(state.scene_supervisor, {Scene, scene_opts}) do
        {:ok, scene_pid} ->
          case wait_scene_ready(scene_pid, @scene_ready_attempts) do
            :ok ->
              w_ref = Process.monitor(world_pid)
              s_ref = Process.monitor(scene_pid)

              entry = %{
                world_id: profile.world_id,
                profile: profile,
                scene_id: scene_id,
                scene_epoch: scene_epoch,
                world_pid: world_pid,
                scene_pid: scene_pid,
                world_ref_mon: w_ref,
                scene_ref_mon: s_ref,
                instance_root: instance_root,
                world_dir: world_dir,
                snapshot_dir: Path.join(instance_root, ".snapshot"),
                snapshot_saved_at_us: nil,
                idle_since_ms: nil,
                started_at_ms: state.clock_fn.(),
                boot_opts: opts
              }

              {:ok, entry,
               %{w_ref => {profile.world_id, :world}, s_ref => {profile.world_id, :scene}}}

            {:error, reason} ->
              stop_child_scene(state.scene_supervisor, scene_pid)
              _ = WorldRegistry.stop_world(profile.world_id)
              {:error, reason}
          end

        {:error, reason} ->
          _ = WorldRegistry.stop_world(profile.world_id)
          {:error, {:scene_start_failed, reason}}
      end
    end
  end

  defp resolve_source(%WorldProfile{template: {:flat, %{size_m: size_m}}}, opts) do
    case Keyword.get(opts, :source) do
      nil -> {FlatStore, [size_m: size_m, floor_depth_m: Keyword.get(opts, :floor_depth_m, 16)]}
      custom -> {custom, Keyword.get(opts, :source_opts, [])}
    end
  end

  defp resolve_source(%WorldProfile{}, opts) do
    {Keyword.fetch!(opts, :source), Keyword.get(opts, :source_opts, [])}
  end

  defp fetch_world_dir(world_pid) do
    {source_mod, source_state} = World.source(world_pid)
    {:ok, source_mod.world_dir(source_state)}
  rescue
    _ -> {:error, :world_dir_unavailable}
  catch
    :exit, reason -> {:error, {:world_unavailable, reason}}
  end

  defp wait_scene_ready(scene_pid, attempts) when attempts > 0 do
    case safe_scene_observe(scene_pid) do
      {:ok, %{initialized: true}} ->
        :ok

      {:ok, %{failure: failure}} when failure != nil ->
        {:error, {:scene_init_failed, failure}}

      {:ok, _} ->
        Process.sleep(@scene_ready_sleep_ms)
        wait_scene_ready(scene_pid, attempts - 1)

      {:error, reason} ->
        {:error, {:scene_init_failed, reason}}
    end
  end

  defp wait_scene_ready(_scene_pid, 0), do: {:error, :scene_init_timeout}

  defp teardown_instance(state, entry, reason) do
    state = teardown_pair_keep_dir(state, entry)

    if entry.profile.isolation.storage_mode == :ephemeral do
      File.rm_rf!(entry.instance_root)
    end

    Logger.info(
      "world_instance_stopped world_id=#{entry.world_id} scene_id=#{entry.scene_id} reason=#{reason}"
    )

    state
  end

  defp teardown_pair_keep_dir(state, entry) do
    unpublish_route(state.route_table, entry)
    Process.demonitor(entry.world_ref_mon, [:flush])
    Process.demonitor(entry.scene_ref_mon, [:flush])
    stop_child_scene(state.scene_supervisor, entry.scene_pid)
    _ = WorldRegistry.stop_world(entry.world_id)

    monitors =
      state.monitors
      |> Map.delete(entry.world_ref_mon)
      |> Map.delete(entry.scene_ref_mon)

    %{
      state
      | instances: Map.delete(state.instances, entry.world_id),
        monitors: monitors
    }
  end

  defp stop_child_scene(supervisor, pid) when is_pid(pid) do
    if Process.alive?(pid) do
      _ = DynamicSupervisor.terminate_child(supervisor, pid)
    end

    :ok
  catch
    :exit, _ -> :ok
  end

  defp do_save_snapshot(entry) do
    with :ok <- World.compact(entry.world_pid) do
      seq = World.seq(entry.world_pid)
      tmp_dir = entry.snapshot_dir <> ".tmp.#{System.unique_integer([:positive])}"
      File.rm_rf!(tmp_dir)
      File.mkdir_p!(tmp_dir)

      copied =
        Enum.reduce(@mutable_files, [], fn name, acc ->
          src = Path.join(entry.world_dir, name)

          if File.regular?(src) do
            File.cp!(src, Path.join(tmp_dir, name))
            [name | acc]
          else
            acc
          end
        end)

      prefabs_src = Path.join(entry.world_dir, "prefabs")

      copied =
        if File.dir?(prefabs_src) do
          File.cp_r!(prefabs_src, Path.join(tmp_dir, "prefabs"))
          ["prefabs" | copied]
        else
          copied
        end

      File.rm_rf!(entry.snapshot_dir)
      File.rename!(tmp_dir, entry.snapshot_dir)

      {:ok,
       %{
         world_id: entry.world_id,
         seq: seq,
         files: Enum.reverse(copied),
         saved_at_us: System.system_time(:microsecond)
       }}
    end
  end

  defp restore_mutable_from_snapshot!(entry) do
    Enum.each(@mutable_files, fn name ->
      File.rm(Path.join(entry.world_dir, name))
    end)

    File.rm_rf!(Path.join(entry.world_dir, "prefabs"))

    if File.dir?(entry.snapshot_dir) do
      Enum.each(@mutable_files, fn name ->
        src = Path.join(entry.snapshot_dir, name)
        if File.regular?(src), do: File.cp!(src, Path.join(entry.world_dir, name))
      end)

      snap_prefabs = Path.join(entry.snapshot_dir, "prefabs")

      if File.dir?(snap_prefabs) do
        File.cp_r!(snap_prefabs, Path.join(entry.world_dir, "prefabs"))
      end
    end

    :ok
  end

  defp sweep_idle(state) do
    now = state.clock_fn.()

    Enum.reduce(Map.values(state.instances), state, fn entry, acc ->
      case entry.profile.quota.idle_ttl_s do
        :infinity ->
          acc

        ttl_s when is_integer(ttl_s) ->
          case safe_online_count(entry.scene_pid) do
            n when is_integer(n) and n > 0 ->
              updated = %{entry | idle_since_ms: nil}
              %{acc | instances: Map.put(acc.instances, entry.world_id, updated)}

            0 ->
              idle_since = entry.idle_since_ms || now

              if now - idle_since >= ttl_s * 1_000 do
                teardown_instance(acc, entry, :idle_ttl)
              else
                updated = %{entry | idle_since_ms: idle_since}
                %{acc | instances: Map.put(acc.instances, entry.world_id, updated)}
              end

            :error ->
              acc
          end
      end
    end)
  end

  defp publish_route(table, entry) do
    route = %{
      scene_ref: entry.scene_pid,
      world_ref: entry.world_pid,
      scene_epoch: entry.scene_epoch,
      world_id: entry.world_id
    }

    :ets.insert(table, {{:scene, entry.scene_id}, route})
    :ets.insert(table, {{:world, entry.world_id}, entry.scene_id})
    :ok
  end

  defp unpublish_route(table, entry) do
    :ets.delete(table, {:scene, entry.scene_id})
    :ets.delete(table, {:world, entry.world_id})
    :ok
  end

  defp instance_summary(entry, now_ms) do
    online =
      case safe_online_count(entry.scene_pid) do
        n when is_integer(n) -> n
        :error -> 0
      end

    world_seq =
      try do
        World.seq(entry.world_pid)
      catch
        :exit, _ -> nil
      end

    idle_remaining_s =
      case {entry.profile.quota.idle_ttl_s, entry.idle_since_ms} do
        {:infinity, _} -> :infinity
        {ttl_s, nil} -> ttl_s
        {ttl_s, since} -> max(0, ttl_s - div(max(now_ms - since, 0), 1_000))
      end

    %{
      world_id: entry.world_id,
      kind: entry.profile.kind,
      scene_id: entry.scene_id,
      scene_epoch: entry.scene_epoch,
      world_pid: entry.world_pid,
      scene_pid: entry.scene_pid,
      profile: entry.profile,
      online_players: online,
      world_seq: world_seq,
      snapshot_saved?: entry.snapshot_saved_at_us != nil,
      idle_remaining_s: idle_remaining_s
    }
  end

  defp safe_scene_observe(pid) do
    {:ok, Scene.observe(pid)}
  catch
    :exit, reason -> {:error, reason}
  end

  defp safe_online_count(pid) do
    case safe_scene_observe(pid) do
      {:ok, %{characters: chars}} when is_list(chars) -> length(chars)
      _ -> :error
    end
  end

  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)

  defp default_movement_profile_map do
    %{
      "radius" => 0.4,
      "half_height" => 0.9,
      "speed" => 5.5,
      "acceleration" => 20.0,
      "braking" => 20.0,
      "air_braking" => 2.0,
      "friction" => 8.0,
      "braking_friction_factor" => 1.0,
      "air_control" => 0.35,
      "gravity" => 9.81,
      "jump_speed" => 6.0,
      "step_height" => 0.5,
      "snap_distance" => 0.25,
      "skin" => 0.02,
      "slope_radians" => 0.85,
      "mass_kg" => 70.0,
      "ground_slide_friction" => 0.6,
      "air_drag_coeff" => 0.02,
      "max_speed_mps" => 30.0,
      "fixed_hz" => 60
    }
  end
end
