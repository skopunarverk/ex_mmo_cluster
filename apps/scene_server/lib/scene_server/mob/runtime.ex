defmodule SceneServer.Mob.Runtime do
  @moduledoc "单 Scene 野怪 owner。只按 Scene 节拍推进，向复制层发布无观察者的只读目标。"
  use GenServer
  require Logger
  import SceneServer.Mob.Field, only: [center: 2]

  alias SceneServer.Mob.{
    Attack,
    Body,
    Delivery,
    Field,
    Geometry,
    Loot,
    LootRoll,
    Navigation,
    Species,
    Spawner
  }

  alias SceneServer.Movement.Replication
  alias WorldServer.Sovereignty
  alias MmoContracts.{Relation, Session}
  alias SceneServer.Movement.{CombatAccess, ToolAction}

  @doc "与 Scene 互相监视，野怪故障不传播到玩家。"
  def start(opts), do: GenServer.start(__MODULE__, Map.put(opts, :owner, self()))

  @call_timeout 5_000
  defp call(pid, message, timeout \\ @call_timeout)
  defp call(nil, _, _), do: {:error, :invalid_state}

  defp call(pid, message, timeout) do
    GenServer.call(pid, message, timeout)
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _ -> {:error, :invalid_state}
  end

  @projectile_timeout 100
  @doc "一拍内批量读取非休眠胶囊，最长等待一个野怪步长。"
  # Scene 仅在 DOWN 已撤销全部投影后清空句柄。
  def projectile_contexts(nil), do: {:ok, []}

  def projectile_contexts(pid) do
    GenServer.call(pid, :projectile_contexts, @projectile_timeout)
  catch
    :exit, {:noproc, _} -> {:error, :noproc}
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _ -> {:error, :unavailable}
  end

  @doc "更新场内热源。"
  def put_heat_sources(pid, sources), do: call(pid, {:heat_sources, sources})
  @doc "安装刷新领地。"
  def put_territory(pid, spec), do: call(pid, {:put_territory, spec})
  @doc "在线安装 Species.parse_catalog/2 返回的完整目录。"
  def put_species(pid, catalog) do
    if is_map(catalog) and
         Enum.all?(catalog, fn {id, spec} -> match?(%Species{id: ^id}, spec) end),
       do: call(pid, {:put_species, catalog}),
       else: {:error, :invalid_species_catalog}
  end

  @doc "替换物种掉落覆盖表。未指定的物种恢复内置表。"
  def put_loot_tables(pid, tables), do: call(pid, {:put_loot_tables, tables})
  @doc "从后续击杀的在线快照中撤销离场角色，不追溯已冻结的击杀。"
  def player_left(pid, cid), do: GenServer.cast(pid, {:player_left, cid})

  @doc "提交角色的稀有掉落选择，返回投票状态或拒绝原因。"
  def cast_loot_roll(pid, cid, id, choice), do: call(pid, {:cast_loot_roll, cid, id, choice})

  @doc "读取场内活动会话与最近 32 条结算。"
  def observe_loot_rolls(pid), do: call(pid, :observe_loot_rolls)

  @doc "移除刷新领地。"
  def remove_territory(pid, id), do: call(pid, {:remove_territory, id})

  @doc "按脚点生成，返回场内编号。"
  def spawn(pid, species, pos, opts), do: call(pid, {:spawn, species, pos, opts})
  @doc "读取场统计。"
  def observe(pid), do: call(pid, :observe)
  @doc "读取场内个体。"
  def observe_mob(pid, id), do: call(pid, {:observe, id})
  @doc "向指定目标转移威胁。"
  def taunt(pid, id, key, pos, lock), do: call(pid, {:taunt, id, key, pos, lock})

  @doc "将队友或自身的有效促愈治疗量分摊为交战野怪的治疗威胁（Phase 3）。"
  def apply_heal_event(pid, healer_key, patient_key, amount, pos),
    do: call(pid, {:heal_event, healer_key, patient_key, amount, pos})

  @doc "只在工具请求时取存活靶标。"
  def candidates(pid), do: call(pid, :candidates)
  @doc "同 Player 的胶囊中心和身体查询口径。"
  def hit_context(pid, id, body_for), do: call(pid, {:context, id, body_for})
  @doc "按动作身份提交一次作用。到达 owner 时已过等待期限的写请求不予接纳。"
  def receive_effect(pid, id, hit, timeout_ms \\ @call_timeout) do
    deadline_ms = Delivery.now_ms(pid) + timeout_ms
    call(pid, {:hit, id, hit, deadline_ms}, timeout_ms)
  end

  @doc "按同拍 XYZ 网格批量取工具上下文，只有探测对象附带生命报告。"
  def hit_contexts_in_range(pid, center, radius, body_for \\ nil),
    do: call(pid, {:range, center, radius, body_for})

  @impl true
  def init(opts) do
    enabled = Map.get(opts, :loot_enabled, false)
    unless is_boolean(enabled), do: raise(ArgumentError, "loot_enabled 必须为布尔值")

    timeout = Map.get(opts, :roll_timeout_ms, 60_000)
    unless is_integer(timeout) and timeout > 0, do: raise(ArgumentError, "roll_timeout_ms 必须为正整数")

    {catalog, opts} = Map.pop(opts, :species_catalog, Species.all())

    tables =
      case Loot.parse_tables(Map.get(opts, :loot_tables, %{}), catalog) do
        {:ok, tables} -> Map.merge(Loot.defaults(), tables)
        {:error, reason} -> raise ArgumentError, "无效掉落表 #{inspect(reason)}"
      end

    field =
      Field.new(
        Keyword.merge(
          [idle_wander_radius_m: 4.0],
          Keyword.merge(Map.get(opts, :field_opts, []),
            scene_id: opts.scene_id,
            species_catalog: catalog,
            loot_enabled: enabled
          )
        )
      )

    corpse_publish_ms = Map.get(opts, :corpse_publish_ms, min(5_000, field.corpse_retain_ms))

    unless is_integer(corpse_publish_ms) and corpse_publish_ms >= 0 and
             corpse_publish_ms <= field.corpse_retain_ms do
      raise ArgumentError, "corpse_publish_ms 必须是 0 到 #{field.corpse_retain_ms} 之间的整数"
    end

    field =
      Enum.reduce(Map.get(opts, :initial_territories, []), field, fn spec, acc ->
        case Spawner.put(acc, spec) do
          {:ok, next} -> next
          {:error, reason} -> raise ArgumentError, "无效初始领地 #{inspect(spec)} #{inspect(reason)}"
        end
      end)

    monitor = Process.monitor(opts.owner)

    # epoch 进入 u64 线协议与长期保存的作用键，不能使用随 VM 重置的计数器。
    <<nonce::unsigned-64>> = :crypto.strong_rand_bytes(8)
    epoch = rem(nonce, 0xFFFFFFFFFFFFFFFF) + 1
    {:ok, delivery_sup} = Task.Supervisor.start_link()
    Logger.metadata(scene_id: opts.scene_id, runtime_epoch: epoch)
    api = opts.world_api
    ref = opts.world_ref
    overrides = Map.new(opts.mob_env)
    sovereignty_enabled = Map.get(opts, :sovereignty_enabled, true)
    zone_fn = Map.get(overrides, :zone_fn, &zone/2)

    column =
      Map.get(overrides, :grid_fn, fn {x, lo, z}, {_, hi, _} ->
        snapshot(api, ref, x..x, lo..hi, z..z)
      end)

    env =
      Map.merge(
        %{
          air_k: 293.15,
          wind_mps: 0.0,
          visibility: 1.0,
          heat_sources: [],
          protected_fn: fn pos ->
            {x, _, z} = cell = Navigation.cell(pos)

            # 地块与主权共享同一次权威解析及读取时限，避免在两次查询之间再等待副本。
            read(api, ref, :protection_holder, fn source, world ->
              case source.protection_holder(world, cell) do
                {:ok, nil} -> sovereignty_enabled and city?(zone_fn, world, {x, z})
                {:ok, _} -> true
                error -> error
              end
            end)
          end,
          occluded_fn: fn a, b -> occluded?(api, ref, a, b) end,
          grid_fn: fn a, b -> grid(api, ref, a, b) end,
          ground_fn: fn pos, species -> Navigation.resolve_ground(column, pos, species) end,
          max_nodes: 512
        },
        overrides
      )

    {:ok, sources} = prepare_sources(env.heat_sources)

    # 初始化只确定来源与就绪状态，第一拍才需要服务器采样时刻。
    {mode, _, error} =
      weather_source(
        opts[:weather_ets_table],
        Map.get(opts, :initial_weather_source, :local),
        nil
      )

    {:ok,
     Map.merge(opts, %{
       env: %{env | heat_sources: sources},
       field: field,
       corpse_publish_ms: corpse_publish_ms,
       weather_mode: mode,
       weather_error: if(mode == :static, do: nil, else: error || :pending),
       tick: 0,
       now: 0,
       revision: 0,
       owner_monitor: monitor,
       runtime_epoch: epoch,
       loot_tables: tables,
       economy_grant_fn: Map.get_lazy(opts, :economy_grant_fn, fn -> economy_grant(api, ref) end),
       recent_loots: [],
       loot_players: %{},
       party_lookups: %{},
       active_rolls: %{},
       recent_roll_results: [],
       roll_timeout_ms: timeout,
       delivery_sup: delivery_sup,
       deliveries: %{},
       trajectories: %{},
       step_us: 0,
       dropped_ticks: 0
     })}
  end

  @impl true
  def terminate(_, s), do: Supervisor.stop(s.delivery_sup)

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, %{owner_monitor: ref} = s),
    do: {:stop, :normal, s}

  def handle_info({ref, result}, s) when is_reference(ref),
    do: finish_party_lookup(s, ref, {:reply, result})

  def handle_info({:DOWN, ref, :process, _, reason}, s),
    do: finish_party_lookup(s, ref, {:down, reason})

  def handle_info({:party_lookup_timeout, ref}, s),
    do: finish_party_lookup(s, ref, :timeout)

  def handle_info({:mob_loot_settled, receipt}, s) do
    level = if receipt.event == :mob_loot_granted, do: :info, else: :error
    Logger.log(level, fn -> Jason.encode!(receipt) end)
    {:noreply, %{s | recent_loots: [receipt | Enum.take(s.recent_loots, 31)]}}
  end

  def handle_info({:mob_attack_settled, action, result}, s),
    do: {:noreply, finish_delivery(s, action, result)}

  def handle_info({{:delivery_down, action}, _, :process, _, reason}, s),
    do: {:noreply, finish_delivery(s, action, {:delivery_exit, reason})}

  @impl true
  def handle_cast({:player_left, cid}, s),
    do: {:noreply, %{s | loot_players: Map.delete(s.loot_players, cid)}}

  def handle_cast({:heal_event, healer_key, patient_key, amount, pos}, s) do
    case Field.apply_heal_event(s.field, healer_key, patient_key, amount, pos, s.now) do
      {:error, _} -> {:noreply, s}
      field -> {:noreply, %{s | field: field}}
    end
  end

  def handle_cast({:scene_tick, tick, now, revision, players, source, step_us}, s) do
    us = MmoContracts.ServerTime.server_us()
    {mode, sampler, source_error} = weather_source(s[:weather_ets_table], source, us)
    env = Map.merge(s.env, %{revision: revision, weather_fn: sampler})

    sensed =
      for p <- players,
          Map.get(p, :alive, true),
          do:
            p
            |> Map.put_new(:casting?, false)
            |> Map.put_new(:noise_level, 0.0)
            |> Map.put_new(:hostile?, true)

    # 受击回调也消费最近一拍的在线名单。倒地不影响分配，但不进入 AI 感知。
    loot_players =
      for %{controller: "player", key: {cid, _, _}, pos: pos} <- players,
          into: %{},
          do: {cid, pos}

    {field, spawns} =
      Spawner.step(s.field, now, us, env.protected_fn, s.runtime_epoch, env.ground_fn)

    {next_field, events} = Field.step(field, sensed, env, now, 0.1)

    # 只记录实际积分的 100 ms；未调度的时段是缺口，出生和休眠再激活均从当前实步开始。
    trajectories =
      for id <- next_field.active_ids, into: %{} do
        old = field.mobs[id]
        current = next_field.mobs[id]
        spec = Species.fetch!(field.species_catalog, current.species_id)
        {valid, history} = Map.get(s.trajectories, id, {step_us - 100_000, []})
        start = max(valid, step_us - 100_000)

        steps =
          if start < step_us do
            [{start, step_us, center(old, spec), center(current, spec)} | Enum.take(history, 2)]
          else
            []
          end

        {id, {valid, steps}}
      end

    field = next_field

    # 空步没有恢复证据。同拍任一脚点缺样时，其他成功样本不能掩盖失败。
    {events, result} =
      Enum.flat_map_reduce(events, source_error, fn
        {:mob_weather_unavailable, reason}, _ -> {[], reason}
        :mob_weather_sampled, nil -> {[], :sampled}
        :mob_weather_sampled, previous -> {[], previous}
        event, previous -> {[event], previous}
      end)

    error =
      case result do
        :sampled -> nil
        nil when mode != :static -> s.weather_error
        reason -> reason
      end

    if error != nil and (error != s.weather_error or s.tick == 0),
      do:
        Logger.warning(
          Jason.encode!(%{
            event: :mob_weather_unavailable,
            mode: mode,
            reason: error,
            scene_id: s.scene_id,
            server_tick: tick
          })
        )

    skipped = div(tick - s.tick, 6) - 1

    next = %{
      s
      | field: field,
        trajectories: trajectories,
        step_us: step_us,
        weather_mode: mode,
        weather_error: error,
        tick: tick,
        now: now,
        revision: revision,
        dropped_ticks: s.dropped_ticks + skipped
    }

    next = expire_rolls(%{next | loot_players: loot_players})
    next = dispatch_events(next, spawns ++ events, players, s.field.mobs)

    for id <- s.field.active_ids,
        old = s.field.mobs[id],
        m = next.field.mobs[id],
        old.body != m.body do
      spec = Species.fetch!(s.field.species_catalog, m.species_id)
      if Body.life(old.body, spec) != Body.life(m.body, spec), do: broadcast_life(next, m, spec)
    end

    publish(next)
    send(s.owner, {:mob_tick_done, self()})
    {:noreply, next}
  end

  defp weather_source(nil, :local, _), do: {:static, nil, nil}

  defp weather_source(table, :local, us) do
    case :ets.whereis(table) do
      :undefined -> missing_source(:ets, :ets_missing)
      _ -> {:ets, &weather(table, &1, us), nil}
    end
  end

  defp weather_source(table, {:peer, frame, id, time}, _) do
    case read_ets(fn -> VoxelRegion.Weather.get_spatial_config(table, id) end) do
      {:ok, config} ->
        {:subscription,
         fn pos ->
           climate(VoxelRegion.Weather.evaluate_snapshot_at(frame, config, pos, time))
         end, nil}

      :error ->
        missing_source(:subscription, :config_missing)

      {:unavailable, reason} ->
        missing_source(:subscription, reason)
    end
  end

  defp weather_source(_, :pending, _), do: missing_source(:subscription, :pending)
  defp missing_source(mode, reason), do: {mode, fn _ -> {:unavailable, reason} end, reason}

  defp weather(table, pos, us) do
    case read_ets(fn -> VoxelRegion.Weather.sample_at(table, pos, us) end) do
      {:ok, w} ->
        climate(w)

      :unavailable ->
        {:unavailable,
         if(:ets.whereis(table) == :undefined, do: :ets_missing, else: :sample_missing)}

      {:unavailable, _} = err ->
        err
    end
  end

  # 表可能在 Weather 的 whereis 与 lookup 之间被删除或替换。
  defp read_ets(read) do
    read.()
  catch
    :error, :badarg ->
      case __STACKTRACE__ do
        [{:ets, :lookup, _, _} | _] -> {:unavailable, :ets_missing}
        trace -> :erlang.raise(:error, :badarg, trace)
      end
  end

  defp prepare_sources(sources) do
    if Field.valid_heat_sources?(sources),
      do: {:ok, Field.index_heat_sources(sources)},
      else: {:error, :invalid_heat_sources}
  end

  defp climate(w),
    do: %{
      air_k: w.air_temperature_c + 273.15,
      wind_mps: w.wind_speed_mps,
      visibility: 1.0 - w.fog
    }

  @impl true
  def handle_call(:projectile_contexts, _, s) do
    contexts = for id <- Enum.sort(s.field.active_ids), do: context(s, s.field.mobs[id], nil)
    {:reply, {:ok, contexts}, s}
  end

  def handle_call({:heat_sources, sources}, _, s) do
    case prepare_sources(sources) do
      {:ok, index} -> {:reply, :ok, put_in(s.env.heat_sources, index)}
      error -> {:reply, error, s}
    end
  end

  def handle_call(:observe_loot_rolls, _, s) do
    active = Enum.sort_by(Map.values(s.active_rolls), &{&1.created_at_ms, &1.roll_id})
    {:reply, %{active_rolls: active, recent_roll_results: s.recent_roll_results}, s}
  end

  def handle_call({:cast_loot_roll, cid, id, choice}, _, s) do
    case LootRoll.vote(s.active_rolls, id, cid, choice) do
      {:ok, active, status} ->
        {:reply, {:ok, status}, %{s | active_rolls: active}}

      {:settled, active, result} ->
        {:reply, {:ok, :settled}, settle_roll(result, %{s | active_rolls: active})}

      {:error, _} = error ->
        {:reply, error, s}
    end
  end

  def handle_call({:put_species, catalog}, _, s) do
    case Field.put_species(s.field, catalog) do
      {:ok, field, events} ->
        {:reply, :ok, dispatch_events(%{s | field: field}, events, [], s.field.mobs)}

      error ->
        {:reply, error, s}
    end
  end

  def handle_call({:put_loot_tables, tables}, _, s) do
    case Loot.parse_tables(tables, s.field.species_catalog) do
      {:ok, overrides} -> {:reply, :ok, %{s | loot_tables: Map.merge(Loot.defaults(), overrides)}}
      error -> {:reply, error, s}
    end
  end

  def handle_call({:put_territory, spec}, _, s),
    do: territory_reply(Spawner.put(s.field, spec), s)

  def handle_call({:remove_territory, id}, _, s),
    do: territory_reply(Spawner.remove(s.field, id), s)

  def handle_call({:heal_event, healer_key, patient_key, amount, pos}, _, s) do
    case Field.apply_heal_event(s.field, healer_key, patient_key, amount, pos, s.now) do
      {:error, _} = err -> {:reply, err, s}
      field -> {:reply, :ok, %{s | field: field}}
    end
  end

  def handle_call(:observe, _, s),
    do:
      {:reply,
       Map.merge(Field.observe(s.field), %{
         server_tick: s.tick,
         runtime_epoch: s.runtime_epoch,
         corpse_publish_ms: s.corpse_publish_ms,
         dropped_ticks: s.dropped_ticks,
         weather_mode: s.weather_mode,
         weather_health: if(s.weather_error, do: :unavailable, else: :ok),
         weather_error: s.weather_error,
         territories: map_size(s.field.territories),
         loot_enabled: s.field.loot_enabled,
         recent_loots: s.recent_loots,
         heat_sources: if(s.env.heat_sources == [], do: 0, else: s.env.heat_sources.count)
       }), s}

  def handle_call({:observe, id}, _, s) do
    result =
      with {:ok, view} <- Field.observe_mob(s.field, id) do
        {:ok,
         Map.merge(view, %{
           entity_id: entity_id(s, id),
           life_generation: s.field.mobs[id].body.life_generation
         })}
      end

    {:reply, result, s}
  end

  def handle_call({:spawn, species, pos, opts}, _, s) do
    with {:ok, resolved_pos} <- resolve_spawn_pos(s, species, pos, opts) do
      spawn_opts =
        Keyword.merge([yaw: 0.0], Keyword.take(opts, [:yaw, :pack_id]))
        |> Keyword.merge(
          now_ms: s.now,
          life_generation: s.runtime_epoch,
          protected_fn: s.env.protected_fn
        )

      case Field.spawn(s.field, species, resolved_pos, spawn_opts) do
        {:ok, field, id} ->
          log(s, :mob_spawn, id, %{species: species, pos: Tuple.to_list(resolved_pos)})
          valid = Keyword.get(opts, :valid_from_us, s.step_us)

          {:reply, {:ok, id},
           %{s | field: field, trajectories: Map.put(s.trajectories, id, {valid, []})}}

        error ->
          {:reply, error, s}
      end
    else
      error -> {:reply, error, s}
    end
  end

  def handle_call({:taunt, id, key, pos, lock}, _, s) do
    case Field.taunt(s.field, id, key, pos, lock, s.now) do
      {:ok, field, events} ->
        {:reply, :ok, dispatch_events(%{s | field: field}, events, [], s.field.mobs)}

      error ->
        {:reply, error, s}
    end
  end

  def handle_call(:candidates, _, s) do
    handles = for {_, ids} <- s.field.grid, id <- ids, do: {entity_id(s, id), {:mob, self(), id}}
    {:reply, {:ok, handles}, s}
  end

  def handle_call({:range, center, radius, body_for}, _, s) do
    contexts =
      Field.in_range(s.field, center, radius)
      |> Enum.sort_by(& &1.id)
      |> Enum.map(&context(s, &1, body_for))

    {:reply, {:ok, contexts}, s}
  end

  def handle_call({:context, id, body_for}, _, s) do
    case s.field.mobs[id] do
      nil -> {:reply, {:error, :not_found}, s}
      m -> {:reply, {:ok, context(s, m, body_for)}, s}
    end
  end

  def handle_call({:hit, id, h, deadline_ms}, {caller, _}, s) do
    actor = h.actor

    effect =
      h
      |> payload()
      |> Map.merge(%{effect_id: h.key, life_generation: h.target.life_generation})
      |> with_source(actor)

    case Field.apply_effect(s.field, id, effect, s.now, &authorize(s, &1, h)) do
      {:duplicate, _, r} ->
        {:reply, {:ok, receipt(s, id, r)}, s}

      {:error, :stale_life_generation} when is_map_key(h, :impact) ->
        {:reply, {:error, :stale_life}, s}

      {:ok, field, r} ->
        # Field 仅计算候选值。到提交点才检查期限，日志与复制开销不占用交付回复窗口。
        if Delivery.now_ms(caller) >= deadline_ms do
          {:reply, {:error, :request_expired}, s}
        else
          response = receipt(s, id, r)
          mob = field.mobs[id]
          spec = Species.fetch!(s.field.species_catalog, mob.species_id)

          cond do
            is_map_key(h, :impact) and is_map_key(response, :body) ->
              send(
                s.owner,
                {:combat_event, center(mob, spec), [actor.cid],
                 ToolAction.message(response, nil, 0)}
              )

            is_map_key(h, :q_j) ->
              body = report(r.life_after, r.status_after)
              SceneServer.Movement.Scene.projectile_life(s.owner, center(mob, spec), h, body)

            r.life_after != Body.life(s.field.mobs[id].body, spec) ->
              broadcast_life(s, mob, spec)

            true ->
              :ok
          end

          {:reply, {:ok, response}, %{s | field: field},
           {:continue, {:mob_hit, id, actor.cid, r, s.field.mobs}}}
        end

      error ->
        {:reply, error, s}
    end
  end

  @impl true
  def handle_continue({:mob_hit, id, source_id, r, previous}, s) do
    log(s, :mob_hit, id, %{
      source_id: source_id,
      part: r[:part],
      kind: r.kind,
      life: r.life_after,
      action_seq: elem(r.effect_id, 1),
      effect_id: inspect(r.effect_id)
    })

    s = dispatch_events(s, r.events, [], previous)
    if r.status_after == :dead, do: publish(s)
    {:noreply, s}
  end

  defp territory_reply({:ok, field}, s), do: {:reply, :ok, %{s | field: field}}
  defp territory_reply(error, s), do: {:reply, error, s}

  # 显式传入 resolve_ground: true 时复用与 Spawner 相同的单列贴地解析，防止悬空或埋地生成导致寻路永久 no_path。
  defp resolve_spawn_pos(s, species, pos, opts) do
    if Keyword.get(opts, :resolve_ground, false) do
      with {:ok, spec} <- Species.fetch(s.field.species_catalog, species) do
        s.env.ground_fn.(pos, spec)
      end
    else
      {:ok, pos}
    end
  end

  defp context(s, %{id: id} = m, body_for) do
    spec = Species.fetch!(s.field.species_catalog, m.species_id)
    eid = entity_id(s, id)
    {valid, steps} = Map.get(s.trajectories, id, {s.step_us, []})

    %{
      player: {:mob, self(), id},
      kind: :beast,
      admission: Field.admission(m),
      id: eid,
      identity: identity(s, id),
      life_generation: m.body.life_generation,
      position: center(m, spec),
      sim_tick: s.tick,
      valid_from_us: valid,
      reach_mps: Field.reach_mps(spec),
      trajectory: steps,
      velocity: m.velocity,
      profile: Field.profile(spec),
      scope: s.combat_scope,
      combat_view: s[:combat_view],
      status: m.body.status,
      tissue_k: Body.skin_k(m.body, spec),
      tissue_c_j_per_k: spec.skin_heat_cap_j_k,
      body: if(eid == body_for, do: report(Body.life(m.body, spec), m.body.status))
    }
  end

  defp authorize(s, m, h) do
    cond do
      h.target.id != entity_id(s, m.id) or h.target.identity != identity(s, m.id) ->
        {:error, :stale_owner}

      not CombatAccess.permitted?(
        s.world_ref,
        h.actor,
        context(s, m, nil),
        h.actor[:legality_resolver]
      ) ->
        {:error, :combat_not_permitted}

      true ->
        :accept
    end
  end

  defp payload(%{impact: impact, part: part}), do: impact(impact, part)

  defp payload(%{source_kind: 0, energy_j: j}),
    do: impact(%{energy_j: j, contact_kind: :blunt}, :torso)

  defp payload(%{mechanical: mech, q_j: q}) do
    effect = impact(mech, mech.part)
    if q == 0, do: effect, else: Map.put(effect, :heat_j, q)
  end

  defp payload(%{q_j: j}), do: %{kind: :heat, heat_j: j}
  defp payload(_), do: %{}

  defp impact(mech, part),
    do: %{kind: :impact, part: part, impact_j: mech.energy_j, contact_kind: mech.contact_kind}

  defp with_source(effect, %{kind: :world}), do: effect
  defp with_source(effect, %{kind: :beast}), do: effect

  # 控制者随权威作用冻结。离线或爆发来源仍能归属，但不能伪造实体代次建立仇恨。
  defp with_source(effect, %{cid: cid} = actor) do
    effect = Map.put(effect, :controller, actor[:controller])

    case actor do
      %{identity: identity, entity_epoch: epoch, life_generation: life}
      when not is_nil(identity) ->
        Map.merge(effect, %{
          source_key: {cid, epoch, life},
          source_pos: Map.get(actor, :feet, actor.position)
        })

      _ ->
        Map.put(effect, :source_cid, cid)
    end
  end

  defp with_source(effect, _), do: effect

  defp receipt(
         s,
         id,
         %{effect_id: {%{session_epoch: session}, seq}, source_key: {cid, _, life}, part: part} =
           r
       ) do
    %{
      source_id: cid,
      source_session: session,
      source_life: life,
      action_seq: seq,
      target_id: entity_id(s, id),
      target_life: r.life_generation,
      part: part,
      body: report(r.life_after, r.status_after)
    }
  end

  defp receipt(_, _, r), do: Map.delete(r, :events)

  defp broadcast_life(s, mob, spec) do
    body = report(Body.life(mob.body, spec), mob.body.status)
    frame = ToolAction.life_message(entity_id(s, mob.id), mob.body.life_generation, body)
    send(s.owner, {:combat_event, center(mob, spec), [], frame})
  end

  defp report(life, status),
    do: %{life: life, recoverable: if(status == :dead, do: 0, else: 100 - life)}

  defp entity_id(s, id), do: Field.entity_id(s.field, id)

  defp identity(s, id),
    do: %{
      session_epoch: s.runtime_epoch,
      character_id: entity_id(s, id),
      mob: true,
      scene_id: s.scene_id,
      mob_id: id
    }

  defp publish(s) do
    # 尸体只参与复制，生存期仍由 Field 的死亡记录决定，不回填活体或战斗索引。
    visible_ids =
      :queue.fold(
        fn id, ids ->
          if s.now - s.field.mobs[id].died_at_ms < s.corpse_publish_ms, do: [id | ids], else: ids
        end,
        MapSet.to_list(s.field.active_ids),
        s.field.corpses
      )

    targets =
      for id <- Enum.sort(visible_ids) do
        m = s.field.mobs[id]
        spec = Species.fetch!(s.field.species_catalog, m.species_id)
        yaw = Integer.mod(round(m.yaw * 65536 / (2 * :math.pi())), 65536)

        %{
          identity: identity(s, id),
          entity_id: entity_id(s, id),
          entity_epoch: s.runtime_epoch,
          kind: 2,
          profile: %{Relation.blank() | name: spec.name},
          life_generation: m.body.life_generation,
          body_status: SceneServer.Body.status_code(m.body.status),
          simulation_tick: s.tick,
          collision_revision: s.revision,
          state: %Session.State{
            position: center(m, spec),
            velocity: if(m.body.status == :dead, do: {0.0, 0.0, 0.0}, else: m.velocity),
            yaw: yaw,
            grounded: 1
          }
        }
      end

    Replication.put_targets(s.replication, targets)
  end

  # 组合根决定是否启用。权威节点的主权服务即使暂时离线也必须显式拒绝。
  defp zone(world, xz) do
    host = node(VoxelRegion.World.authority_ref(world))
    :erpc.call(host, Sovereignty, :inspect_zone, [Sovereignty, "qinglan", xz])
  end

  defp city?(zone_fn, world, xz) do
    case zone_fn.(world, xz) do
      %{security_tier: tier} -> tier == :city
      {:error, reason} -> {:unavailable, {:sovereignty_error, reason}}
      other -> {:unavailable, {:sovereignty_error, other}}
    end
  catch
    kind, reason -> {:unavailable, {:sovereignty_error, {kind, reason}}}
  end

  # 只有寻路需要邻列和台阶余量，领地直接读取单列。纵向留足低洼/阶梯垫层与净空，避免 2~4m 地形起伏截断脚下实心层导致假 no_path。
  defp grid(api, ref, {x, y, z}, {a, b, c}) do
    xs = (min(x, a) - 3)..(max(x, a) + 3)
    ys = (min(y, b) - 5)..(max(y, b) + 4)
    zs = (min(z, c) - 3)..(max(z, c) + 3)
    snapshot(api, ref, xs, ys, zs)
  end

  defp snapshot(api, ref, xs, ys, zs) do
    if Range.size(xs) * Range.size(ys) * Range.size(zs) > 32768 do
      {:unavailable, :grid_limit}
    else
      cells = for i <- xs, j <- ys, k <- zs, do: {i, j, k}

      case read(api, ref, :material_snapshot, [[], cells]) do
        %{probe_occupancy: rows} ->
          for %{refined: false, material: material, cell: coord} <- rows,
              not VoxelRegion.Phase.liquid?(material),
              into: %{} do
            {List.to_tuple(coord),
             if(MmoContracts.VoxelMaterialCatalog.blocks_movement?(material),
               do: :solid,
               else: :open
             )}
          end

        {:unavailable, _} = error ->
          error
      end
    end
  end

  defp occluded?(api, ref, {x, y, z}, {a, b, c}) do
    origin = {x, y + 0.5, z}
    distance = Geometry.distance(origin, {a, b + 0.5, c})

    if distance == 0 do
      false
    else
      dir = {(a - x) / distance, (b - y) / distance, (c - z) / distance}

      case read(api, ref, :sight_snapshot, [origin, [{dir, distance}]]) do
        %{hits: [hit]} -> hit != nil
        {:unavailable, _} = error -> error
      end
    end
  end

  # World 包装器的默认等待可达 300 秒。每个调用方一次只发起一个只读任务，超时即回收。
  defp read(api, ref, operation, args) when is_list(args) do
    read(api, ref, operation, fn source, world -> apply(source, operation, [world | args]) end)
  end

  defp read(api, ref, operation, query) do
    task =
      Task.async(fn ->
        try do
          {source, world} = authority(api, ref)
          query.(source, world)
        catch
          :exit, reason -> {:error, {:exit, reason}}
        end
      end)

    result =
      case Task.yield(task, 500) do
        {:ok, value} ->
          value

        nil ->
          Task.shutdown(task, :brutal_kill)
          :timeout
      end

    case result do
      {:error, reason} -> unavailable(operation, reason)
      :timeout -> unavailable(operation, :timeout)
      value -> value
    end
  end

  defp unavailable(operation, reason) do
    Logger.error(fn ->
      Jason.encode!(%{
        event: :mob_world_unavailable,
        operation: operation,
        reason: inspect(reason)
      })
    end)

    {:unavailable, {:world_error, reason}}
  end

  # 只有本步释放时需要按完整身份取 PID。闭包不携带场或玩家表。
  defp dispatch_events(s, events, players, previous) do
    Enum.reduce(events, s, fn
      {:mob_attack_cancelled, id, seq, _} = event, acc ->
        log_event(acc, event)
        broadcast_cue(acc, Attack.cancel_cue(previous[id], seq))
        acc

      {:mob_action_cue, _, _, _, _, _, _} = cue, acc ->
        broadcast_cue(acc, cue)
        acc

      {:mob_loot_eligible, id, species, territory, life, cid, pos, contributors}, acc ->
        grant_loot(acc, id, species, territory, life, cid, pos, contributors)

      {:mob_wall_impact, id, cell, spec}, acc ->
        log(acc, :mob_wall_impact, id, %{cell: Tuple.to_list(cell), attack: spec.name})
        dispatch_wall_impact(acc, id, cell, spec)
        acc

      {:mob_wall_stagger, id, cell}, acc ->
        log(acc, :mob_wall_stagger, id, %{cell: Tuple.to_list(cell)})
        acc

      {:mob_attack_release, id, seq, spec, target, origin, yaw}, acc ->
        %{player_pid: player} = Enum.find(players, &(&1.key == target))
        m = acc.field.mobs[id]

        actor = %{
          cid: entity_id(acc, id),
          identity: identity(acc, id),
          kind: :beast,
          combat_scope: acc[:combat_scope],
          controller: :beast,
          life_generation: m.body.life_generation,
          entity_epoch: acc.runtime_epoch,
          position: center(m, Species.fetch!(acc.field.species_catalog, m.species_id)),
          feet: origin
        }

        key = {:mob_attack, acc.scene_id, acc.runtime_epoch, id, seq}
        owner = self()
        occluded = acc.env.occluded_fn

        log(acc, :mob_attack_release, id, %{
          action_seq: seq,
          attack: spec.name,
          target: Tuple.to_list(target)
        })

        # 序号属于单怪，同帧多只首击必须各自拥有一条在途记录。
        action = {id, seq}

        {:ok, pid} =
          Task.Supervisor.start_child(acc.delivery_sup, fn ->
            result = Delivery.settle(player, target, actor, key, spec, yaw, occluded)
            send(owner, {:mob_attack_settled, action, result})
          end)

        ref = Process.monitor(pid, tag: {:delivery_down, action})
        pending = %{mob_id: id, target_key: target, release_ms: acc.now, monitor_ref: ref}
        %{acc | deliveries: Map.put(acc.deliveries, action, pending)}

      event, acc ->
        log_event(acc, event)
        acc
    end)
  end

  # Phase 3：野怪重型撞墙经由异步任务走 Phase 2 的 VoxelRegion.World.wild_impact 权威入口（零阻塞 10Hz 步）。
  defp dispatch_wall_impact(s, mob_id, cell, spec) do
    impact_spec = %{
      energy_j: spec.energy_j,
      contact_kind: spec.contact_kind,
      heat_j: Map.get(spec, :heat_j, 0.0)
    }

    cond do
      is_function(s.env[:wild_impact_fn], 3) ->
        Task.Supervisor.start_child(s.delivery_sup, fn ->
          s.env.wild_impact_fn.(mob_id, cell, impact_spec)
        end)

      s.world_api != nil and s.world_ref != nil ->
        api = s.world_api
        ref = s.world_ref

        Task.Supervisor.start_child(s.delivery_sup, fn ->
          try do
            {source, world} = authority(api, ref)

            if function_exported?(source, :wild_impact, 4) do
              source.wild_impact(world, mob_id, cell, impact_spec)
            end
          catch
            _, _ -> :ok
          end
        end)

      true ->
        :ok
    end
  end

  defp grant_loot(s, id, species, territory, life, killer, pos, contributors) do
    override =
      case s.field.territories[territory] do
        nil -> nil
        entry -> entry.spec.loot_table
      end

    if table = override || s.loot_tables[species] do
      # 队籍返回时可能已换表、离场或清理尸体，结算只消费本次击杀的不可变事实。
      kill = %{
        loot_key: Loot.loot_key(s.scene_id, s.runtime_epoch, id, life),
        mob_id: id,
        species_id: species,
        life: life,
        table: table,
        killer_cid: killer,
        mob_pos: pos,
        contributors: contributors,
        present_players: s.loot_players,
        kill_now_ms: s.now
      }

      resolve_party(s, kill, s[:party_source])
    else
      s
    end
  end

  defp resolve_party(s, kill, nil), do: distribute_loot(s, kill, :none)

  defp resolve_party(s, kill, {source, server}) do
    cid = kill.killer_cid
    task = Task.Supervisor.async_nolink(s.delivery_sup, fn -> source.party_of(server, cid) end)
    timer = Process.send_after(self(), {:party_lookup_timeout, task.ref}, 100)
    lookup = %{task: task, frozen: kill, timer: timer}
    %{s | party_lookups: Map.put(s.party_lookups, task.ref, lookup)}
  end

  # 取消定时器不能撤回已投递的消息，只有首个取走记录的事件能结算。
  defp finish_party_lookup(s, ref, event) do
    case Map.pop(s.party_lookups, ref) do
      {nil, _} ->
        {:noreply, s}

      {lookup, remaining} ->
        result = close_lookup(lookup, event)
        {:noreply, distribute_loot(%{s | party_lookups: remaining}, lookup.frozen, result)}
    end
  end

  defp close_lookup(lookup, {:reply, result}) do
    Process.cancel_timer(lookup.timer)
    Process.demonitor(lookup.task.ref, [:flush])
    result
  end

  defp close_lookup(lookup, {:down, reason}) do
    Process.cancel_timer(lookup.timer)
    {:error, {:exit, reason}}
  end

  defp close_lookup(lookup, :timeout) do
    # shutdown 同时清除监视、退出通知及与超时竞争的迟到结果。
    Task.shutdown(lookup.task, :brutal_kill)
    {:error, :timeout}
  end

  defp distribute_loot(s, kill, party) do
    %{loot_key: key, table: table, mob_id: id, species_id: species, life: life} = kill
    cids = eligible(s, kill, party)
    shares = Loot.split_currency(Loot.roll_currency(table, key), cids, key)
    rare = Loot.roll_rare_items(table, key)
    base = %{scene_id: s.scene_id, mob_id: id, species_id: species}

    for cid <- cids do
      common = Loot.roll_common_materials(table, {s.scene_id, s.runtime_epoch, id, life, cid})

      materials =
        if cids == [cid] do
          Enum.reduce(rare, common, &Map.put(&2, &1.material_id, &1.units))
        else
          common
        end

      if shares[cid] > 0 or map_size(materials) > 0 do
        deliver(
          s,
          Map.merge(base, %{
            loot_key: "#{key}:p:#{cid}",
            cid: cid,
            currency: shares[cid],
            materials: materials
          })
        )
      end
    end

    if length(cids) > 1 do
      Enum.reduce(Enum.with_index(rare), s, fn {item, i}, acc ->
        session =
          base
          |> Map.merge(item)
          |> Map.merge(%{
            roll_id: "#{key}:r:#{i}",
            eligible_cids: cids,
            created_at_ms: kill.kill_now_ms
          })

        case LootRoll.open(acc.active_rolls, session, s.roll_timeout_ms) do
          {:ok, active} ->
            log(acc, :mob_loot_roll_opened, id, active[session.roll_id])
            next = %{acc | active_rolls: active}

            # 异步查询可能跨过短窗口的截止拍，过期物品不能再接收手动票。
            if active[session.roll_id].expires_at_ms <= s.now, do: expire_rolls(next), else: next

          {:error, reason} ->
            Logger.error(
              Jason.encode!(Map.merge(session, %{event: :mob_loot_roll_failed, reason: reason}))
            )

            acc
        end
      end)
    else
      s
    end
  end

  defp eligible(_, kill, :none), do: [kill.killer_cid]

  defp eligible(_, kill, {:ok, party}) do
    members =
      for %{cid: cid} <- party.members,
          feet = kill.present_players[cid],
          Geometry.distance(feet, kill.mob_pos) <= 40.0 or cid in kill.contributors,
          do: cid

    Enum.sort(Enum.uniq([kill.killer_cid | members]))
  end

  defp eligible(s, kill, {:error, reason}) do
    Logger.warning(
      Jason.encode!(%{
        event: :mob_loot_party_unavailable,
        scene_id: s.scene_id,
        loot_key: kill.loot_key,
        cid: kill.killer_cid,
        reason: inspect(reason)
      })
    )

    [kill.killer_cid]
  end

  defp expire_rolls(s) do
    {active, results} = LootRoll.tick(s.active_rolls, s.now)
    Enum.reduce(results, %{s | active_rolls: active}, &settle_roll/2)
  end

  defp settle_roll(result, s) do
    log(s, :mob_loot_roll_settled, result.mob_id, result)

    if result.winner_cid do
      deliver(s, %{
        scene_id: s.scene_id,
        mob_id: result.mob_id,
        species_id: result.species_id,
        loot_key: result.roll_id,
        roll_id: result.roll_id,
        cid: result.winner_cid,
        currency: 0,
        materials: %{result.material_id => result.units}
      })
    end

    %{s | recent_roll_results: [result | Enum.take(s.recent_roll_results, 31)]}
  end

  defp deliver(s, receipt) do
    owner = self()
    %{delivery_sup: sup, world_api: api, world_ref: ref, economy_grant_fn: grant} = s

    case Task.Supervisor.start_child(sup, fn ->
           result = settle_loot(sup, api, ref, grant, receipt)
           send(owner, {:mob_loot_settled, result})
         end) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        send(owner, {:mob_loot_settled, failed(receipt, {:task_start, reason})})
    end
  end

  defp failed(r, reason) do
    event = if r[:roll_id], do: :mob_loot_roll_failed, else: :mob_loot_failed
    Map.merge(r, %{event: event, reason: inspect(reason)})
  end

  # 两本账独立提交。超时可能已经写入，保留原键和每侧结果，绝不自动重发。
  defp settle_loot(sup, api, ref, grant, r) do
    materials =
      if map_size(r.materials) > 0 do
        post(sup, fn ->
          {world, server} = authority(api, ref)
          world.material_supply(server, r.cid, r.loot_key, r.materials)
        end)
      end

    currency =
      if r.currency > 0 do
        meta = %{
          source: "mob_loot",
          scene_id: r.scene_id,
          species_id: to_string(r.species_id),
          mob_id: r.mob_id
        }

        post(sup, fn -> grant.(r.loot_key, {:character, r.cid}, r.currency, meta) end)
      end

    results = %{materials: materials, currency: currency}
    errors = for {asset, {:error, reason}} <- results, into: %{}, do: {asset, reason}

    if map_size(errors) == 0 do
      Map.put(r, :event, :mob_loot_granted)
    else
      failed(r, errors)
    end
  end

  # 账本等待只发生在交付任务内。
  defp post(sup, write) do
    task = Task.Supervisor.async_nolink(sup, write)

    case Task.yield(task, @call_timeout) do
      {:ok, {:ok, _}} ->
        :ok

      {:ok, {:error, _} = error} ->
        error

      {:ok, other} ->
        {:error, {:invalid_reply, other}}

      {:exit, reason} ->
        {:error, {:exit, reason}}

      nil ->
        Task.shutdown(task, :brutal_kill)
        {:error, :timeout}
    end
  end

  defp authority(api, ref), do: {api, ref}

  defp economy_grant(api, ref) do
    fn key, account, amount, meta ->
      try do
        {_, world} = authority(api, ref)
        host = node(VoxelRegion.World.authority_ref(world))
        :erpc.call(host, DataService.Economy, :grant, [key, account, amount, meta], @call_timeout)
      catch
        :exit, reason -> {:error, {:economy_exit, reason}}
        :error, reason -> {:error, {:economy_error, reason}}
      end
    end
  end

  defp finish_delivery(s, {_, seq} = action, result) do
    case Map.pop(s.deliveries, action) do
      {nil, _} ->
        s

      {pending, rest} ->
        Process.demonitor(pending.monitor_ref, [:flush])

        facts = %{
          action_seq: seq,
          target: Tuple.to_list(pending.target_key),
          release_ms: pending.release_ms
        }

        settled(%{s | deliveries: rest}, pending, facts, result)
    end
  end

  defp settled(s, p, facts, {:hit, receipt}) do
    hit =
      case receipt do
        %{body: body, target_id: target} -> %{target_id: target, life: body.life}
        %{q_j: heat, target: target} -> %{target_id: target.id, heat_j: heat}
      end

    {field, current?} = Field.confirm_hit(s.field, p.mob_id, p.target_key, p.release_ms)

    log(
      s,
      :mob_attack_hit,
      p.mob_id,
      Map.merge(facts, Map.put(hit, :stale_contact, not current?))
    )

    %{s | field: field}
  end

  defp settled(s, p, facts, result) do
    {event, reason} =
      case result do
        {:miss, reason} -> {:mob_attack_missed, reason}
        {:rejected, reason} -> {:mob_attack_rejected, reason}
        :timeout_unknown -> {:mob_attack_timeout_unknown, :timeout_unknown}
        :deferred_transfer -> {:mob_attack_deferred_transfer, :deferred_transfer}
        :target_unavailable -> {:mob_attack_target_unavailable, :target_unavailable}
        {:delivery_exit, reason} -> {:mob_attack_delivery_exit, reason}
      end

    log(
      s,
      event,
      p.mob_id,
      Map.put(facts, :reason, if(is_atom(reason), do: reason, else: inspect(reason)))
    )

    s
  end

  defp broadcast_cue(s, {:mob_action_cue, id, life, seq, key, phase, duration}) do
    Replication.broadcast_action_cue(s.replication, %MmoContracts.Movement.ActionCue{
      identity: nil,
      server_tick: s.tick,
      entity_id: entity_id(s, id),
      entity_epoch: s.runtime_epoch,
      life_generation: life,
      cue_seq: seq,
      action_id: key,
      phase: phase,
      duration_ms: duration
    })
  end

  defp territory_label(id) when is_binary(id), do: id
  defp territory_label(id), do: inspect(id)

  defp log_event(s, {:mob_spawn_skipped, id, reason}) do
    Logger.warning(
      Jason.encode!(%{
        event: :mob_spawn_skipped,
        scene_id: s.scene_id,
        server_tick: s.tick,
        territory_id: territory_label(id),
        reason: inspect(reason)
      })
    )
  end

  defp log_event(s, event) do
    case event do
      {:mob_attack_cancelled, id, seq, reason} ->
        log(s, :mob_attack_cancelled, id, %{action_seq: seq, reason: reason})

      {:mob_state_changed, id, from, to, reason} ->
        log(s, :mob_state, id, %{from: from, to: to, reason: reason})

      {:mob_evade_aborted, id, {:world_error, detail}} ->
        log(s, :mob_evade_aborted, id, %{reason: :world_error, detail: inspect(detail)})

      {:mob_evade_aborted, id, reason} ->
        log(s, :mob_evade_aborted, id, %{reason: reason})

      {:mob_spawn, id} ->
        m = s.field.mobs[id]

        log(s, :mob_spawn, id, %{
          species: m.species_id,
          pos: Tuple.to_list(m.pos),
          territory_id: territory_label(m.territory_id)
        })

      {:mob_retired, id, _} ->
        log(s, :mob_retired, id, %{})

      {:mob_died, id, life, cause} ->
        log(s, :mob_died, id, %{life_generation: life, cause: cause})

      {:call_for_help_accepted, caller, id, _} ->
        log(s, :mob_assist, id, %{caller_id: caller})

      {:mob_target_changed, id, from, to, reason} ->
        log(s, :mob_target_changed, id, %{
          from: from && Tuple.to_list(from),
          to: to && Tuple.to_list(to),
          reason: reason
        })
    end
  end

  defp log(s, event, id, data) do
    Logger.info(fn ->
      Jason.encode!(
        Map.merge(data, %{
          event: event,
          scene_id: s.scene_id,
          scene_epoch: s.scene_epoch,
          runtime_epoch: s.runtime_epoch,
          mob_id: id,
          entity_id: entity_id(s, id),
          server_tick: s.tick
        })
      )
    end)
  end
end
