defmodule SceneServer.Movement.Scene do
  @moduledoc "公共60Hz碰撞时间线与成员 owner；物理输入归属独立 Player。"
  use GenServer
  require Logger
  alias MmoContracts.{Session, Voxel, WorldProfile}
  alias SceneServer.Body.EphemeralStore
  alias SceneServer.Mob.Runtime, as: Mobs
  alias SceneServer.{Dialogue, Trade, Vehicles}
  alias SceneServer.Movement.{VehicleWindow, VehicleTransfer}
  alias SceneServer.Movement.{AOI, Player, CollisionUpdates, Replication, Clock}

  @doc "从明确的 route 和资产导出启动唯一 writer。"
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))
  @doc "入队；输出经 Gate sink 异步发送。角色已由 Gate 完成归属鉴权。"
  def join(scene, identity, authorized_character, gate_pid),
    do: GenServer.call(scene, {:join, identity, authorized_character, gate_pid})

  @doc "结束此 identity；旧 epoch 不影响重连。"
  def leave(scene, identity, reason \\ 1, timeout \\ 5_000),
    do: GenServer.call(scene, {:leave, identity, reason}, timeout)

  @doc "Phase 4 断线留场：若角色处于 12s 有效敌对战斗窗口内则保留唯一可受击/可被救身体，否则正常离场。"
  def disconnect(scene, identity, timeout \\ 5_000),
    do: GenServer.call(scene, {:disconnect, identity}, timeout)

  @doc "Phase 4 断线重连接管：绑定新 gate 到留场中的同一 Player 进程与同一生命。"
  def reattach_linger(scene, identity, gate),
    do: GenServer.call(scene, {:reattach_linger, identity, gate})

  @doc "只读标量统计与角色状态，不暴露可变 NIF resource。"
  def observe(scene, timeout \\ 5_000), do: GenServer.call(scene, :observe, timeout)
  @doc "只读查询本 Scene 绑定的 `MmoContracts.WorldProfile`（未显式配置时返回 nil）。"
  def world_profile(scene), do: GenServer.call(scene, :world_profile)
  @doc "玩家与 NPC 共用的发言入口（channel 0=附近公开 / 1=密语私聊）；只以本 Scene 最新权威观察接纳并可靠投递。"
  def say(scene, identity, request), do: GenServer.call(scene, {:say, identity, request})
  @doc "对话扩展（Hello 58）：NPC 异步上报当前活动与思考中状态；变更时广播给同 Scene 可用玩家。"
  def update_npc_status(scene, identity, status),
    do: GenServer.cast(scene, {:update_npc_status, identity, status})

  @doc "读取当前 Scene 内可听见 NPC 新话题的 `{entity_id, entity_epoch}`；提交时由 say 裁决。"
  def dialogue_topic_targets(scene, cid),
    do: GenServer.call(scene, {:dialogue_topic_targets, cid})

  @doc "以已就绪的会话身份请求一次载具动作，成功返回权威船号。"
  def vehicle_action(scene, identity, request),
    do: GenServer.call(scene, {:vehicle_action, identity, request})

  @doc "读取本场景的载具、乘员索引和控制审计。"
  def observe_vehicles(scene), do: GenServer.call(scene, :observe_vehicles)

  @doc "从源场景移出整船及乘员，返回不可变运行态。"
  def export_vehicle(scene, id), do: GenServer.call(scene, {:export_vehicle, id})

  @doc "接纳源场景导出的载具，返回船号。"
  def import_vehicle(scene, snapshot), do: GenServer.call(scene, {:import_vehicle, snapshot})

  @doc "经济切片 E2：面对面交易动作唯一权威入口；双方确认后返回不可变结算计划，不阻塞 Scene 主循环。"
  def trade_action(scene, identity, request),
    do: GenServer.call(scene, {:trade_action, identity, request})

  @doc "经济切片 E2：编排层完成跨 World 原子结算后回填终态并通知双方。"
  def finish_trade_settlement(scene, trade_id, revision, result),
    do: GenServer.call(scene, {:finish_trade_settlement, trade_id, revision, result})

  @doc "经济切片 E2：只读面对面交易统计（活跃数、累计成交/取消/超时）。"
  def observe_trades(scene), do: GenServer.call(scene, :observe_trades)

  @doc "经济切片 E3：只读查询指定会话角色的最新权威观察位置（canonical XYZ 米），供区域市集距离校验。"
  def player_position(scene, identity), do: GenServer.call(scene, {:player_position, identity})

  @doc "只读查询当前 Scene 内全部在线 NPC 的实体 ID、名称与权威位置（供统一服务入口目录解析功能 NPC 载体）。"
  def npc_positions(scene), do: GenServer.call(scene, :npc_positions)

  @doc "从本场景的实际移动与出生配置提供只读设计上下文。"
  def design_context(scene), do: GenServer.call(scene, :design_context)
  @doc "公共水位与20Hz玩家事实缓存；不调用玩家或扫描AOI关系。"
  def metrics(scene), do: observe(scene)
  @doc "工具调用方仅接收角色 PID，投射物用 projectile_targets/1。"
  def tool_candidates(scene), do: GenServer.call(scene, :tool_candidates)

  @player_sample_ms 100
  @doc "一次读取本场成员、非休眠野怪和船体球的生效时刻与倒序实步。局部缺样不能声明整区可见。"
  def projectile_targets(scene) do
    {:members, members, runtime, hulls} = GenServer.call(scene, :projectile_targets)

    case Mobs.projectile_contexts(runtime) do
      {:ok, mobs} -> sample_players(members, [], mobs ++ hulls)
      {:error, reason} -> {:unavailable, reason}
    end
  end

  defp sample_players([], players, mobs), do: {:ok, Enum.reverse(players, mobs)}

  defp sample_players([{pid, epoch} | rest], players, mobs) do
    case projectile_player(pid) do
      {:ok, c} -> sample_players(rest, [Map.put(c, :entity_epoch, epoch) | players], mobs)
      :skip -> sample_players(rest, players, mobs)
      {:unavailable, _} = gap -> gap
    end
  end

  # Player.hit_context 的通用包装会把超时与未 Ready 合并，扫掠必须保留区别。
  defp projectile_player(pid) do
    case GenServer.call(pid, {:hit_context, nil}, @player_sample_ms) do
      {:ok, _} = ok -> ok
      {:error, :invalid_state} -> :skip
    end
  catch
    :exit, {reason, _} when reason in [:noproc, :normal, :shutdown] -> :skip
    :exit, {{:shutdown, _}, _} -> :skip
    :exit, reason -> {:unavailable, {:player_unavailable, reason}}
  end

  # 一次 World 读取可占用 500 ms。冻结交付独立于候选采样的单步预算。
  @mob_delivery_ms 500
  @doc "按冻结身份提交给当前场的野怪 owner。"
  def receive_mob_effect(scene, id, hit) do
    case GenServer.call(scene, :mobs) do
      {:ok, runtime} -> Mobs.receive_effect(runtime, id, hit, @mob_delivery_ms)
      {:error, _} -> {:error, :unavailable}
    end
  end

  @doc "替换局部热源列表。"
  def put_mob_heat_sources(scene, sources),
    do: with_mobs(scene, &Mobs.put_heat_sources(&1, sources))

  @doc "设置或更新刷新领地。"
  def put_mob_territory(scene, spec), do: with_mobs(scene, &Mobs.put_territory(&1, spec))
  @doc "在线安装已接纳的物种目录。"
  def put_mob_species(scene, catalog), do: with_mobs(scene, &Mobs.put_species(&1, catalog))
  @doc "替换场内物种掉落覆盖表。"
  def put_mob_loot_tables(scene, tables),
    do: with_mobs(scene, &Mobs.put_loot_tables(&1, tables))

  @doc "以已鉴权角色身份提交稀有掉落选择。"
  def cast_loot_roll(scene, cid, roll_id, choice),
    do: with_mobs(scene, &Mobs.cast_loot_roll(&1, cid, roll_id, choice))

  @doc "查询待投票的稀有物和最近结算。"
  def observe_loot_rolls(scene), do: with_mobs(scene, &Mobs.observe_loot_rolls/1)

  @doc "停止指定领地刷新。"
  def remove_mob_territory(scene, id), do: with_mobs(scene, &Mobs.remove_territory(&1, id))

  @doc "按实体编号返回角色 PID 和野怪句柄。"
  def combat_targets(scene) do
    case GenServer.call(scene, :combat_targets) do
      {:targets, players, runtime} ->
        with {:ok, handles} <- Mobs.candidates(runtime) do
          {:ok, players ++ Enum.map(Enum.sort(handles), &elem(&1, 1))}
        end

      other ->
        other
    end
  end

  @doc "工具取同拍的范围内野怪上下文，角色仍由各 Player 提供。"
  def combat_targets(scene, center, radius, body_for \\ nil) do
    case GenServer.call(scene, :combat_targets) do
      {:targets, players, runtime} ->
        with {:ok, contexts} <- Mobs.hit_contexts_in_range(runtime, center, radius, body_for) do
          {:ok, players ++ contexts}
        end

      other ->
        other
    end
  end

  @doc "在本场生成一只野怪，坐标为脚点。"
  def spawn_mob(scene, species_id, pos, opts \\ []),
    do:
      with(
        {:ok, pid, us} <- GenServer.call(scene, :mob_spawn_owner),
        do: Mobs.spawn(pid, species_id, pos, Keyword.put(opts, :valid_from_us, us))
      )

  @doc "查看本场野怪调度概况。"
  def observe_mobs(scene), do: with_mobs(scene, &Mobs.observe/1)
  @doc "查看指定野怪的权威状态。"
  def observe_mob(scene, id), do: with_mobs(scene, &Mobs.observe_mob(&1, id))
  @doc "按目标生命身份锁定嘲讽。"
  def taunt_mob(scene, id, key, pos, lock_ms),
    do: with_mobs(scene, &Mobs.taunt(&1, id, key, pos, lock_ms))

  defp with_mobs(scene, fun) do
    case GenServer.call(scene, :mobs) do
      {:ok, runtime} -> fun.(runtime)
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "动量切片 3（E3）：爆发冲击波成员路由（包含施法者自作用，不因 combat_scope 关闭而跳过；跨玩家仍由 Harm 门禁）。"
  def burst_candidates(scene) do
    with {:members, members, _} <- GenServer.call(scene, :burst_candidates),
         do: {:ok, Enum.map(members, &elem(&1, 0))}
  end

  @doc "查询此 Scene 当前持有的角色 owner；角色可正在移交，接纳权限由 Player 判断。"
  def character_owner(scene, cid), do: GenServer.call(scene, {:character_owner, cid})

  @doc "公开已初始化的邻区复制端点和时钟锚点；不公开碰撞资源或可写角色。"
  def neighbour_endpoint(scene), do: GenServer.call(scene, :neighbour_endpoint)

  @doc "World 通过显式路由连接邻区；偏移由两端已初始化的零点计算。"
  def connect_neighbour(scene, peer, offset),
    do: GenServer.call(scene, {:connect_neighbour, peer, offset})

  def connect_neighbour(scene, peer, offset, endpoint),
    do: GenServer.call(scene, {:connect_neighbour, peer, offset, endpoint})

  @doc "双边连边中途失败时回滚单侧已写入的邻接、复制端点与权威推导，保证不遗留半连拓扑。"
  def disconnect_neighbour(scene, peer_scene_id),
    do: GenServer.call(scene, {:disconnect_neighbour, peer_scene_id})

  @doc "异步有序回滚邻接（用于连边超时后沿同发送者 FIFO 序撤销迟到连边）。"
  def disconnect_neighbour_async(scene, peer_scene_id),
    do: GenServer.cast(scene, {:disconnect_neighbour, peer_scene_id})

  @doc "多区拓扑连边导致某邻区权威域收紧时，按单调版本号同步其最新权威域到已连邻区，拒绝乱序旧版本回写。"
  def sync_neighbour_authority(scene, scene_id, authority, version \\ nil),
    do: GenServer.call(scene, {:sync_neighbour_authority, scene_id, authority, version})

  @doc "拓扑完成全分区校验或在线扩区后按向量版本号下发完整跨区移交路由表（与 AOI 复制 neighbours 正交），拒绝乱序旧快照覆盖。"
  def set_transfer_targets(scene, targets, version_map \\ nil),
    do: GenServer.call(scene, {:set_transfer_targets, targets, version_map})

  @doc "目标区激活确认或移交取消后退休源区复制切点桥并立即冲刷导出。"
  def retire_transfer_bridge(scene, fresh),
    do: GenServer.call(scene, {:retire_transfer_bridge, fresh})

  @doc "异步有序退休源区切点桥（利用同发送者 FIFO 顺序跟在超时的 detach_transfer 后执行，不阻塞或二次超时）。"
  def retire_transfer_bridge_async(scene, fresh),
    do: GenServer.cast(scene, {:retire_transfer_bridge, fresh})

  @doc "在目标 Scene 预创建移交 Player 并导入碰撞 checkpoint（高精微格城镇 checkpoint 体积较大，显式放宽至 25 s）。"
  def prepare_transfer(scene, identity, cut, gate),
    do: GenServer.call(scene, {:prepare_transfer, identity, cut, gate}, 25_000)

  @doc "撤销预备船与其对应的全组预备角色，返回时本端已释放。"
  def cancel_ship(scene, g), do: GenServer.call(scene, {:cancel_ship, g})

  @doc "整组决定前核对预留号、全员和已安装窗口。"
  def ship_ready(scene, g, pairs), do: GenServer.call(scene, {:ship_ready, g, pairs})

  @doc "整组决定后在同一条 Scene 消息内退休旧船和所有旧成员。"
  def retire_ship(scene, g, pairs), do: GenServer.call(scene, {:retire_ship, g, pairs}, 30000)

  @doc "在一个 Scene 调用内激活目标船、乘员和观察者。"
  def activate_ship(scene, g, observers),
    do: GenServer.call(scene, {:activate_ship, g, observers}, 30000)

  def detach_transfer(scene, old, next), do: GenServer.call(scene, {:detach_transfer, old, next})

  def activate_transfer(scene, identity, observer),
    do: GenServer.call(scene, {:activate_transfer, identity, observer})

  @doc "读取 D1 的显式 JSON 导出；无生产默认 profile 或范围。"
  def load_config!(path), do: path |> File.read!() |> Jason.decode!() |> config!()

  defp config!(%{"schema" => "voxim-m1-demo-v1"} = raw) do
    # 冷启动先加载字段 owner；JSON key 只转换为该模块已有 atom。
    Code.ensure_loaded!(Session.Profile)

    profile =
      struct!(
        Session.Profile,
        Map.new(raw["profile"], fn {key, value} ->
          {String.to_existing_atom(key), if(key == "fixed_hz", do: value, else: value / 1)}
        end)
      )

    profile_tuple = compile_profile!(profile)

    l0 =
      {List.to_tuple(Map.fetch!(raw, "l0_min")),
       List.to_tuple(Map.fetch!(raw, "l0_max_exclusive"))}

    {lo, hi} = l0

    true =
      Enum.all?(
        0..2,
        &(is_integer(elem(lo, &1)) and is_integer(elem(hi, &1)) and elem(hi, &1) > elem(lo, &1))
      )

    extent = Voxel.Payload.extent() - 2
    bounds = {map_tuple(lo, &(&1 * extent / 1)), map_tuple(hi, &(&1 * extent / 1))}

    travel =
      {float_tuple(Map.fetch!(raw, "travel_min_m")),
       float_tuple(Map.fetch!(raw, "travel_max_exclusive_m"))}

    streaming_radius = Map.get(raw, "collision_window_radius_tiles", 0)
    true = is_integer(streaming_radius) and streaming_radius >= 0

    true =
      Enum.all?(0..2, &(elem(elem(travel, 0), &1) < elem(elem(travel, 1), &1))) and
        (streaming_radius > 0 or
           Enum.all?(0..2, fn axis ->
             elem(elem(bounds, 0), axis) < elem(elem(travel, 0), axis) and
               elem(elem(travel, 1), axis) < elem(elem(bounds, 1), axis)
           end))

    probes = Enum.map(Map.fetch!(raw, "spawn_probes_m"), &float_tuple/1)
    true = probes != [] and Enum.all?(probes, &inside?(&1, travel))
    min_y = Map.fetch!(raw, "spawn_min_y_m") / 1
    true = min_y >= elem(elem(travel, 0), 1) and Enum.all?(probes, &(min_y < elem(&1, 1)))

    %{
      profile: profile,
      profile_tuple: profile_tuple,
      l0: l0,
      bounds: bounds,
      base_travel: travel,
      travel: travel,
      authority:
        if(streaming_radius > 0,
          do: SceneServer.Movement.Authority.unbounded(),
          else: travel
        ),
      streaming_radius: streaming_radius,
      neighbours: [],
      neighbour_boxes: %{},
      same_l0_neighbour_boxes: %{},
      transfer_targets: [],
      probes: probes,
      spawn_min_y: min_y,
      combat_scope:
        case raw["combat_bounds_m"] do
          [low, high] ->
            {float_tuple(low), float_tuple(high)}

          nil ->
            cond do
              raw["combat_policy"] == "sovereignty" ->
                :sovereignty

              is_list(raw["test_combat_bounds_m"]) ->
                [low, high] = raw["test_combat_bounds_m"]
                {float_tuple(low), float_tuple(high)}

              true ->
                nil
            end
        end
    }
  end

  @impl true
  def init(opts) do
    case resolve_world_profile(Keyword.get(opts, :world_profile)) do
      {:error, reason} ->
        {:stop, {:invalid_world_profile, reason}}

      {:ok, world_profile} ->
        init_with_profile(opts, world_profile)
    end
  end

  defp init_with_profile(opts, world_profile) do
    config =
      case Keyword.fetch(opts, :config) do
        {:ok, fixture} -> config!(fixture)
        :error -> load_config!(Keyword.fetch!(opts, :config_path))
      end
      |> apply_movement_profile(world_profile)

    view =
      if config.combat_scope != nil and
           Keyword.get(opts, :world_api, VoxelRegion.World) == VoxelRegion.World do
        VoxelRegion.World.combat_view(Keyword.fetch!(opts, :world_ref))
      end

    config = Map.put(config, :combat_view, view)

    clock = Keyword.get(opts, :clock, {Clock, nil})
    {clock_module, clock_ref} = clock

    # 单调钟与 ServerTime 原点必须紧邻成对采样，中间不得插入任何阻塞调用（防污染移动授时）。
    monotonic = clock_module.now(clock_ref)
    time_origin = MmoContracts.ServerTime.server_us()
    initial_ref = make_ref()

    # temporary子项不保留启动参数；监督者空闲后休眠，回收交接遗留的垃圾二进制引用。
    {:ok, players} = DynamicSupervisor.start_link(strategy: :one_for_one, hibernate_after: 1000)

    {:ok, replication} =
      Replication.start_link(sink: Keyword.get(opts, :sink, MmoContracts.Session.Outbound))

    weather_enabled? =
      world_profile == nil or WorldProfile.module_enabled?(world_profile, :weather)

    weather_ref = if weather_enabled?, do: Keyword.get(opts, :weather_ref), else: nil

    weather_ets_table =
      if weather_enabled?,
        do: Keyword.get(opts, :weather_ets_table, VoxelRegion.Weather.default_ets_table()),
        else: nil

    mobs_enabled? =
      world_profile == nil or WorldProfile.module_enabled?(world_profile, :mobs)

    sovereignty_enabled =
      if world_profile != nil,
        do: WorldProfile.module_enabled?(world_profile, :sovereignty),
        else: Keyword.get(opts, :sovereignty_enabled, true)

    {mobs, mob_monitor} =
      if mobs_enabled? do
        mob_opts =
          %{
            scene_id: Keyword.fetch!(opts, :scene_id),
            scene_epoch: Keyword.fetch!(opts, :scene_epoch),
            replication: replication,
            combat_scope: config.combat_scope,
            combat_view: view,
            world_ref: Keyword.fetch!(opts, :world_ref),
            world_api: Keyword.get(opts, :world_api, VoxelRegion.World),
            initial_weather_source: mob_weather(%{weather_ref: weather_ref, weather: nil}),
            weather_ets_table:
              if(
                weather_enabled? and
                  (weather_ref != nil or Keyword.has_key?(opts, :weather_ets_table)),
                do: weather_ets_table
              ),
            field_opts: Keyword.take(opts, [:corpse_retain_ms]),
            species_catalog:
              Keyword.get(opts, :mob_species_catalog, SceneServer.Mob.Species.all()),
            initial_territories: Keyword.get(opts, :mob_territories, []),
            loot_enabled: Keyword.get(opts, :mob_loot_enabled, false),
            loot_tables: Keyword.get(opts, :mob_loot_tables, %{}),
            sovereignty_enabled: sovereignty_enabled,
            mob_env: Keyword.get(opts, :mob_env, %{})
          }

        publish_opts =
          Map.new(
            Keyword.take(opts, [
              :corpse_publish_ms,
              :economy_grant_fn,
              :party_source,
              :roll_timeout_ms
            ])
          )

        {:ok, pid} = Mobs.start(Map.merge(mob_opts, publish_opts))
        {pid, Process.monitor(pid)}
      else
        {nil, nil}
      end

    weather_pg_scope =
      Keyword.get(opts, :weather_pg_scope, VoxelRegion.Weather.default_pg_scope())

    weather_pg_group =
      Keyword.get(opts, :weather_pg_group, VoxelRegion.Weather.default_pg_group())

    # 全服权威天气订阅（Hello 56，决策稿 D3）：非阻塞加入本节点 :pg 组并监视 scope 进程；
    # 主节点 Weather 的 :pg.monitor 发现成员后立即以单一有序流直推首帧，scope 重启后自动重加并收新帧。
    weather_pg_monitor =
      if weather_ref != nil do
        case join_and_monitor_weather_pg(weather_pg_scope, weather_pg_group) do
          nil ->
            Process.send_after(self(), :rejoin_weather_pg, 50)
            nil

          mon_ref ->
            mon_ref
        end
      else
        nil
      end

    body_store =
      if world_profile != nil and WorldProfile.isolated_account?(world_profile) do
        {EphemeralStore, []}
      else
        Keyword.get(opts, :body_store, {DataService.BodyStore, []})
      end

    max_players = Keyword.get(opts, :max_players)
    true = is_nil(max_players) or (is_integer(max_players) and max_players > 0)

    state = %{
      players: players,
      replication: replication,
      mob_runtime: mobs,
      mob_monitor: mob_monitor,
      mob_busy: false,
      mob_pending: nil,
      world_profile: world_profile,
      max_players: max_players,
      scene_id: Keyword.fetch!(opts, :scene_id),
      scene_epoch: Keyword.fetch!(opts, :scene_epoch),
      world_ref: Keyword.fetch!(opts, :world_ref),
      world_api: Keyword.get(opts, :world_api, VoxelRegion.World),
      party_source: Keyword.get(opts, :party_source),
      weather_ref: weather_ref,
      weather_pg_scope: weather_pg_scope,
      weather_pg_group: weather_pg_group,
      weather_ets_table: weather_ets_table,
      weather_pg_monitor: weather_pg_monitor,
      weather: nil,
      sink: Keyword.get(opts, :sink, MmoContracts.Session.Outbound),
      online_lookup: Keyword.get(opts, :online_lookup, &default_online_lookup/1),
      body_store: body_store,
      clock: clock,
      config: config,
      authority_version: 0,
      neighbour_authority_versions: %{},
      transfer_targets_versions: %{},
      transfer_targets_gen: 0,
      updates: CollisionUpdates.new(Keyword.get(opts, :native, SceneServer.Native.VoximMovement)),
      initial_ref: initial_ref,
      initialized: false,
      failure: nil,
      content_version: nil,
      characters: %{},
      vehicles: Vehicles.new(),
      vehicle_views: %{},
      vehicle_windows: %{},
      vehicle_streams: %{},
      character_ids: %{},
      vehicle_speed: vehicle_speed(Keyword.get(opts, :vehicle_max_speed_mps, 60.0)),
      vehicle_reservations: %{},
      vehicle_commit: nil,
      dialogue: Dialogue.new(),
      dialogue_timer: nil,
      trade:
        Trade.new(
          scene_id: Keyword.fetch!(opts, :scene_id),
          tax_bps: Keyword.get(opts, :trade_tax_bps, 0)
        ),
      trade_timer: nil,
      requests: %{},
      workers: %{},
      tick: 0,
      mono_origin: monotonic,
      time_mono_origin: monotonic,
      time_origin: time_origin,
      timeline_origin_us: Keyword.get(opts, :timeline_origin_us),
      world_monitor: Process.monitor(Keyword.fetch!(opts, :world_ref)),
      physics_steps: 0,
      step_us: 0,
      tick_us: 0,
      max_tick_us: 0,
      overdue_ticks: 0,
      mailbox_peak: 0,
      old_identity: 0,
      rejected_inputs: 0,
      substitutions: 0
    }

    {:ok, request_snapshot(state, initial_ref)}
  end

  @impl true
  def terminate(_, state) do
    for id <- Map.keys(state.vehicle_windows), do: VehicleWindow.close(state, id)
    if Process.alive?(state.players), do: Supervisor.stop(state.players)
    if state.mob_runtime, do: Process.exit(state.mob_runtime, :shutdown)
    if Process.alive?(state.replication), do: GenServer.stop(state.replication)
    :ok
  end

  @impl true
  def handle_call(:neighbour_endpoint, _, %{initialized: true, failure: nil} = state) do
    {:reply,
     {:ok,
      %{
        pid: state.replication,
        combat_scene: self(),
        scene_id: state.scene_id,
        scene_epoch: state.scene_epoch,
        origin_us: Clock.origin_us(state),
        content_version: state.content_version,
        profile: state.config.profile,
        l0: state.config.l0,
        base_travel: state.config.base_travel,
        authority: state.config.authority,
        authority_version: state.authority_version,
        streaming_radius: state.config.streaming_radius,
        neighbours: Enum.map(state.config.neighbours, & &1.scene_id),
        neighbour_boxes: state.config.neighbour_boxes,
        transfer_targets: state.config.transfer_targets,
        transfer_targets_published:
          state.transfer_targets_gen > 0 or map_size(state.transfer_targets_versions) > 0
      }}, state}
  end

  def handle_call(:neighbour_endpoint, _, state), do: {:reply, {:error, :scene_not_ready}, state}

  def handle_call(request, _, state) when request in [:mobs, :mob_spawn_owner] do
    cond do
      is_pid(state.mob_runtime) and request == :mob_spawn_owner ->
        {:reply, {:ok, state.mob_runtime, Clock.step_time_us(state, state.tick + 1)}, state}

      is_pid(state.mob_runtime) ->
        {:reply, {:ok, state.mob_runtime}, state}

      module_disabled?(state, :mobs) ->
        {:reply, {:error, :module_disabled}, state}

      true ->
        {:reply, {:error, :invalid_state}, state}
    end
  end

  def handle_call(:world_profile, _, state), do: {:reply, state.world_profile, state}

  def handle_call(request, _, state) when request in [:tool_candidates, :combat_targets] do
    if MmoContracts.Harm.open?(state.config.combat_scope) do
      players = state.characters |> Map.values() |> Enum.sort_by(& &1.id) |> Enum.map(& &1.player)

      if request == :combat_targets and is_pid(state.mob_runtime),
        do: {:reply, {:targets, players, state.mob_runtime}, state},
        else: {:reply, {:ok, players}, state}
    else
      {:reply, {:error, :combat_not_permitted}, state}
    end
  end

  def handle_call(request, _, state) when request in [:burst_candidates, :projectile_targets] do
    members =
      state.characters
      |> Map.values()
      |> Enum.sort_by(& &1.id)
      |> Enum.map(&{&1.player, &1.epoch})

    if request == :projectile_targets do
      {:reply,
       {:members, members, state.mob_runtime,
        Vehicles.projectile_targets(state.vehicles, state.scene_id)}, state}
    else
      {:reply, {:members, members, state.mob_runtime}, state}
    end
  end

  def handle_call({:character_owner, cid}, _, state) do
    owner =
      Enum.find_value(state.characters, fn {identity, c} ->
        if c.id == cid, do: %{identity: identity, player: c.player}
      end)

    {:reply, owner, state}
  end

  def handle_call({:dialogue_topic_targets, cid}, _, state) do
    targets =
      case Dialogue.topic_status(state.dialogue, cid, div(now(state), 1000)) do
        :ok -> Dialogue.topic_targets(dialogue_roster(state), cid)
        {:error, :topic_rate_limited} -> []
      end

    {:reply, targets, state}
  end

  def handle_call({:say, identity, request}, _, state) do
    monotonic_ms = div(now(state), 1000)
    {time_us, _} = Clock.sample(state)
    roster = dialogue_roster(state)
    external_target = resolve_whisper_target(state, identity, request, roster)

    {dialogue, result, recipients} =
      Dialogue.say(
        state.dialogue,
        identity,
        request,
        roster,
        monotonic_ms,
        div(time_us, 1000),
        new_conversation_id(state.dialogue),
        external_target: external_target
      )

    state = %{state | dialogue: dialogue} |> schedule_dialogue()

    runtime_event(state, :"dialogue.result", %{
      request_id: Map.get(request, :request_id),
      speaker_id: if(roster[identity], do: roster[identity].id),
      target_id: Map.get(request, :target_id),
      channel: Map.get(request, :channel, 0),
      session_epoch: identity.session_epoch,
      conversation_id:
        case result do
          {:ok, speech} -> speech.conversation_id
          _ -> 0
        end,
      turn:
        case result do
          {:ok, speech} -> speech.turn
          _ -> 0
        end,
      reason:
        case result do
          {:ok, _} -> :ok
          {:error, reason} -> reason
        end,
      recipients: length(recipients)
    })

    case result do
      {:ok, speech} ->
        speaker_tick = state.characters[identity].observation.simulation_tick

        for recipient <- recipients do
          case recipient do
            {:external, target_pid, target_identity} ->
              state.sink.reliable(
                target_pid,
                target_identity,
                :control,
                struct!(Session.Speech, Map.put(speech, :identity, target_identity))
              )

              runtime_event(
                state,
                :"dialogue.speech",
                Map.merge(speech, %{
                  request_id: request.request_id,
                  receiver_id: request.target_id,
                  receiver_epoch: target_identity.session_epoch,
                  speaker_observation_tick: speaker_tick
                })
              )

            local_identity ->
              c = Map.fetch!(state.characters, local_identity)

              state.sink.reliable(
                c.gate,
                local_identity,
                :control,
                struct!(Session.Speech, Map.put(speech, :identity, local_identity))
              )

              runtime_event(
                state,
                :"dialogue.speech",
                Map.merge(speech, %{
                  request_id: request.request_id,
                  receiver_id: c.id,
                  receiver_epoch: local_identity.session_epoch,
                  speaker_observation_tick: speaker_tick
                })
              )
          end
        end

      {:error, _} ->
        :ok
    end

    {:reply, result, state}
  end

  def handle_call(:observe_vehicles, _, state), do: {:reply, state.vehicles, state}

  def handle_call({:vehicle_action, identity, %Session.VehicleAction{} = request}, _, state) do
    if state.world_profile != nil and
         not WorldProfile.module_enabled?(state.world_profile, :vehicles) do
      {:reply, {:error, :module_disabled}, state}
    else
      case state.characters[identity] do
        %{kind: 0} = c when request.identity == identity ->
          cond do
            match?(%{transfer: t} when t != nil, state.vehicles.entries[request.vehicle_id]) ->
              {:reply, {:error, :transferring}, state}

            vehicle_ready?(c) and state.failure == nil ->
              vehicle_action_reply(state, c, request)

            true ->
              {:reply, {:error, :not_ready}, state}
          end

        _ ->
          {:reply, {:error, :invalid_session}, state}
      end
    end
  end

  def handle_call({:export_vehicle, id}, _, state) do
    if module_disabled?(state, :vehicles) do
      {:reply, {:error, :module_disabled}, state}
    else
      case Vehicles.export_vehicle(state.vehicles, id) do
        {:ok, entry, vehicles} ->
          {:reply, {:ok, entry}, retire_vehicle(%{state | vehicles: vehicles}, id, 1)}

        error ->
          {:reply, error, state}
      end
    end
  end

  def handle_call({:import_vehicle, snapshot}, _, state) do
    cond do
      module_disabled?(state, :vehicles) ->
        {:reply, {:error, :module_disabled}, state}

      match?(%Vehicles.Entry{}, snapshot) and
          Enum.any?(state.vehicle_reservations, fn {_, r} ->
            r.entry.id == snapshot.id or
                Enum.any?(Vehicles.riders(snapshot), &(&1 in r.group.cids))
          end) ->
        {:reply, {:error, :vehicle_exists}, state}

      true ->
        case Vehicles.import_vehicle(
               state.vehicles,
               snapshot,
               Clock.step_time_us(state, state.tick + 1)
             ) do
          {:ok, entry, vehicles} ->
            {:reply, {:ok, entry.id},
             broadcast_vehicle(VehicleWindow.open(%{state | vehicles: vehicles}, entry), entry.id)}

          error ->
            {:reply, error, state}
        end
    end
  end

  def handle_call(:observe_trades, _, state),
    do: {:reply, Trade.observe(state.trade), state}

  def handle_call({:trade_action, identity, request}, _, state) do
    if isolated_account?(state) or module_disabled?(state, :economy) do
      {:reply, {:error, :module_disabled}, state}
    else
      do_trade_action(identity, request, state)
    end
  end

  def handle_call({:finish_trade_settlement, trade_id, revision, result}, _, state) do
    {trade, updates} = Trade.finish_settlement(state.trade, trade_id, revision, result)
    state = %{state | trade: trade} |> schedule_trade()
    push_trade_updates(state, updates)
    {:reply, :ok, state}
  end

  def handle_call({:connect_neighbour, peer, offset}, _, state) do
    :ok = Replication.neighbour(state.replication, peer, offset)
    {:reply, :ok, state}
  end

  def handle_call({:connect_neighbour, peer, offset, endpoint}, _, state) do
    alias SceneServer.Movement.Authority
    :ok = Replication.neighbour(state.replication, peer, offset, endpoint.scene_id)
    peer_base = Map.get(endpoint, :base_travel, endpoint.authority)

    # 相同 resident L0 内提前允许跨分区预测，authority 分界仍独立保留；
    # 同步登记 same_l0_neighbour_boxes，供断连/回滚时从 base_travel + 剩余同 L0 邻盒无损重算 travel。
    same_l0_neighbour_boxes =
      if endpoint.l0 == state.config.l0 do
        Map.put(
          Map.get(state.config, :same_l0_neighbour_boxes, %{}),
          endpoint.scene_id,
          peer_base
        )
      else
        Map.delete(Map.get(state.config, :same_l0_neighbour_boxes, %{}), endpoint.scene_id)
      end

    travel = recompute_travel(state.config.base_travel, same_l0_neighbour_boxes)

    peer_version = Map.get(endpoint, :authority_version, 0)
    existing_version = Map.get(state.neighbour_authority_versions, endpoint.scene_id, -1)
    existing_entry = Enum.find(state.config.neighbours, &(&1.scene_id == endpoint.scene_id))

    # 若本条 connect_neighbour 携带的端点版本号落后于已同步的更高版本，保留已有权威域（只收紧不放宽），防旧端点覆盖新视图。
    peer_base_authority =
      if existing_entry != nil and peer_version < existing_version,
        do: existing_entry.authority,
        else: endpoint.authority

    {neighbour_boxes, own_authority, peer_authority} =
      if state.config.streaming_radius > 0 do
        {boxes, own} =
          Authority.with_neighbour(
            state.config.base_travel,
            state.config.neighbour_boxes,
            endpoint.scene_id,
            peer_base
          )

        peer_from_edge = Authority.derive(peer_base, [state.config.base_travel])
        {boxes, own, Authority.intersect(peer_base_authority, peer_from_edge)}
      else
        {Map.put(state.config.neighbour_boxes, endpoint.scene_id, peer_base),
         state.config.authority, peer_base_authority}
      end

    neighbours =
      if state.config.streaming_radius > 0 or endpoint.l0 == state.config.l0 do
        [
          %{
            scene_id: endpoint.scene_id,
            authority: peer_authority,
            combat_scene: endpoint[:combat_scene]
          }
          | Enum.reject(state.config.neighbours, &(&1.scene_id == endpoint.scene_id))
        ]
        |> Enum.sort_by(& &1.scene_id)
      else
        state.config.neighbours
      end

    config = %{
      state.config
      | travel: travel,
        authority: own_authority,
        neighbours: neighbours,
        neighbour_boxes: neighbour_boxes,
        same_l0_neighbour_boxes: same_l0_neighbour_boxes
    }

    versions =
      Map.update(
        state.neighbour_authority_versions,
        endpoint.scene_id,
        peer_version,
        &max(&1, peer_version)
      )

    push_topology_config(state.characters, config)

    {:reply, :ok,
     %{
       state
       | config: config,
         vehicle_commit: endpoint[:vehicle_commit],
         authority_version: state.authority_version + 1,
         neighbour_authority_versions: versions
     }}
  end

  def handle_call({:disconnect_neighbour, peer_scene_id}, _, state),
    do: {:reply, :ok, do_disconnect_neighbour(state, peer_scene_id)}

  def handle_call({:set_transfer_targets, targets, version}, _, state),
    do: {:reply, :ok, do_set_transfer_targets(state, targets, version)}

  def handle_call({:retire_transfer_bridge, fresh}, _, state) do
    :ok = Replication.retire_bridge(state.replication, fresh)
    :ok = Replication.flush(state.replication)
    {:reply, :ok, state}
  end

  def handle_call({:sync_neighbour_authority, scene_id, authority, version}, _, state) do
    current_version = Map.get(state.neighbour_authority_versions, scene_id, -1)

    if version != nil and version < current_version do
      {:reply, :ok, state}
    else
      neighbours =
        Enum.map(state.config.neighbours, fn
          %{scene_id: ^scene_id} = entry -> %{entry | authority: authority}
          entry -> entry
        end)

      versions =
        if version != nil,
          do: Map.put(state.neighbour_authority_versions, scene_id, version),
          else: state.neighbour_authority_versions

      config = %{state.config | neighbours: neighbours}
      push_topology_config(state.characters, config)
      {:reply, :ok, %{state | config: config, neighbour_authority_versions: versions}}
    end
  end

  def handle_call({:prepare_transfer, identity, cut, gate}, _, state) do
    compatible =
      state.initialized and state.failure == nil and
        identity.scene_id == state.scene_id and identity.scene_epoch == state.scene_epoch and
        cut.content_version == state.content_version and
        cut.config.profile == state.config.profile and
        (cut.stream != nil or
           (cut.config.l0 == state.config.l0 and
              cut.collision_checkpoint.baseline_transaction_seq ==
                state.updates.baseline_transaction_seq)) and
        valid_arrival?(state, cut) and
        not Map.has_key?(state.character_ids, cut.id)

    # 无 stream 移交要补 cut 之后的有序增量；副本已按 World 发布前缀退休了那段历史时显式拒绝本次准备
    # （m2a §6.3），不建目标 Player：源侧按既有失败路径关闭连接，客户端重连走快照入口。
    with true <- compatible || {:error, :incompatible_transfer},
         tail when is_list(tail) <-
           if(cut.stream,
             do: [],
             else: state.world_api.canonical_deltas_after(state.world_ref, cut.transaction_seq)
           ) do
      {import_us, {:ok, updates}} =
        :timer.tc(fn ->
          if cut.stream,
            do:
              {:ok,
               CollisionUpdates.import_stream_checkpoint(state.updates, cut.collision_checkpoint)},
            else: CollisionUpdates.import_checkpoint(state.updates, cut.collision_checkpoint)
        end)

      Logger.info(
        Jason.encode!(%{
          schema: "voxim-scene-v1",
          event: "transfer_prepared",
          scene_id: state.scene_id,
          session_epoch: identity.session_epoch,
          import_us: import_us,
          tail_count: length(tail),
          checkpoint_bytes: :erlang.external_size(cut.collision_checkpoint)
        })
      )

      opts = [
        scene: self(),
        replication: state.replication,
        gate: gate,
        identity: identity,
        id: cut.id,
        epoch: cut.epoch,
        kind: cut.kind,
        profile: cut.profile,
        slot: nil,
        config: state.config,
        clock: state.clock,
        time_origin: state.time_origin,
        time_mono_origin: state.time_mono_origin,
        mono_origin: state.mono_origin,
        sink: state.sink,
        body_store: state.body_store,
        world_profile: state.world_profile,
        updates: updates,
        content_version: state.content_version,
        shard_id: Map.get(state, :shard_id, 0),
        authority_ref: if(cut.stream, do: state.world_api.authority_ref(state.world_ref)),
        scene_id: state.scene_id,
        scene_epoch: state.scene_epoch,
        party_source: state.party_source,
        weather: state.weather,
        weather_ets_table: state.weather_ets_table,
        import: cut,
        tick: state.tick,
        tail: VoxelRegion.World.window_tail(tail, state.config.l0)
      ]

      case DynamicSupervisor.start_child(state.players, {Player, opts}) do
        {:ok, player} ->
          character = %{
            id: cut.id,
            session: cut[:session],
            ship_ref: cut[:vehicle_cut] && cut.vehicle_cut.ref,
            identity: identity,
            epoch: cut.epoch,
            kind: cut.kind,
            name: cut.profile.name || "",
            slot: nil,
            gate: gate,
            player: player,
            monitor: Process.monitor(player),
            source_scene_id: cut.identity.scene_id,
            observation: nil,
            npc_status: %{thinking: false, activity: ""}
          }

          # 移交封口携带的大块碰撞 checkpoint 已导入并转交 Player，回收 Scene 旧堆二进制引用避免长驻。
          :erlang.garbage_collect(self())

          {:reply, {:ok, player}, put_member(state, character)}

        {:error, reason} ->
          # 移交期间源流或连接提前退出导致目标 Player 启动失败时，显式返回错误并立即回收大块 checkpoint 二进制，避免崩溃 Scene。
          :erlang.garbage_collect(self())

          Logger.warning(
            Jason.encode!(%{
              schema: "voxim-scene-v1",
              event: "transfer_prepare_player_start_failed",
              scene_id: state.scene_id,
              session_epoch: identity.session_epoch,
              reason: inspect(reason)
            })
          )

          {:reply, {:error, reason}, state}
      end
    else
      {:error, :incompatible_transfer} ->
        {:reply, {:error, :incompatible_transfer}, state}

      {:error, reason} ->
        Logger.warning(
          Jason.encode!(%{
            schema: "voxim-scene-v1",
            event: "transfer_tail_unavailable",
            scene_id: state.scene_id,
            transaction_seq: cut.transaction_seq,
            reason: inspect(reason)
          })
        )

        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:cancel_ship, g}, _, s) when g.source == self(),
    do: {:reply, :ok, VehicleTransfer.release(s, g)}

  def handle_call({:cancel_ship, g}, _, s), do: {:reply, :ok, cancel_ship_state(s, g)}

  def handle_call({:ship_ready, g, pairs}, _, s) do
    source = self() == g.source

    ready =
      if source do
        match?(%{transfer: ^g}, s.vehicles.entries[g.id])
      else
        case s.vehicle_reservations[g.ref] do
          %{ready: true, entry: e} -> inside?(e.vehicle.sim.state.pos, s.config.authority)
          _ -> false
        end
      end

    members = Enum.map(pairs, fn {old, new} -> s.characters[if(source, do: old, else: new)] end)
    ok = ready and s.failure == nil and Enum.map(members, &(&1 && &1.id)) == g.cids
    {:reply, if(ok, do: :ok, else: {:error, :ship_not_ready}), s}
  end

  def handle_call({:retire_ship, g, pairs}, _, s) do
    Process.demonitor(g.monitor, [:flush])

    {:ok, _, vehicles} =
      Vehicles.export_vehicle(put_in(s.vehicles.entries[g.id].transfer, nil).vehicles, g.id)

    s = retire_vehicle(%{s | vehicles: vehicles}, g.id, 1)

    {observers, s} =
      Enum.map_reduce(pairs, s, fn {old, new}, acc ->
        {:reply, {:ok, observer}, acc} = detach_member(acc, old, new)
        {{new, observer}, acc}
      end)

    {:reply, {:ok, observers}, s}
  end

  def handle_call({:activate_ship, g, observers}, _, s) do
    with %{ready: true} = r <- s.vehicle_reservations[g.ref],
         :ok <- claim_riders(s, observers),
         {:ok, e, vehicles} <-
           Vehicles.import_vehicle(s.vehicles, r.entry, Clock.step_time_us(s, g.cut_tick + 1)) do
      # 完成全组激活前船仍只存在于预留表，任何离场逻辑都不能广播残缺船帧。
      Enum.reduce_while(observers, {:ok, s}, fn {identity, observer}, {:ok, acc} ->
        case activate_member(acc, identity, observer) do
          {:reply, :ok, next} -> {:cont, {:ok, next}}
          {:reply, error, next} -> {:halt, {error, next}}
        end
      end)
      |> case do
        {:ok, next} ->
          Process.demonitor(r.monitor, [:flush])

          next =
            Enum.reduce(observers, next, fn {id, _}, acc ->
              put_in(acc.characters[id].ship_ref, nil)
            end)

          next = %{
            next
            | vehicles: vehicles,
              vehicle_reservations: Map.delete(next.vehicle_reservations, g.ref)
          }

          published = broadcast_vehicle(%{next | tick: g.cut_tick}, e.id)
          {:reply, :ok, %{published | tick: s.tick}}

        {error, next} ->
          {:reply, error, cancel_ship_state(next, g)}
      end
    else
      {:error, reason} ->
        {:reply, {:error, {:ship_activation_failed, reason}}, cancel_ship_state(s, g)}

      nil ->
        {:reply, {:error, :ship_cancelled}, s}
    end
  end

  def handle_call({:detach_transfer, old, next}, _, state) do
    case state.characters[old] do
      %{id: cid} when is_map_key(state.vehicles.rider_index, cid) ->
        {:reply, {:error, :vehicle_group_required}, state}

      _ ->
        detach_member(state, old, next)
    end
  end

  def handle_call({:activate_transfer, identity, observer}, _, state),
    do: activate_member(state, identity, observer)

  def handle_call({:leave, identity, reason}, _, state) do
    case drop_durable(state, identity, reason) do
      {:ok, next} -> {:reply, :ok, next}
      {:error, stop_reason, unchanged} -> {:reply, {:error, stop_reason}, unchanged}
    end
  end

  def handle_call({:disconnect, identity}, _, state), do: disconnect_member(state, identity)

  def handle_call({:reattach_linger, {cid, fresh}, gate}, _, state) do
    case Enum.find(state.characters, fn {_, c} -> c.id == cid and c[:lingering] == true end) do
      nil ->
        {:reply, {:error, :not_lingering}, state}

      {old, c}
      when fresh.scene_epoch == state.scene_epoch and fresh.scene_id == state.scene_id and
             state.failure == nil ->
        case Player.reattach_linger(c.player, {fresh, gate}) do
          {:ok, _} ->
            next = bind_member(state, old, c, fresh, gate)

            next =
              if state.config.streaming_radius > 0 do
                next
              else
                ref = make_ref()
                request_snapshot(put_in(next.requests[ref], fresh), ref)
              end

            {:reply, {:ok, c.player}, next}

          {:error, :not_lingering} ->
            case drop_durable(state, old, 1) do
              {:ok, next} -> {:reply, {:error, :not_lingering}, next}
              {:error, reason, next} -> {:reply, {:error, reason}, next}
            end

          error ->
            {:reply, error, state}
        end

      _ ->
        {:reply, {:error, :stale_owner}, state}
    end
  end

  def handle_call({:reattach_linger, identity, new_gate}, _, state) do
    case Map.get(state.characters, identity) do
      %{lingering: true, player: player} = c ->
        case Player.reattach_linger(player, new_gate) do
          {:ok, info} ->
            updated =
              put_in(
                state.characters[identity],
                c |> Map.put(:gate, new_gate) |> Map.delete(:lingering)
              )

            {:reply, {:ok, info}, updated}

          error ->
            {:reply, error, state}
        end

      _ ->
        {:reply, {:error, :not_lingering}, state}
    end
  end

  def handle_call({:join, identity, %{id: cid} = character, gate}, _, state) do
    # 显式出生点（NPC）不占 probe 名额；普通角色按空闲 probe 槽出生。
    spawn = Map.get(character, :spawn)

    cond do
      identity.scene_id != state.scene_id or identity.scene_epoch != state.scene_epoch ->
        close_sink(state, gate, identity, 11)
        {:reply, {:error, :closed}, state}

      state.failure != nil ->
        close_sink(state, gate, identity, state.failure)
        {:reply, {:error, :closed}, state}

      Map.has_key?(state.characters, identity) ->
        {:reply, {:ok, state.characters[identity].player}, state}

      Map.has_key?(state.character_ids, cid) ->
        close_sink(state, gate, identity, 2)
        {:reply, {:error, :closed}, state}

      spawn == nil and
          Enum.count(state.characters, fn {_, c} -> c.slot != nil end) >=
            player_capacity(state) ->
        close_sink(state, gate, identity, 10)
        {:reply, {:error, :closed}, state}

      true ->
        occupied = Enum.map(state.characters, fn {_, c} -> c.slot end)
        cap = player_capacity(state)

        slot =
          if spawn == nil,
            do: Enum.find(0..(cap - 1), &(&1 not in occupied))

        request = make_ref()

        opts = [
          scene: self(),
          replication: state.replication,
          gate: gate,
          identity: identity,
          id: cid,
          epoch: identity.session_epoch,
          # EntityEnter.kind：characters 表 kind 列的词汇（玩家连接传的就是鉴权得到的角色行，NPC Body 传 "npc"）
          # 在这里一处映射成线上的 0 / 1；客户端无法自报。
          kind: if(Map.get(character, :kind) == "npc", do: 1, else: 0),
          # 阵营档案（Voxim Docs/Factions.md §3）：玩家由 Gate 鉴权时附上；没有档案的调用方按无组织、无名字处理。
          profile: Map.get(character, :profile) || MmoContracts.Relation.blank(),
          slot: slot,
          probe: spawn || Enum.at(state.config.probes, rem(slot, length(state.config.probes))),
          config: state.config,
          clock: state.clock,
          time_origin: state.time_origin,
          time_mono_origin: state.time_mono_origin,
          mono_origin: if(state.initialized, do: state.mono_origin, else: nil),
          sink: state.sink,
          body_store: state.body_store,
          world_profile: state.world_profile,
          updates: %{state.updates | queue: :queue.new()},
          content_version: state.content_version,
          scene_id: state.scene_id,
          scene_epoch: state.scene_epoch,
          party_source: state.party_source,
          weather: state.weather,
          weather_ets_table: state.weather_ets_table,
          initial_tick: state.tick,
          authority_ref:
            if(state.config.streaming_radius > 0,
              do: state.world_api.authority_ref(state.world_ref)
            ),
          food_receipt_ref:
            if(
              Code.ensure_loaded?(state.world_api) and
                function_exported?(state.world_api, :authority_ref, 1),
              do: state.world_api.authority_ref(state.world_ref)
            )
        ]

        case DynamicSupervisor.start_child(state.players, {Player, opts}) do
          {:ok, player} ->
            character = %{
              id: cid,
              session: Map.get(character, :session),
              identity: identity,
              epoch: identity.session_epoch,
              kind: Keyword.fetch!(opts, :kind),
              name: Keyword.fetch!(opts, :profile).name || "",
              slot: slot,
              gate: gate,
              player: player,
              monitor: Process.monitor(player),
              observation: nil,
              npc_status: %{thinking: false, activity: ""}
            }

            Replication.join(state.replication, identity, cid, character.epoch, player, gate)

            state =
              put_member(
                %{state | requests: Map.put(state.requests, request, identity)},
                character
              )

            if state.config.streaming_radius > 0 do
              {:reply, {:ok, player}, %{state | requests: Map.delete(state.requests, request)}}
            else
              {:reply, {:ok, player},
               if(state.initialized, do: request_snapshot(state, request), else: state)}
            end

          {:error, :stale_owner} ->
            close_sink(state, gate, identity, 2)
            {:reply, {:error, :stale_owner}, state}

          {:error, reason} ->
            close_sink(state, gate, identity, 11)
            {:reply, {:error, reason}, state}
        end
    end
  end

  def handle_call(:design_context, _, state),
    do: {:reply, Map.take(state.config, [:profile, :probes, :spawn_min_y]), state}

  def handle_call(:observe, _, state) do
    {:message_queue_len, mailbox} = Process.info(self(), :message_queue_len)

    info =
      Map.take(state, [
        :initialized,
        :failure,
        :tick,
        :physics_steps,
        :step_us,
        :tick_us,
        :max_tick_us,
        :overdue_ticks,
        :mailbox_peak,
        :old_identity,
        :rejected_inputs,
        :substitutions
      ])

    info =
      Map.merge(info, %{
        vehicle_windows:
          Map.new(state.vehicle_windows, fn {id, w} ->
            {id,
             %{
               installed: w.box,
               pending: w.pending,
               transaction_seq: w.updates.transaction_seq,
               revision: w.updates.revision
             }}
          end),
        character_count: map_size(state.characters),
        dialogue: Dialogue.observe(state.dialogue),
        trade: Trade.observe(state.trade),
        replication_pid: state.replication,
        player_supervisor_pid: state.players,
        mailbox: mailbox,
        queue_length: :queue.len(state.updates.queue),
        collision_revision: state.updates.revision,
        transaction_seq: state.updates.transaction_seq,
        build_us: state.updates.build_us,
        queue_wait_us: state.updates.queue_wait_us,
        characters:
          Enum.map(state.characters, fn {identity, c} ->
            c.observation ||
              %{
                identity: identity,
                entity_id: c.id,
                entity_epoch: c.epoch,
                player_pid: c.player,
                gate_pid: c.gate,
                state: nil,
                origin_tick: nil,
                simulation_tick: 0,
                pending_inputs: 0,
                active: false,
                dialogue_available: false,
                processed_input_seq: 0,
                collision_revision: 0,
                physics_steps: 0,
                step_us: 0,
                published_tick: 0
              }
          end)
          |> Enum.sort_by(& &1.entity_id)
      })

    {:reply, info, state}
  end

  def handle_call({:player_position, identity}, _from, state) do
    reply =
      case Map.get(state.characters, identity) do
        %{observation: %{state: %{position: pos}}} when not is_nil(pos) -> {:ok, pos}
        _ -> {:error, :position_unavailable}
      end

    {:reply, reply, state}
  end

  def handle_call(:npc_positions, _from, state) do
    npcs =
      for {_identity, c} <- state.characters,
          Map.get(c, :kind, 0) == 1,
          # Player 发布的 dialogue_available 同时要求已就绪、无故障且 transfer 为 nil。
          match?(
            %{
              observation: %{
                active: true,
                dialogue_available: true,
                state: %{position: {_, _, _}}
              }
            },
            c
          ),
          Map.get(c.observation, :body_status, 0) == 0,
          Map.get(c, :body_status, 0) == 0 do
        %{
          entity_id: c.id,
          name: Map.get(c, :name, ""),
          position: c.observation.state.position
        }
      end
      |> Enum.sort_by(& &1.entity_id)

    {:reply, npcs, state}
  end

  @impl true
  def handle_cast({:leave, identity, reason}, state) do
    # 异步 leave 同样必须确认 Player.stop 完成身体落盘再移除成员；
    # 若 Player.stop 超时（如慢 body_detach），保留成员待后续 leave 或 Player :DOWN 确认，绝不提前摘除导致丢身体数据。
    case drop_durable(state, identity, reason) do
      {:ok, next} -> {:noreply, next}
      {:error, _stop_reason, unchanged} -> {:noreply, unchanged}
    end
  end

  def handle_cast({:retire_transfer_bridge, fresh}, state) do
    :ok = Replication.retire_bridge(state.replication, fresh)
    :ok = Replication.flush(state.replication)
    {:noreply, state}
  end

  def handle_cast({:disconnect_neighbour, peer_scene_id}, state),
    do: {:noreply, do_disconnect_neighbour(state, peer_scene_id)}

  def handle_cast({:set_transfer_targets, targets, version}, state),
    do: {:noreply, do_set_transfer_targets(state, targets, version)}

  def handle_cast({:update_npc_status, identity, status}, state) do
    case Map.get(state.characters, identity) do
      %{kind: 1} = npc ->
        normalized = normalize_npc_status(status)

        if normalized != npc.npc_status do
          npc = %{npc | npc_status: normalized}
          state = %{state | characters: Map.put(state.characters, identity, npc)}
          broadcast_npc_status(state, npc)
          {:noreply, state}
        else
          {:noreply, state}
        end

      _ ->
        {:noreply, state}
    end
  end

  defp do_set_transfer_targets(state, targets, version) do
    cond do
      is_integer(version) ->
        if version < state.transfer_targets_gen do
          state
        else
          config = %{state.config | transfer_targets: Enum.sort_by(targets, & &1.scene_id)}
          push_topology_config(state.characters, config)
          %{state | config: config, transfer_targets_gen: version}
        end

      true ->
        stale? =
          cond do
            state.transfer_targets_gen > 0 ->
              true

            map_size(state.transfer_targets_versions) == 0 ->
              false

            not is_map(version) ->
              true

            true ->
              Enum.any?(state.transfer_targets_versions, fn {id, v} ->
                Map.get(version, id, -1) < v
              end)
          end

        if stale? do
          state
        else
          config = %{state.config | transfer_targets: Enum.sort_by(targets, & &1.scene_id)}

          versions =
            if is_map(version),
              do:
                Map.merge(state.transfer_targets_versions, version, fn _k, a, b -> max(a, b) end),
              else: state.transfer_targets_versions

          push_topology_config(state.characters, config)
          %{state | config: config, transfer_targets_versions: versions}
        end
    end
  end

  defp recompute_travel(base_travel, same_l0_boxes) do
    Enum.reduce(same_l0_boxes, base_travel, fn {_id, {other_lo, other_hi}}, {lo, hi} ->
      {List.to_tuple(for i <- 0..2, do: min(elem(lo, i), elem(other_lo, i))),
       List.to_tuple(for i <- 0..2, do: max(elem(hi, i), elem(other_hi, i)))}
    end)
  end

  defp do_disconnect_neighbour(state, peer_scene_id) do
    alias SceneServer.Movement.Authority
    :ok = Replication.remove_neighbour(state.replication, peer_scene_id)

    {neighbour_boxes, own_authority} =
      if state.config.streaming_radius > 0 do
        Authority.without_neighbour(
          state.config.base_travel,
          state.config.neighbour_boxes,
          peer_scene_id
        )
      else
        {Map.delete(state.config.neighbour_boxes, peer_scene_id), state.config.authority}
      end

    same_l0_neighbour_boxes =
      Map.delete(Map.get(state.config, :same_l0_neighbour_boxes, %{}), peer_scene_id)

    travel = recompute_travel(state.config.base_travel, same_l0_neighbour_boxes)
    neighbours = Enum.reject(state.config.neighbours, &(&1.scene_id == peer_scene_id))

    config = %{
      state.config
      | travel: travel,
        authority: own_authority,
        neighbours: neighbours,
        neighbour_boxes: neighbour_boxes,
        same_l0_neighbour_boxes: same_l0_neighbour_boxes
    }

    push_topology_config(state.characters, config)

    %{
      state
      | config: config,
        authority_version: state.authority_version + 1,
        neighbour_authority_versions:
          Map.delete(state.neighbour_authority_versions, peer_scene_id)
    }
  end

  @impl true
  def handle_info({:timeout, timer, :dialogue_expire}, %{dialogue_timer: {timer, _}} = state) do
    dialogue = Dialogue.expire(state.dialogue, div(now(state), 1000))
    {:noreply, schedule_dialogue(%{state | dialogue: dialogue, dialogue_timer: nil})}
  end

  def handle_info({:timeout, _, :dialogue_expire}, state), do: {:noreply, state}

  def handle_info({:timeout, timer, :trade_expire}, %{trade_timer: {timer, _}} = state) do
    {trade, updates} = Trade.expire(state.trade, div(now(state), 1000))
    state = %{state | trade: trade, trade_timer: nil} |> schedule_trade()
    push_trade_updates(state, updates)
    {:noreply, state}
  end

  def handle_info({:timeout, _, :trade_expire}, state), do: {:noreply, state}

  # 权威天气配置全量同步（加入 :pg 或重启后主节点直推一次）：写入本节点只读 ETS 供全体 Player 无锁共享。
  def handle_info(
        {:weather_sync, %Session.WorldClock{} = clock, macro_snapshot, config_id, config},
        state
      ) do
    :ok = VoxelRegion.Weather.put_spatial_config(state.weather_ets_table, config_id, config)
    weather = {clock, macro_snapshot, config_id, Clock.monotonic(state)}
    for {_, c} <- state.characters, do: send(c.player, {:weather_update, weather})
    {:noreply, %{state | weather: weather}}
  end

  # 权威天气宏观帧广播（来自 VoxelRegion.Weather 经 :pg）：更新 Scene 缓存并转交本 Scene 在线 Player 做局部空间求值。
  def handle_info(
        {:weather_update, %Session.WorldClock{} = clock, macro_snapshot, config_id},
        state
      ) do
    weather = {clock, macro_snapshot, config_id, Clock.monotonic(state)}
    for {_, c} <- state.characters, do: send(c.player, {:weather_update, weather})
    {:noreply, %{state | weather: weather}}
  end

  # 本地 :pg scope 重启会清空本地成员表：监视其退出后重新加入组，主节点 :pg.monitor 感知后自动补推当前帧。
  def handle_info(
        {:DOWN, ref, :process, _pid, reason},
        %{weather_pg_monitor: ref} = state
      )
      when ref != nil do
    Logger.warning(
      "voxim_scene_weather_pg_down scene_id=#{state.scene_id} scope=#{state.weather_pg_scope} reason=#{inspect(reason)}"
    )

    Process.send_after(self(), :rejoin_weather_pg, 50)
    {:noreply, %{state | weather_pg_monitor: nil}}
  end

  def handle_info(:rejoin_weather_pg, %{weather_ref: ref, weather_pg_monitor: nil} = state)
      when ref != nil do
    case join_and_monitor_weather_pg(state.weather_pg_scope, state.weather_pg_group) do
      nil ->
        Process.send_after(self(), :rejoin_weather_pg, 50)
        {:noreply, state}

      mon_ref ->
        Logger.info(
          "voxim_scene_weather_pg_rejoined scene_id=#{state.scene_id} scope=#{state.weather_pg_scope}"
        )

        {:noreply, %{state | weather_pg_monitor: mon_ref}}
    end
  end

  def handle_info(:rejoin_weather_pg, state), do: {:noreply, state}

  def handle_info({:projectile_life, identity, frame}, state) do
    case state.characters[identity] do
      %{kind: 0, gate: gate} = c when not is_map_key(c, :lingering) ->
        state.sink.reliable(gate, identity, :control, %{frame | identity: identity})

      _ ->
        :ok
    end

    {:noreply, state}
  end

  def handle_info({:combat_event, position, excluded, frame}, state) do
    for %{combat_scene: peer} <- state.config.neighbours,
        is_pid(peer),
        do: send(peer, {:peer_combat_event, position, excluded, frame})

    handle_info({:peer_combat_event, position, excluded, frame}, state)
  end

  def handle_info({:peer_combat_event, _position, excluded, frame}, state) do
    recipients =
      for {identity, %{kind: 0, observation: %{active: true, body_status: status}} = c} <-
            state.characters,
          !c[:lingering],
          status != 2,
          c.id not in excluded,
          into: MapSet.new(),
          do: identity

    Replication.combat_event(state.replication, recipients, frame)
    {:noreply, state}
  end

  def handle_info({:projectile_receipt, id, identity, life, hit, seq}, state) do
    case Map.get(state.characters, identity) do
      %{id: ^id, player: player} -> send(player, {:projectile_receipt, identity, life, hit, seq})
      _ -> :ok
    end

    {:noreply, state}
  end

  def handle_info({:canonical_snapshot, _, _}, %{failure: reason} = state) when reason != nil,
    do: {:noreply, state}

  def handle_info({:reserve_ship, g, e}, s), do: {:noreply, VehicleTransfer.reserve(s, g, e)}
  def handle_info({:ship_ready, g, riders}, s), do: {:noreply, VehicleTransfer.seal(s, g, riders)}

  def handle_info({:ship_registered, g, riders}, s),
    do: {:noreply, VehicleTransfer.registered(s, g, riders)}

  def handle_info({:abort_ship, g}, s), do: {:noreply, cancel_ship_state(s, g)}

  def handle_info({:ship_reservation_timeout, id, ref}, s) do
    case s.vehicles.entries[id] do
      %{transfer: %{ref: ^ref, phase: :reserving} = g} -> {:noreply, VehicleTransfer.abort(s, g)}
      _ -> {:noreply, s}
    end
  end

  def handle_info({:collision_stream, pid, cursor, event}, state) do
    {:noreply, VehicleWindow.receive_event(state, pid, cursor, event, now(state))}
  end

  def handle_info({ref, {:vehicle_window, pid, built}}, state) when is_reference(ref) do
    id = Map.fetch!(state.vehicle_streams, pid)
    Process.demonitor(ref, [:flush])
    {:noreply, put_in(state.vehicle_windows[id].build, {:ready, built})}
  end

  def handle_info({:canonical_delta, _}, %{failure: reason} = state) when reason != nil,
    do: {:noreply, state}

  def handle_info(
        {:canonical_snapshot, ref, snapshot},
        %{initial_ref: ref, initialized: false} = state
      ) do
    received = now(state)

    updates =
      if state.config.streaming_radius > 0 do
        CollisionUpdates.initialize_stream_seed(state.updates, snapshot)
      else
        CollisionUpdates.initialize(state.updates, snapshot)
      end

    state =
      %{
        state
        | updates: updates,
          initialized: true,
          content_version: snapshot.content_version,
          mono_origin:
            if(state.timeline_origin_us,
              do: state.time_mono_origin + state.timeline_origin_us - state.time_origin,
              else: now(state)
            )
      }
      |> Map.put(:shard_id, Map.get(snapshot, :shard_id, 0))

    state =
      if state.timeline_origin_us,
        do: %{state | tick: Clock.due_tick(state, now(state))},
        else: state

    for {_, c} <- state.characters, do: send(c.player, {:clock_origin, state.mono_origin})
    state = Enum.reduce(Map.keys(state.requests), state, &request_snapshot(&2, &1))

    {native_colliders, native_compounds, native_compound_children} =
      updates.native.world_stats(updates.world)

    runtime_event(state, :bootstrap_resident, %{
      native_colliders: native_colliders,
      native_compounds: native_compounds,
      native_compound_children: native_compound_children,
      content_version: state.content_version,
      prepare_start_us: state.time_mono_origin,
      snapshot_received_us: received,
      installed_us: state.mono_origin,
      build_us: updates.build_us,
      region_count: length(snapshot.regions),
      core_count: length(snapshot.chunks),
      region_payload_bytes:
        Enum.reduce(snapshot.regions, 0, fn {_, bytes}, sum -> sum + byte_size(bytes) end),
      occupancy_bytes: Enum.reduce(snapshot.chunks, 0, fn c, sum -> sum + byte_size(c.cells) end)
    })

    schedule(state)
    {:noreply, state}
  end

  def handle_info({:canonical_snapshot, ref, snapshot}, state) do
    {:noreply,
     %{
       state
       | updates: CollisionUpdates.enqueue(state.updates, {:marker, ref, snapshot}, now(state))
     }}
  end

  def handle_info({:canonical_delta, %Voxel.CanonicalDelta{} = delta}, state) do
    {:noreply, %{state | updates: CollisionUpdates.enqueue(state.updates, delta, now(state))}}
  end

  def handle_info({:snapshot_result, _ref, :ok}, state), do: {:noreply, state}

  def handle_info({:snapshot_result, _ref, {:error, :canonical_incomplete}}, state),
    do: {:noreply, fail_source(state)}

  def handle_info({:player_observation, result}, state) do
    case state.characters[result.identity] do
      %{player: pid} = c when pid == result.player_pid ->
        previous = c.observation

        state =
          Enum.reduce(
            [:physics_steps, :step_us, :rejected_inputs, :old_identity, :substitutions],
            state,
            fn key, s ->
              Map.update!(s, key, &(&1 + result[key] - if(previous, do: previous[key], else: 0)))
            end
          )

        state = %{
          state
          | characters: Map.put(state.characters, result.identity, %{c | observation: result})
        }

        was_available = previous != nil and previous.dialogue_available
        now_available = result.dialogue_available and state.failure == nil

        state =
          if c.kind == 0 and not was_available and now_available do
            push_existing_npc_statuses(state, result.identity, c.gate)

            Enum.reduce(state.vehicles.entries, state, fn {id, _}, acc ->
              publish_vehicle(acc, id, result.identity, acc.characters[result.identity])
            end)
          else
            state
          end

        state =
          if map_size(state.trade.trades) > 0 do
            {trade, updates} = Trade.check_proximity(state.trade, dialogue_roster(state))
            next = %{state | trade: trade} |> schedule_trade()
            push_trade_updates(next, updates)
            next
          else
            state
          end

        {:noreply, state}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:player_failed, identity, pid, reason}, state) do
    case state.characters[identity] do
      %{player: ^pid} -> {:noreply, drop(state, identity, reason)}
      _ -> {:noreply, state}
    end
  end

  def handle_info({:linger_confirmed, player, identity, gate}, state) do
    case Enum.find(state.characters, fn {_, c} -> c.player == player end) do
      {^identity, c} when is_nil(gate) ->
        {:noreply, put_in(state.characters[identity], Map.put(c, :lingering, true))}

      {old, %{lingering: true} = c} when old != identity and is_pid(gate) ->
        # 重接已向 Session 报超时。写代次不可回滚，保留同一身体继续留场。
        next = bind_member(state, old, c, identity, gate)
        {:reply, _, next} = disconnect_member(next, identity)
        {:noreply, next}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:gate_down, identity}, state) do
    {:reply, _, next} = disconnect_member(state, identity)
    {:noreply, next}
  end

  def handle_info({:linger_expired, identity, pid}, state) do
    case Map.get(state.characters, identity) do
      %{player: ^pid, lingering: true} ->
        case drop_durable(state, identity, 1) do
          {:ok, next} -> {:noreply, next}
          {:error, _, unchanged} -> {:noreply, unchanged}
        end

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:player_heal_event, healer_key, patient_key, amount, pos}, state) do
    if is_pid(state.mob_runtime) do
      GenServer.cast(state.mob_runtime, {:heal_event, healer_key, patient_key, amount, pos})
    end

    {:noreply, state}
  end

  def handle_info({:mob_tick_done, pid}, %{mob_runtime: pid} = state) do
    case state.mob_pending do
      nil ->
        {:noreply, %{state | mob_busy: false}}

      pending ->
        GenServer.cast(pid, pending)
        {:noreply, %{state | mob_pending: nil}}
    end
  end

  def handle_info({:DOWN, ref, :process, _, reason}, %{mob_monitor: ref} = state) do
    Replication.put_targets(state.replication, [])
    Replication.publish(state.replication, state.tick)

    Logger.error(fn ->
      Jason.encode!(%{
        event: :mob_runtime_down,
        scene_id: state.scene_id,
        scene_epoch: state.scene_epoch,
        reason: inspect(reason)
      })
    end)

    {:noreply, %{state | mob_runtime: nil, mob_monitor: nil, mob_busy: false, mob_pending: nil}}
  end

  def handle_info({:DOWN, ref, :process, pid, reason}, state) do
    cond do
      pending =
          Enum.find_value(state.vehicles.entries, fn {_, e} ->
            if e.transfer && e.transfer.monitor == ref, do: e.transfer
          end) ->
        {:noreply, VehicleTransfer.abort(state, pending)}

      reservation =
          Enum.find_value(state.vehicle_reservations, fn {_, r} ->
            if r.monitor == ref, do: r.group
          end) ->
        {:noreply, cancel_ship_state(state, reservation)}

      ref == state.world_monitor or
          Map.has_key?(state.vehicle_streams, pid) ->
        {:noreply, fail_source(state)}

      Map.has_key?(state.workers, ref) ->
        state = %{state | workers: Map.delete(state.workers, ref)}
        {:noreply, if(reason == :normal, do: state, else: fail_source(state))}

      true ->
        identity =
          Enum.find_value(state.characters, fn {id, c} -> if c.monitor == ref, do: id end)

        {:noreply, if(identity, do: drop(state, identity, 3), else: state)}
    end
  end

  def handle_info(:tick, %{initialized: true, failure: nil} = state) do
    started = now(state)
    due = Clock.due_tick(state, started)

    state =
      if due > state.tick do
        {:message_queue_len, mailbox} = Process.info(self(), :message_queue_len)
        before = state

        oldest_age =
          case :queue.peek(state.updates.queue) do
            :empty -> nil
            {:value, {_, received}} -> started - received
          end

        state = %{
          state
          | tick: state.tick + 1,
            overdue_ticks: max(state.overdue_ticks, due - state.tick - 1),
            mailbox_peak: max(state.mailbox_peak, mailbox)
        }

        {us, state} = :timer.tc(fn -> tick(state) end)
        ended = now(state)

        runtime_event(state, :region_tick, %{
          due_us: deadline(state, state.tick),
          start_us: started,
          end_us: ended,
          overdue_ticks: due - state.tick,
          tick_us: us,
          nif_us: state.step_us - before.step_us,
          build_us: state.updates.build_us - before.updates.build_us,
          elapsed_time_domain: :beam_monotonic_elapsed_us,
          stepped_count: state.physics_steps - before.physics_steps,
          mailbox_at_start: mailbox,
          queue_before: :queue.len(before.updates.queue),
          queue_after: :queue.len(state.updates.queue),
          queue_oldest_age_us: oldest_age
        })

        %{state | tick_us: state.tick_us + us, max_tick_us: max(state.max_tick_us, us)}
      else
        state
      end

    schedule(state)
    {:noreply, state}
  end

  def handle_info(:tick, state), do: {:noreply, state}

  defp tick(state) do
    {updates, events} = CollisionUpdates.consume(state.updates, now(state))
    updates = CollisionUpdates.record_tick(updates, state.tick, events)
    versions = Enum.take_while(updates.revisions, fn {tick, _, _} -> tick == state.tick end)

    transactions =
      for {:delta, delta, revision, _} <- events do
        {Voxel.Codec.encode_transaction(delta.transaction) |> IO.iodata_to_binary(),
         delta.transaction_seq, revision, delta.chunks, delta}
      end

    state =
      VehicleWindow.install(%{state | updates: updates}, now(state)) |> VehicleTransfer.ready()

    state = if map_size(state.vehicles.entries) > 0, do: step_vehicles(state), else: state

    for {_, c} <- state.characters do
      send(
        c.player,
        {:timeline, state.tick, updates.transaction_seq, updates.revision, versions, transactions}
      )
    end

    # 发布消息与各 Player 自有历史引用保留旧版本；Scene 无需等待最慢玩家退休。
    state = %{state | updates: CollisionUpdates.retire_before(updates, state.tick)}

    state =
      Enum.reduce(events, state, fn
        {:marker, ref, snapshot}, s -> anchor_join(s, ref, snapshot)
        _, s -> s
      end)

    # 只读 Player 已发布的缓存。野怪脚点与角色胶囊中心相差半高。
    state =
      if rem(state.tick, 6) == 0 and is_pid(state.mob_runtime) do
        alive = SceneServer.Body.status_code(:alive)

        players =
          for {_, %{observation: %{active: true, kind: 0} = o}} <-
                state.characters do
            {x, y, z} = o.state.position

            %{
              key: {o.entity_id, o.entity_epoch, o.life_generation},
              controller: "player",
              alive: o.body_status == alive,
              player_pid: o.player_pid,
              pos: {x, y - state.config.profile.half_height, z},
              casting?: Map.get(o, :casting?, false),
              noise_level: Map.get(o, :noise_level, 0.0)
            }
          end

        # 一个在途步和一个最新待处理步。慢查询不向 Runtime 邮箱累积快照。
        step =
          {:scene_tick, state.tick, div(state.tick * 1000, 60), updates.revision, players,
           mob_weather(state), Clock.step_time_us(state, state.tick + 1)}

        if state.mob_busy do
          %{state | mob_pending: step}
        else
          GenServer.cast(state.mob_runtime, step)
          %{state | mob_busy: true}
        end
      else
        state
      end

    # Player仍按20Hz产结果；每个公共tick检查已到事实，避免异步结果错过机会后再等50ms。
    Replication.publish(state.replication, state.tick)
    state
  end

  # peer 没有本节点 Weather 发布者，沿用 Player 以接收时刻为零点的宏观帧时钟。
  defp mob_weather(%{weather_ref: {_, host}} = state) when host != node() do
    case state.weather do
      nil ->
        :pending

      {_, frame, config_id, received} ->
        {:peer, frame, config_id, frame.t0_us + max(0, Clock.monotonic(state) - received)}
    end
  end

  defp mob_weather(_), do: :local

  defp anchor_join(state, ref, snapshot) do
    {identity, requests} = Map.pop(state.requests, ref)
    state = %{state | requests: requests}

    case state.characters[identity] do
      nil ->
        state

      c ->
        true = snapshot.transaction_seq == state.updates.transaction_seq

        if snapshot.content_version != state.content_version do
          drop(state, identity, 9)
        else
          send(
            c.player,
            {:anchor, state.tick, %{state.updates | queue: :queue.new()}, state.content_version,
             snapshot}
          )

          state
        end
    end
  end

  defp request_snapshot(state, request) do
    scene = self()
    world_api = state.world_api
    world_ref = state.world_ref
    l0 = state.config.l0
    include_chunks = request == state.initial_ref

    # 生成器含节点本地的 ETS / NIF 状态，冷快照在真值节点生成，只传不可变 artifact。
    source_node =
      case world_ref do
        {_, host} -> host
        pid when is_pid(pid) -> node(pid)
        name when is_atom(name) -> node()
      end

    {pid, monitor} =
      Node.spawn_monitor(source_node, fn ->
        result =
          if function_exported?(world_api, :canonical_snapshot_and_subscribe, 6) do
            world_api.canonical_snapshot_and_subscribe(
              world_ref,
              l0,
              scene,
              request,
              include_chunks,
              compact_property_batch: true
            )
          else
            world_api.canonical_snapshot_and_subscribe(
              world_ref,
              l0,
              scene,
              request,
              include_chunks
            )
          end

        send(scene, {:snapshot_result, request, result})
      end)

    %{state | workers: Map.put(state.workers, monitor, pid)}
  end

  defp cancel_ship_state(s, g) when g.source == self(), do: VehicleTransfer.abort(s, g)
  defp cancel_ship_state(s, g) when not is_map_key(s.vehicle_reservations, g.ref), do: s

  defp cancel_ship_state(s, g) do
    s =
      Enum.reduce(g.cids, s, fn cid, acc ->
        identity = acc.character_ids[cid]

        case acc.characters[identity] do
          %{ship_ref: ref} when ref == g.ref -> drop(acc, identity, 5)
          _ -> acc
        end
      end)

    VehicleTransfer.release(s, g)
  end

  defp fail_source(state) do
    state =
      Enum.reduce(state.vehicle_reservations, state, fn {_, r}, acc ->
        send(r.group.source, {:abort_ship, r.group})
        cancel_ship_state(acc, r.group)
      end)

    state =
      Enum.reduce(state.vehicles.entries, state, fn {id, e}, acc ->
        acc = if e.transfer, do: VehicleTransfer.abort(acc, e.transfer), else: acc
        VehicleWindow.close(acc, id)
      end)

    Logger.error("voxim_scene canonical_incomplete scene_id=#{state.scene_id} tick=#{state.tick}")
    state = Enum.reduce(Map.keys(state.characters), state, &drop(&2, &1, 5))
    Replication.close_neighbours(state.replication)

    %{
      state
      | failure: 5,
        initialized: false,
        requests: %{},
        updates: %{state.updates | queue: :queue.new()}
    }
  end

  defp detach_member(state, old, next) do
    case Map.pop(state.characters, old) do
      {nil, _} ->
        {:reply, {:error, :stale_transfer}, state}

      {c, characters} ->
        observer = Replication.take_observer(state.replication, old)
        :ok = Replication.handoff(state.replication, old, next, next.scene_id)
        Process.demonitor(c.monitor, [:flush])
        :ok = DynamicSupervisor.terminate_child(state.players, c.player)

        {trade, trade_updates} = Trade.leave(state.trade, old)

        state = %{
          state
          | characters: characters,
            character_ids: Map.delete(state.character_ids, c.id),
            dialogue: Dialogue.leave(state.dialogue, old),
            trade: trade
        }

        state = revoke_mob_player(state, c)
        state = remove_vehicle_member(state, old, c.id)
        push_trade_updates(state, trade_updates)

        {:reply, {:ok, observer}, schedule_trade(state)}
    end
  end

  defp claim_riders(s, observers) do
    Enum.reduce_while(observers, :ok, fn {identity, _}, _ ->
      with %{player: player} <- s.characters[identity],
           :ok <- Player.claim_rider(player, identity) do
        {:cont, :ok}
      else
        nil -> {:halt, {:error, :stale_owner}}
        error -> {:halt, error}
      end
    end)
  catch
    :exit, reason -> {:error, {:claim_exit, reason}}
  end

  defp activate_member(state, identity, observer) do
    case state.characters[identity] do
      nil ->
        {:reply, {:error, :stale_transfer}, state}

      c ->
        case activate_player_safe(c.player, identity) do
          :ok ->
            Replication.join(state.replication, identity, c.id, c.epoch, c.player, c.gate)

            :ok = Replication.put_observer(state.replication, identity, c.gate, observer)

            # Player 的异步 result 与本调用不同发送者，显式屏障保证首帧已安装。
            result = Player.observe(c.player)
            Replication.result(state.replication, result)
            :ok = Replication.flush(state.replication)

            state =
              if c[:ship_ref],
                do: put_in(state.characters[identity].observation, result),
                else: state

            {:reply, :ok, state}

          {:error, :stale_owner} ->
            # 预备态已被更高 epoch 取代并自行正常退出：仅清理本成员，绝不击穿目标 Scene 与其他无关玩家。
            next = drop_without_stop(state, identity, 2)
            {:reply, {:error, :stale_owner}, next}

          {:error, reason} ->
            # 激活超时或异常时，预备 Player 可能仍在邮箱中排队并随后抢占 BodyStore 所有权；
            # 必须在返回失败前同步彻底终止该预备 Player，杜绝迟到激活窃取持久身体所有权。
            terminate_prepared_player_sync(state.players, c.player)
            next = drop_without_stop(state, identity, 2)
            {:reply, {:error, reason}, next}
        end
    end
  end

  defp activate_player_safe(player, identity) do
    Player.activate(player, identity)
  catch
    :exit, reason -> {:error, {:activate_exit, reason}}
  end

  defp terminate_prepared_player_sync(_players_sup, player) when is_pid(player) do
    if Process.alive?(player) do
      # 预备态 Player 尚未进入活跃模拟，超时失败时无需再排队等待 5s 优雅停机以免阻塞全区 tick；
      # 直接终止进程并以短屏障等待 :DOWN，保证返回错误后不再迟到抢占 BodyStore 所有权。
      mon = Process.monitor(player)
      Process.exit(player, :kill)

      receive do
        {:DOWN, ^mon, :process, ^player, _} -> :ok
      after
        200 ->
          Process.demonitor(mon, [:flush])
          :ok
      end
    else
      :ok
    end
  end

  defp drop_durable(state, identity, reason) do
    case Map.get(state.characters, identity) do
      nil ->
        {:ok, state}

      c ->
        # 必须先确认 Player.stop 完成身体落盘停机，再移除成员并返回 :ok；
        # 若 Player.stop 超时（例如 body_detach 阻塞），保留成员并返回错误，避免上层误认已落盘而丢身体数据。
        case Player.stop(c.player) do
          :ok ->
            {:ok, finish_drop(state, identity, c, reason)}

          {:error, stop_reason} ->
            # 身体落盘未结束仍保留成员，连接离场已足以撤销驾驶权限。
            {:error, stop_reason, remove_vehicle_member(state, identity, c.id)}
        end
    end
  end

  defp drop(state, identity, reason) do
    case Map.get(state.characters, identity) do
      nil ->
        state

      c ->
        _ = Player.stop(c.player)
        finish_drop(state, identity, c, reason)
    end
  end

  defp drop_without_stop(state, identity, reason) do
    case Map.get(state.characters, identity) do
      nil -> state
      c -> finish_drop(state, identity, c, reason)
    end
  end

  defp finish_drop(state, identity, c, reason) do
    runtime_event(state, :session_end, %{
      session_epoch: identity.session_epoch,
      entity_id: c.id,
      entity_epoch: c.epoch,
      reason: reason,
      content_version: state.content_version
    })

    Process.demonitor(c.monitor, [:flush])
    close_sink(state, c.gate, identity, reason)
    Replication.leave(state.replication, identity, c.id, c.epoch, state.tick)
    {trade, trade_updates} = Trade.leave(state.trade, identity)

    next = %{
      state
      | characters: Map.delete(state.characters, identity),
        character_ids: Map.delete(state.character_ids, c.id),
        dialogue: Dialogue.leave(state.dialogue, identity),
        trade: trade
    }

    next = revoke_mob_player(next, c)
    next = remove_vehicle_member(next, identity, c.id)
    push_trade_updates(next, trade_updates)
    schedule_trade(next)
  end

  # 已发送的采样按 Scene 消息顺序先于撤销。待发快照也要剔除旧 PID，避免重新接纳。
  defp revoke_mob_player(%{mob_runtime: runtime} = state, %{kind: 0} = c) when is_pid(runtime) do
    Mobs.player_left(runtime, c.id)

    case state.mob_pending do
      nil ->
        state

      {:scene_tick, tick, now, revision, players, weather, us} ->
        remaining = Enum.reject(players, &(&1.player_pid == c.player))
        %{state | mob_pending: {:scene_tick, tick, now, revision, remaining, weather, us}}
    end
  end

  defp revoke_mob_player(state, _), do: state

  defp valid_arrival?(s, %{
         vehicle_cut: %{ref: ref, cut_tick: tick},
         simulation_tick: tick,
         id: id
       }) do
    case s.vehicle_reservations[ref] do
      %{ready: true, group: group} -> id in group.cids
      _ -> false
    end
  end

  defp valid_arrival?(_, %{vehicle_cut: g}) when g != nil, do: false
  defp valid_arrival?(s, cut), do: inside?(cut.state.position, s.config.authority)

  defp vehicle_speed(speed) when is_number(speed) and speed >= 30 and speed <= 60, do: speed / 1

  defp vehicle_ready?(%{kind: 0, observation: %{dialogue_available: true}}), do: true
  defp vehicle_ready?(_), do: false

  defp vehicle_action_reply(state, c, request) do
    v = state.vehicles
    cid = c.id
    id = request.vehicle_id
    pos = c.observation.state.position

    result =
      case request.action_kind do
        0 ->
          # 使用落脚面部署，中心点到脚底之间的高度不应造成首拍自由落体。
          profile = state.config.profile

          origin =
            if c.observation.state.grounded == 1 do
              put_elem(pos, 1, elem(pos, 1) - profile.half_height - profile.skin)
            else
              pos
            end

          Vehicles.spawn(
            v,
            cid,
            request.target_id,
            origin,
            [canonical: true],
            Clock.step_time_us(state, state.tick + 1)
          )

        1 ->
          Vehicles.board(v, cid, id, pos)

        2 ->
          Vehicles.disembark(v, cid, id)

        3 ->
          Vehicles.claim_station(v, cid, id, request.target_id)

        4 ->
          Vehicles.release_station(v, cid, id, request.target_id)

        5 ->
          Vehicles.helm_intent(v, cid, id, request)

        6 ->
          Vehicles.set_channel(v, cid, id, request)

        7 ->
          Vehicles.despawn(v, cid, id)
      end

    case result do
      {:ok, point, vehicles} when request.action_kind == 2 ->
        send(
          c.player,
          {:vehicle_pose, state.tick + 1, point.position_m, point.position_m, point.velocity_m_s,
           0}
        )

        {:reply, {:ok, id}, broadcast_vehicle(%{state | vehicles: vehicles}, id)}

      {:ok, _, vehicles} when request.action_kind == 7 ->
        {:reply, {:ok, id}, retire_vehicle(%{state | vehicles: vehicles}, id, 0)}

      {:ok, entry, vehicles} ->
        state = if request.action_kind == 0, do: VehicleWindow.open(state, entry), else: state
        {:reply, {:ok, entry.id}, broadcast_vehicle(%{state | vehicles: vehicles}, entry.id)}

      {:error, reason, vehicles} ->
        {:reply, {:error, reason}, %{state | vehicles: vehicles}}

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  defp remove_vehicle_member(state, identity, cid) do
    views = Map.new(state.vehicle_views, fn {id, seen} -> {id, MapSet.delete(seen, identity)} end)
    state = %{state | vehicle_views: views}

    case state.vehicles.rider_index[cid] do
      nil ->
        state

      id ->
        state =
          case state.vehicles.entries[id].transfer do
            nil -> state
            g -> VehicleTransfer.abort(state, g)
          end

        vehicles = Vehicles.on_player_leave(state.vehicles, cid)
        broadcast_vehicle(%{state | vehicles: vehicles}, id)
    end
  end

  defp advance_vehicle(_, %{transfer: t} = e) when t != nil, do: e

  defp advance_vehicle(state, e) do
    case VehicleWindow.environment(state, e) do
      :waiting -> e
      env -> VehicleTransfer.advance(state, e, VoxelRegion.Vehicle.step(e.vehicle, env))
    end
  end

  defp step_vehicles(state) do
    vehicles =
      Vehicles.step(
        state.vehicles,
        Clock.step_time_us(state, state.tick),
        Clock.step_time_us(state, state.tick + 1),
        fn e -> advance_vehicle(state, e) end
      )

    Enum.reduce(vehicles.entries, %{state | vehicles: vehicles}, fn {id, entry}, acc ->
      acc = VehicleWindow.follow(acc, entry)

      # 同一 Scene 先发送乘员步后值，再发送公共时间线。移交中的乘员可能尚未到达目标场景。
      for p <- entry.vehicle.sim.state.passengers,
          identity = state.character_ids[Vehicles.rider_cid(p)] do
        send(
          state.characters[identity].player,
          {:vehicle_pose, state.tick, state.vehicles.entries[id].boarding[p.id], p.world_pos,
           p.world_vel, if(p.grounded, do: 1, else: 0)}
        )
      end

      if not match?(%{phase: :transferring}, entry.transfer) and
           state.tick - entry.last_broadcast_tick >= 3, do: broadcast_vehicle(acc, id), else: acc
    end)
  end

  defp broadcast_vehicle(state, id) do
    state = put_in(state.vehicles.entries[id].last_broadcast_tick, state.tick)

    Enum.reduce(state.characters, state, fn {identity, c}, acc ->
      publish_vehicle(acc, id, identity, c)
    end)
  end

  defp publish_vehicle(state, id, identity, c) do
    entry = state.vehicles.entries[id]
    seen = Map.get(state.vehicle_views, id, MapSet.new())
    known = MapSet.member?(seen, identity)

    visible =
      vehicle_ready?(c) and
        (state.vehicles.rider_index[c.id] == id or
           AOI.visible?(c.observation.state.position, entry.vehicle.sim.state.pos, known))

    cond do
      visible ->
        unless known do
          state.sink.reliable(
            c.gate,
            identity,
            :control,
            Vehicles.enter_msg(identity, entry, state.tick)
          )
        end

        state.sink.reliable(
          c.gate,
          identity,
          :control,
          Vehicles.state_msg(identity, entry, state.tick)
        )

        if known, do: state, else: put_in(state.vehicle_views[id], MapSet.put(seen, identity))

      known ->
        state.sink.reliable(c.gate, identity, :control, Vehicles.leave_msg(identity, id, 2))
        put_in(state.vehicle_views[id], MapSet.delete(seen, identity))

      true ->
        state
    end
  end

  defp retire_vehicle(state, id, reason) do
    for identity <- Map.get(state.vehicle_views, id, []) do
      state.sink.reliable(
        state.characters[identity].gate,
        identity,
        :control,
        Vehicles.leave_msg(identity, id, reason)
      )
    end

    VehicleWindow.close(%{state | vehicle_views: Map.delete(state.vehicle_views, id)}, id)
  end

  defp dialogue_roster(state) do
    Map.new(state.characters, fn {identity, c} ->
      observation = c.observation

      {identity,
       %{
         id: c.id,
         epoch: c.epoch,
         kind: c.kind,
         name: c.name,
         available:
           observation != nil and observation.dialogue_available and state.failure == nil,
         position: if(observation && observation.state, do: observation.state.position)
       }}
    end)
  end

  defp resolve_whisper_target(state, identity, request, roster) do
    channel = Map.get(request, :channel, 0)
    target_id = Map.get(request, :target_id, 0)
    speaker = roster[identity]

    if channel == 1 and speaker != nil and is_integer(target_id) and target_id > 0 and
         target_id != speaker.id and
         not Enum.any?(roster, fn {_, other} -> other.id == target_id end) do
      state.online_lookup.(target_id)
    else
      nil
    end
  end

  defp default_online_lookup(cid) when is_integer(cid) do
    if Code.ensure_loaded?(WorldServer.Session) and
         function_exported?(WorldServer.Session, :lookup_online, 1) do
      apply(WorldServer.Session, :lookup_online, [cid])
    else
      case :ets.lookup(:world_session_online, cid) do
        [{^cid, entry}] -> entry
        [] -> nil
      end
    end
  rescue
    ArgumentError -> nil
  end

  defp normalize_npc_status(%{thinking: thinking, activity: activity})
       when is_boolean(thinking) and is_binary(activity) do
    %{thinking: thinking, activity: truncate_utf8_bytes(activity, 128)}
  end

  defp normalize_npc_status(_), do: %{thinking: false, activity: ""}

  defp truncate_utf8_bytes(str, max_bytes) when byte_size(str) <= max_bytes, do: str

  defp truncate_utf8_bytes(str, max_bytes) do
    str
    |> String.graphemes()
    |> Enum.reduce_while({[], 0}, fn g, {acc, size} ->
      gsize = byte_size(g)

      if size + gsize <= max_bytes,
        do: {:cont, {[g | acc], size + gsize}},
        else: {:halt, {acc, size}}
    end)
    |> elem(0)
    |> Enum.reverse()
    |> IO.iodata_to_binary()
  end

  defp npc_status_frame(recipient, %{
         id: id,
         epoch: epoch,
         npc_status: %{thinking: thinking, activity: activity}
       }) do
    %Session.NpcStatus{
      identity: recipient,
      entity_id: id,
      entity_epoch: epoch,
      flags: if(thinking, do: 1, else: 0),
      activity: activity
    }
  end

  defp broadcast_npc_status(state, npc) do
    if state.failure == nil do
      for {recipient, c} <- state.characters,
          c.kind == 0 and c.observation != nil and c.observation.dialogue_available do
        state.sink.reliable(c.gate, recipient, :control, npc_status_frame(recipient, npc))
      end
    end

    :ok
  end

  defp push_existing_npc_statuses(state, recipient, gate) do
    state.characters
    |> Map.values()
    |> Enum.filter(fn c ->
      c.kind == 1 and (c.npc_status.thinking or c.npc_status.activity != "")
    end)
    |> Enum.sort_by(& &1.id)
    |> Enum.each(fn npc ->
      state.sink.reliable(gate, recipient, :control, npc_status_frame(recipient, npc))
    end)
  end

  defp close_sink(state, gate, identity, reason), do: state.sink.close(gate, identity, reason)

  defp schedule_dialogue(state) do
    if state.dialogue_timer, do: Process.cancel_timer(elem(state.dialogue_timer, 0))

    timer =
      case Dialogue.next_expiry(state.dialogue) do
        nil ->
          nil

        deadline ->
          {:erlang.start_timer(
             max(0, deadline - div(now(state), 1000)),
             self(),
             :dialogue_expire
           ), deadline}
      end

    %{state | dialogue_timer: timer}
  end

  defp push_trade_updates(state, updates) do
    for {recipient, update} <- updates do
      case Map.get(state.characters, recipient) do
        %{gate: gate} -> state.sink.reliable(gate, recipient, :control, update)
        _ -> :ok
      end
    end

    :ok
  end

  defp schedule_trade(state) do
    if state.trade_timer, do: Process.cancel_timer(elem(state.trade_timer, 0))

    timer =
      case Trade.next_expiry(state.trade) do
        nil ->
          nil

        deadline ->
          {:erlang.start_timer(
             max(0, deadline - div(now(state), 1000)),
             self(),
             :trade_expire
           ), deadline}
      end

    %{state | trade_timer: timer}
  end

  defp new_conversation_id(dialogue) do
    <<id::unsigned-64>> = :crypto.strong_rand_bytes(8)

    if id == 0 or Map.has_key?(dialogue.conversations, id),
      do: new_conversation_id(dialogue),
      else: id
  end

  defp now(state), do: Clock.monotonic(state)

  defp schedule(state) do
    delay = max(0, div(deadline(state, state.tick + 1) - now(state) + 999, 1000))

    if delay == 0 do
      send(self(), :tick)
    else
      {module, ref} = state.clock
      module.schedule(ref, self(), delay)
    end
  end

  defp deadline(state, tick), do: Clock.deadline(state, tick)

  defp runtime_event(state, event, facts) do
    level =
      if event in [:input_arrival, :input_selected, :input_wait, :region_tick],
        do: :debug,
        else: :info

    Logger.log(level, fn ->
      Jason.encode!(
        Map.merge(
          %{
            schema: "voxim-scene-v1",
            event: event,
            node: Atom.to_string(node()),
            process: inspect(self()),
            scene_id: state.scene_id,
            scene_epoch: state.scene_epoch,
            server_tick: state.tick,
            monotonic_us: now(state),
            time_domain: :scene_clock_monotonic_us,
            transaction_seq: state.updates.transaction_seq,
            collision_revision: state.updates.revision
          },
          facts
        )
      )
    end)
  end

  defp push_topology_config(characters, config) do
    Enum.each(characters, fn {_identity, character} ->
      Player.update_topology_config(
        character.player,
        config.authority,
        config.neighbours,
        config.travel,
        Map.get(config, :transfer_targets, [])
      )
    end)
  end

  defp join_and_monitor_weather_pg(scope, group) do
    case Process.whereis(scope) do
      pid when is_pid(pid) ->
        mon_ref = Process.monitor(pid)
        :ok = VoxelRegion.Weather.join_subscribers(scope, group)
        mon_ref

      nil ->
        nil
    end
  catch
    :exit, _ -> nil
  end

  defp do_trade_action(identity, request, state) do
    monotonic_ms = div(now(state), 1000)
    roster = dialogue_roster(state)
    {trade, outcome, updates} = Trade.handle(state.trade, identity, request, roster, monotonic_ms)
    state = %{state | trade: trade} |> schedule_trade()
    push_trade_updates(state, updates)

    reply =
      case outcome do
        {:settle, plan} ->
          peers =
            Enum.map(plan.peers, fn %{identity: peer_id, cid: cid} ->
              gate =
                case Map.get(state.characters, peer_id),
                  do: (
                    %{gate: g} -> g
                    _ -> nil
                  )

              %{identity: peer_id, cid: cid, gate: gate}
            end)

          {:settle, %{plan | peers: peers}}

        other ->
          other
      end

    Logger.info(
      "trade_session scene_id=#{state.scene_id} request_id=#{Map.get(request, :request_id)} action=#{Map.get(request, :action)} outcome=#{inspect(elem(reply, 0))}"
    )

    {:reply, reply, state}
  end

  defp module_disabled?(%{world_profile: %WorldProfile{} = profile}, module),
    do: not WorldProfile.module_enabled?(profile, module)

  defp module_disabled?(_, _), do: false

  defp isolated_account?(%{world_profile: %WorldProfile{} = profile}),
    do: WorldProfile.isolated_account?(profile)

  defp isolated_account?(_), do: false

  defp player_capacity(%{world_profile: %WorldProfile{quota: %{max_players: max}}})
       when is_integer(max) and max > 0,
       do: max

  defp player_capacity(%{max_players: max}) when is_integer(max) and max > 0,
    do: max

  defp player_capacity(%{config: %{probes: probes}}), do: length(probes)

  defp resolve_world_profile(nil), do: {:ok, nil}
  defp resolve_world_profile(%WorldProfile{} = profile), do: WorldProfile.validate(profile)
  defp resolve_world_profile(_), do: {:error, :invalid_profile}

  defp apply_movement_profile(config, %WorldProfile{movement_profile: %Session.Profile{} = mp}) do
    %{config | profile: mp, profile_tuple: compile_profile!(mp)}
  end

  defp apply_movement_profile(config, _), do: config

  defp compile_profile!(%Session.Profile{} = profile) do
    Session.Codec.valid_profile!(profile)
    profile_bytes = Session.Codec.profile_float_bytes()
    <<bytes::binary-size(^profile_bytes), 60::16>> = Session.Codec.encode_profile(profile)
    for(<<value::float-64 <- bytes>>, do: value) |> List.to_tuple()
  end

  defp inside?(point, domain), do: SceneServer.Movement.Authority.contains?(point, domain)

  defp float_tuple(values), do: values |> Enum.map(&(&1 / 1)) |> List.to_tuple()
  defp map_tuple(tuple, fun), do: tuple |> Tuple.to_list() |> Enum.map(fun) |> List.to_tuple()
  @doc "命中确认共用同一载荷，按接收者替换会话身份。"
  def projectile_message(identity, hit, seq) do
    {_, projectile_seq, projectile_n} = hit.key

    %Session.ProjectileHit{
      identity: identity,
      world_seq: seq,
      projectile_seq: projectile_seq,
      projectile_n: projectile_n,
      source_id: hit.actor.cid,
      source_life: hit.actor.life_generation,
      target_id: hit.target.id,
      target_life: hit.target.life_generation,
      q_j: hit.q_j,
      position: hit.position
    }
  end

  @doc "接纳弹丸时向原会话直投目标生命，远距离不依赖 AOI。邻区仅转发一跳并排除双方。"
  def projectile_life(scene, position, hit, body) do
    frame =
      SceneServer.Movement.ToolAction.life_message(
        hit.target.id,
        hit.target.life_generation,
        body
      )

    if source = hit[:source_scene],
      do: send(source, {:projectile_life, hit.actor.identity, frame})

    send(scene, {:combat_event, position, [hit.actor.cid, hit.target.id], frame})
  end

  defp disconnect_member(state, identity) do
    case Map.get(state.characters, identity) do
      nil ->
        {:reply, :ok, state}

      %{lingering: true} ->
        {:reply, :ok, state}

      c ->
        case Player.begin_disconnect_linger(c.player) do
          {:ok, :lingering, remaining_ticks} ->
            updated = put_in(state.characters[identity], Map.put(c, :lingering, true))
            {:reply, {:ok, :lingering, remaining_ticks}, updated}

          {:error, reason} ->
            {:reply, {:error, reason}, state}

          {:ok, :not_in_combat} ->
            case drop_durable(state, identity, 1) do
              {:ok, next} -> {:reply, :ok, next}
              {:error, stop_reason, unchanged} -> {:reply, {:error, stop_reason}, unchanged}
            end
        end
    end
  end

  defp bind_member(state, old, c, fresh, gate) do
    next = finish_drop(state, old, c, 2)

    member =
      %{
        c
        | gate: gate,
          identity: fresh,
          epoch: fresh.session_epoch,
          monitor: Process.monitor(c.player),
          observation: nil
      }
      |> Map.delete(:lingering)

    Replication.join(state.replication, fresh, c.id, member.epoch, c.player, gate)
    put_member(next, member)
  end

  defp put_member(s, c) do
    %{
      s
      | characters: Map.put(s.characters, c.identity, c),
        character_ids: Map.put(s.character_ids, c.id, c.identity)
    }
  end
end
