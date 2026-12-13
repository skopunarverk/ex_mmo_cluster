defmodule VoxelRegion.Vehicle.DemoServer do
  @moduledoc """
  方案 A 多载具实时演示桥：
  - 优先无锁读取 `VoxelRegion.Weather.sample_at/3`（若全服天气 ETS 未启动则回退为可配置风场）；
  - 驱动热机 2 Hz、电艇与运动学 60 Hz + 乘员甲板本地附着与行走；
  - 通过轻量级本地 HTTP/JSON（默认 `127.0.0.1:18190`）向 UE 5.8 客户端同步规格、位姿与全体乘员状态。
  """

  use GenServer
  require Logger

  alias MmoContracts.Vehicle.{ControlInput, Passenger, Spec, State, Thruster}
  alias VoxelRegion.Vehicle.{ControlRouter, Grid, Simulator}

  @default_port 18_190
  @tick_ms 16

  defstruct [
    :sim,
    :control_router,
    :controls,
    :ambient_temp_k,
    :wind_speed_mps,
    :wind_dir_deg,
    :wind_gust_mps,
    :demo_mode,
    :demo_elapsed_s,
    :listen_socket,
    :port,
    :acceptor_pid
  ]

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "取得本实例实际监听的本地 HTTP 端口，支持由系统分配端口。"
  def port(server), do: GenServer.call(server, :port)

  def get_spec(server \\ __MODULE__), do: GenServer.call(server, :get_spec)
  def get_state(server \\ __MODULE__), do: GenServer.call(server, :get_state)

  def update_control(server \\ __MODULE__, params) when is_map(params),
    do: GenServer.call(server, {:control, params})

  @impl true
  def init(opts) do
    vehicle_id = Keyword.get(opts, :vehicle_id, "qinglan_airship_v2")
    {:ok, %Spec{} = spec} = Grid.by_id(vehicle_id)
    origin = Keyword.get(opts, :origin, {0.0, 2.0, 0.0})
    ground_y = Keyword.get(opts, :ground_y_m, 2.0)
    ambient_k = Keyword.get(opts, :ambient_temp_k, 293.15)
    port = Keyword.get(opts, :port, @default_port)
    auto_demo = Keyword.get(opts, :auto_demo, false)

    sim = Simulator.new(spec, origin: origin, ground_y_m: ground_y, ambient_temp_k: ambient_k)

    {:ok, listen_socket} =
      :gen_tcp.listen(port, [
        :binary,
        packet: :http_bin,
        active: false,
        reuseaddr: true,
        ip: {127, 0, 0, 1}
      ])

    {:ok, actual_port} = :inet.port(listen_socket)
    self_pid = self()
    acceptor_pid = spawn_link(fn -> accept_loop(listen_socket, self_pid) end)

    Process.send_after(self(), :sim_tick, @tick_ms)

    Logger.info(
      "airship_demo_started port=#{actual_port} spec=#{spec.id} cells=#{length(spec.cells)} " <>
        "mass_kg=#{Float.round(spec.total_mass_kg, 1)} thrusters=#{length(spec.thrusters)}"
    )

    {:ok,
     %__MODULE__{
       sim: sim,
       control_router: ControlRouter.new(spec, sim.state.passengers),
       controls: %ControlInput{},
       ambient_temp_k: ambient_k,
       wind_speed_mps: Keyword.get(opts, :wind_speed_mps, 3.2),
       wind_dir_deg: Keyword.get(opts, :wind_dir_deg, 55.0),
       wind_gust_mps: Keyword.get(opts, :wind_gust_mps, 1.4),
       demo_mode: if(auto_demo, do: :showcase, else: :manual),
       demo_elapsed_s: 0.0,
       listen_socket: listen_socket,
       port: actual_port,
       acceptor_pid: acceptor_pid
     }}
  end

  @impl true
  def terminate(_reason, state) do
    if state.listen_socket, do: :gen_tcp.close(state.listen_socket)
    :ok
  end

  @impl true
  def handle_call(:port, _from, state), do: {:reply, state.port, state}
  def handle_call(:get_spec, _from, state), do: {:reply, encode_spec(state.sim.spec), state}
  def handle_call(:get_state, _from, state), do: {:reply, encode_state(state), state}

  def handle_call({:control, params}, _from, state) do
    state = apply_control_params(state, params)
    {:reply, encode_state(state), state}
  end

  @impl true
  def handle_info(:sim_tick, state) do
    Process.send_after(self(), :sim_tick, @tick_ms)

    {controls, demo_elapsed} =
      case state.demo_mode do
        :showcase ->
          t = state.demo_elapsed_s + 1.0 / 60.0
          {showcase_controls(state.sim, t), t}

        :manual ->
          {state.controls, state.demo_elapsed_s}
      end

    {ambient_k, wind_vec, wind_gust} = sample_environment(state)

    env = %{
      ambient_temp_k: ambient_k,
      wind_vec_mps: wind_vec,
      wind_gust_mps: wind_gust,
      ground_y_m: state.sim.ground_y_m,
      server_us: System.monotonic_time(:microsecond)
    }

    next_sim = Simulator.step(state.sim, controls, env)
    router = ControlRouter.sync_passengers(state.control_router, next_sim.state.passengers)
    next = %{state | sim: next_sim, demo_elapsed_s: demo_elapsed, control_router: router}

    # 展示脚本可以在船长步行时操作整船，逐拍记录实际输入，不能把离席复位当成脚本输入。
    case state.demo_mode do
      :showcase ->
        {:noreply, sync_legacy(next, controls)}

      :manual ->
        base =
          if controls.jump_off,
            do: %{controls | jump_off: false, captain_mode: :free_world},
            else: controls

        {:noreply, project(next, router, base)}
    end
  end

  # 优先尝试无锁采样全服 VoxelRegion.Weather ETS；独立演示未起天气进程时平滑回退到可配置风场
  defp sample_environment(state) do
    case VoxelRegion.Weather.sample_at(
           VoxelRegion.Weather.default_ets_table(),
           state.sim.state.pos
         ) do
      {:ok, sample} ->
        temp_k = Map.get(sample, :air_temperature_c, 20.0) + 273.15
        ws = Map.get(sample, :wind_speed_mps, state.wind_speed_mps) * 1.0
        wd = Map.get(sample, :wind_direction_deg, state.wind_dir_deg) * 1.0
        gust = Map.get(sample, :wind_gust_intensity, 0.2) * max(ws, 1.0)
        rad = wd * :math.pi() / 180.0
        {temp_k, {ws * :math.cos(rad), 0.0, ws * :math.sin(rad)}, gust}

      :unavailable ->
        rad = state.wind_dir_deg * :math.pi() / 180.0

        wind_vec =
          {state.wind_speed_mps * :math.cos(rad), 0.0, state.wind_speed_mps * :math.sin(rad)}

        {state.ambient_temp_k, wind_vec, state.wind_gust_mps}
    end
  end

  @doc "按当前权威位姿与演示时间生成普通驾驶输入，支持离线按拍复演。"
  def showcase_controls(%Simulator{spec: %{kind: :mass_repulsor}, state: st}, t) do
    cycle = :math.fmod(t, 36.0)
    {x, _, _} = st.pos
    {vx, _, _} = st.vel

    # 以剩余制动距离控制双侧电推，抵抗风漂。全程只发开关和油门，不回填位置。
    target =
      cond do
        cycle < 11.0 -> 0.0
        cycle < 19.0 -> 32.0
        cycle < 24.0 -> -25.0
        true -> 0.0
      end

    error = target - x
    braking = if error > 0, do: 9.0, else: 8.0
    desired = min(:math.sqrt(2 * braking * abs(error)), abs(error) * 3.0)
    throttle = max(-0.5, min(1.0, (if(error > 0, do: desired, else: -desired) - vx) * 0.36))

    %ControlInput{
      burner_lit: true,
      burner_open: 1.0,
      repulsor_damping_on: cycle >= 6.0,
      repulsor_q_scale: if(cycle >= 27 and cycle < 32, do: -0.6, else: 1.0),
      switch_closed: true,
      throttle: throttle
    }
  end

  def showcase_controls(%Simulator{spec: %{kind: kind}}, t), do: script(kind, t)

  defp script(:quad_rotor, t) do
    cycle = :math.fmod(t, 30.0)
    c = %ControlInput{burner_lit: true, burner_open: 0.92, switch_closed: true, throttle: 0.65}

    cond do
      cycle < 4.0 ->
        c

      cycle < 7.6 ->
        %{c | burner_open: 0.68, yaw_input: if(cycle < 6.5, do: 0.9, else: -0.9)}

      # 收舵爬升后断电，跨过抛物线顶点时乘员随艇共同自由落体。
      cycle < 9.0 ->
        %{c | burner_open: 0.92}

      cycle < 10.6 ->
        %{
          c
          | emergency_vent: true,
            captain_mode: :walking_deck,
            bracing: false,
            throttle: 0.0
        }

      cycle < 13.0 ->
        %{c | captain_mode: :walking_deck, walk_right: 0.3}

      cycle < 19.0 ->
        %{
          c
          | burner_open: 0.66,
            yaw_input: 0.7,
            captain_mode: :walking_deck,
            deck_material_id: 20
        }

      cycle < 26.0 ->
        %{c | burner_open: 0.55, throttle: 0.2}

      true ->
        %{c | burner_open: 0.48, throttle: 0.0}
    end
  end

  defp script(:ground_vehicle, t) do
    # 赤铁蒸汽履带战车（燃煤蒸汽发电充能 + 双履带差动，28 秒循环）：
    # 0..4s   点亮前置燃煤锅炉（升温发电），原地零半径坦克掉头（左履带前进 + 右履带反转！）
    # 4..10s  双履带全速冲过起伏丘陵测试场，蒸汽发电机实时向蓄能电容充能！
    # 10..11.2s [V] 冲坡飞跃弹射（短暂腾空失重，车厢后部乘员浮起再落地！）
    # 11.2..16s 急转弯侧倾 + 冰面货厢可控滑行抓栏杆
    # 16..22s  单侧履带断电差动急弯
    # 22..28s  回位减速停稳
    cycle = :math.fmod(t, 28.0)

    cond do
      cycle < 4.0 ->
        # 原地零半径坦克掉头！（throttle=0, yaw_input=1.0 → 左履带正转 + 右履带反转）
        %ControlInput{
          burner_lit: true,
          burner_open: 1.0,
          port_switch_closed: true,
          starboard_switch_closed: true,
          throttle: 0.0,
          yaw_input: 1.0,
          captain_mode: :piloting,
          deck_material_id: 49,
          emergency_vent: false
        }

      cycle < 10.0 ->
        # 全速冲过起伏丘陵，双人站在敞开货厢里随地形悬挂俯仰反倾直立！
        %ControlInput{
          burner_lit: true,
          burner_open: 0.95,
          port_switch_closed: true,
          starboard_switch_closed: true,
          throttle: 0.95,
          yaw_input: if(cycle < 7.0, do: 0.30, else: -0.35),
          captain_mode: :walking_deck,
          walk_forward: 0.20,
          walk_right: 0.15,
          bracing: false,
          deck_material_id: 49,
          emergency_vent: false
        }

      cycle < 10.4 ->
        # [V] 冲坡飞跃弹射！战车短暂腾空 0G，货厢乘员浮起！
        %ControlInput{
          burner_lit: true,
          burner_open: 0.95,
          port_switch_closed: true,
          starboard_switch_closed: true,
          throttle: 0.95,
          yaw_input: 0.0,
          captain_mode: :walking_deck,
          bracing: false,
          deck_material_id: 49,
          emergency_vent: true
        }

      cycle < 16.5 ->
        %ControlInput{
          burner_lit: true,
          burner_open: 0.85,
          port_switch_closed: true,
          starboard_switch_closed: true,
          throttle: 0.85,
          yaw_input: 0.72,
          captain_mode: :walking_deck,
          walk_right: -0.40,
          bracing: false,
          deck_material_id: if(cycle > 13.0, do: 20, else: 49),
          emergency_vent: false
        }

      cycle < 22.0 ->
        %ControlInput{
          burner_lit: true,
          burner_open: 0.80,
          port_switch_closed: true,
          starboard_switch_closed: false,
          throttle: 0.80,
          yaw_input: 0.0,
          captain_mode: :piloting,
          deck_material_id: 49,
          emergency_vent: false
        }

      true ->
        %ControlInput{
          burner_lit: false,
          burner_open: 0.0,
          port_switch_closed: false,
          starboard_switch_closed: false,
          throttle: 0.0,
          yaw_input: 0.0,
          captain_mode: :piloting,
          deck_material_id: 49,
          emergency_vent: false
        }
    end
  end

  defp script(_airship, t) do
    cycle = :math.fmod(t, 45.0)

    cond do
      cycle < 12.5 ->
        %ControlInput{
          burner_lit: true,
          burner_open: 1.0,
          port_switch_closed: true,
          starboard_switch_closed: true,
          throttle: 0.55,
          yaw_input: 0.25,
          captain_mode: :piloting,
          deck_material_id: 49,
          emergency_vent: false
        }

      cycle < 14.5 ->
        %ControlInput{
          burner_lit: true,
          burner_open: 0.90,
          port_switch_closed: true,
          starboard_switch_closed: true,
          throttle: 0.60,
          yaw_input: 0.20,
          captain_mode: :walking_deck,
          walk_forward: -0.45,
          walk_right: 0.65,
          bracing: false,
          deck_material_id: 49,
          emergency_vent: false
        }

      cycle < 15.6 ->
        # 紧急放气急坠阶段 1：船长按住稳姿贴在甲板，未稳姿司炉员立刻双脚离地飘起！
        %ControlInput{
          burner_lit: true,
          burner_open: 0.60,
          port_switch_closed: true,
          starboard_switch_closed: true,
          throttle: 0.55,
          yaw_input: 0.0,
          captain_mode: :walking_deck,
          walk_forward: 0.0,
          walk_right: 0.0,
          bracing: true,
          deck_material_id: 49,
          emergency_vent: true
        }

      cycle < 17.3 ->
        # 紧急放气急坠阶段 2（仍处负 G 段）：船长松开稳姿 → 双人同框在船舱内慢动作失重漂浮！
        %ControlInput{
          burner_lit: true,
          burner_open: 0.60,
          port_switch_closed: true,
          starboard_switch_closed: true,
          throttle: 0.55,
          yaw_input: 0.0,
          captain_mode: :walking_deck,
          walk_forward: 0.10,
          walk_right: -0.25,
          bracing: false,
          deck_material_id: 49,
          emergency_vent: true
        }

      cycle < 21.5 ->
        # 关闭放气阀拉平拉起（+1.5 G）→ 失重飘浮的两人平滑落回甲板重新站稳！
        %ControlInput{
          burner_lit: true,
          burner_open: 0.95,
          port_switch_closed: true,
          starboard_switch_closed: true,
          throttle: 0.65,
          yaw_input: 0.25,
          captain_mode: :walking_deck,
          walk_forward: 0.0,
          walk_right: 0.0,
          bracing: false,
          deck_material_id: 49,
          emergency_vent: false
        }

      cycle < 27.5 ->
        # 冰面接地可控滑行 + 自动扶栏稳住
        %ControlInput{
          burner_lit: true,
          burner_open: 0.64,
          port_switch_closed: true,
          starboard_switch_closed: true,
          throttle: 0.72,
          yaw_input: 0.25,
          captain_mode: :walking_deck,
          walk_forward: -0.20,
          walk_right: -0.55,
          bracing: false,
          deck_material_id: 20,
          emergency_vent: false
        }

      cycle < 33.0 ->
        %ControlInput{
          burner_lit: true,
          burner_open: 0.64,
          port_switch_closed: true,
          starboard_switch_closed: true,
          throttle: 0.70,
          yaw_input: 0.35,
          captain_mode: :walking_deck,
          walk_forward: 0.85,
          walk_right: 0.45,
          bracing: false,
          deck_material_id: 20,
          emergency_vent: false
        }

      true ->
        %ControlInput{
          burner_lit: false,
          burner_open: 0.0,
          port_switch_closed: false,
          starboard_switch_closed: false,
          throttle: 0.0,
          yaw_input: 0.0,
          captain_mode: :piloting,
          deck_material_id: 49,
          emergency_vent: false
        }
    end
  end

  defp apply_control_params(state, params) do
    action = Map.get(params, "action") || Map.get(params, :action)

    case action do
      a when a in ["claim_station", "release_station", "helm_intent", "set_channel"] ->
        apply_universal(state, decode_command(a, params))

      "select_vehicle" ->
        vid =
          Map.get(params, "vehicle_id") || Map.get(params, :vehicle_id) || "qinglan_airship_v2"

        case Grid.by_id(vid) do
          {:ok, %Spec{} = spec} ->
            mode =
              if fetch_opt(params, "demo_mode", nil) == "manual", do: :manual, else: :showcase

            restart_demo(state, spec, mode)

          {:error, _} ->
            state
        end

      "reset" ->
        restart_demo(state, state.sim.spec, :manual)

      "showcase" ->
        restart_demo(state, state.sim.spec, :showcase)

      _ ->
        c = state.controls
        # 若请求同时显式给 switch_closed 且未给左右独立开关，则两侧联动
        has_port = has_opt?(params, "port_switch_closed")
        has_stbd = has_opt?(params, "starboard_switch_closed")
        has_both = has_opt?(params, "switch_closed")

        port_sw =
          cond do
            has_port -> fetch_opt(params, "port_switch_closed", c.port_switch_closed)
            has_both -> fetch_opt(params, "switch_closed", c.port_switch_closed)
            true -> c.port_switch_closed
          end

        stbd_sw =
          cond do
            has_stbd -> fetch_opt(params, "starboard_switch_closed", c.starboard_switch_closed)
            has_both -> fetch_opt(params, "switch_closed", c.starboard_switch_closed)
            true -> c.starboard_switch_closed
          end

        next_controls =
          ControlInput.normalize(%ControlInput{
            burner_lit: fetch_opt(params, "burner_lit", c.burner_lit),
            burner_open: fetch_opt(params, "burner_open", c.burner_open),
            repulsor_q_scale: fetch_opt(params, "repulsor_q_scale", c.repulsor_q_scale),
            repulsor_radius_m: legacy_radius(params, c.repulsor_radius_m),
            repulsor_damping_on: fetch_opt(params, "repulsor_damping_on", c.repulsor_damping_on),
            port_switch_closed: port_sw,
            starboard_switch_closed: stbd_sw,
            throttle: fetch_opt(params, "throttle", c.throttle),
            yaw_input: fetch_opt(params, "yaw_input", c.yaw_input),
            captain_mode: fetch_opt(params, "captain_mode", c.captain_mode),
            walk_forward: fetch_opt(params, "walk_forward", c.walk_forward),
            walk_right: fetch_opt(params, "walk_right", c.walk_right),
            bracing: fetch_opt(params, "bracing", c.bracing),
            deck_material_id: fetch_opt(params, "deck_material_id", c.deck_material_id),
            emergency_vent: fetch_opt(params, "emergency_vent", c.emergency_vent),
            jump_off: fetch_opt(params, "jump_off", false)
          })

        %{
          state
          | demo_mode:
              case fetch_opt(params, "demo_mode", nil) do
                "showcase" -> :showcase
                "manual" -> :manual
                _ -> :manual
              end,
            wind_speed_mps: fetch_opt(params, "wind_speed_mps", state.wind_speed_mps) * 1.0,
            wind_dir_deg: fetch_opt(params, "wind_dir_deg", state.wind_dir_deg) * 1.0,
            wind_gust_mps: fetch_opt(params, "wind_gust_mps", state.wind_gust_mps) * 1.0
        }
        |> sync_legacy(next_controls)
    end
  end

  defp restart_demo(state, spec, mode) do
    sim =
      Simulator.new(spec,
        origin: {0.0, state.sim.ground_y_m, 0.0},
        ground_y_m: state.sim.ground_y_m,
        ambient_temp_k: state.ambient_temp_k
      )

    %{
      state
      | sim: sim,
        control_router: ControlRouter.new(spec, sim.state.passengers),
        controls: sim.state.controls,
        demo_mode: mode,
        demo_elapsed_s: 0.0
    }
  end

  # 旧面板显式提交半径仍沿用 10 米下限，其他字段的局部更新不修改通用面板的半径。
  defp legacy_radius(params, current) do
    if has_opt?(params, "repulsor_radius_m") do
      case fetch_opt(params, "repulsor_radius_m", current) do
        r when is_number(r) -> max(10.0, r)
        _ -> 10.0
      end
    else
      current
    end
  end

  defp decode_command(action, params) do
    actor = fetch_opt(params, "actor_id", nil)

    case action do
      "claim_station" ->
        {:claim_station, actor, fetch_opt(params, "station_id", nil)}

      "release_station" ->
        {:release_station, actor, fetch_opt(params, "station_id", nil)}

      "set_channel" ->
        {:set_channel, actor, fetch_opt(params, "channel_id", nil),
         fetch_opt(params, "value", nil)}

      "helm_intent" ->
        axes =
          for axis <- [:surge, :yaw, :heave, :cut],
              key = Atom.to_string(axis),
              has_opt?(params, key),
              into: %{},
              do: {axis, fetch_opt(params, key, nil)}

        {:helm_intent, actor, axes}
    end
  end

  defp apply_universal(state, cmd) do
    case ControlRouter.apply_command(
           state.control_router,
           state.sim.spec,
           state.sim.state.passengers,
           cmd
         ) do
      {:ok, router} ->
        next = station_transition(%{state | demo_mode: :manual}, cmd)
        project(next, router, next.controls)

      {:error, reason, router} ->
        Logger.warning("vehicle_control_rejected " <> Jason.encode!(router.last_event),
          action: router.last_event.action,
          reason: reason,
          vehicle_id: state.sim.spec.id
        )

        %{state | control_router: router}
    end
  end

  # 同一次串行裁决中同步驾驶姿态，下一运动拍只需按正常乘员状态推进。
  defp station_transition(state, {action, actor, _})
       when action in [:claim_station, :release_station] do
    mode = if action == :claim_station, do: :piloting, else: :walking_deck

    next =
      update_in(state.sim.state.passengers, fn passengers ->
        Enum.map(passengers, fn
          %{id: ^actor} = p -> %{p | mode: mode}
          p -> p
        end)
      end)

    if actor == "captain", do: put_in(next.controls.captain_mode, mode), else: next
  end

  defp station_transition(state, _), do: state

  defp sync_legacy(state, controls) do
    {:ok, router} =
      ControlRouter.apply_command(
        state.control_router,
        state.sim.spec,
        state.sim.state.passengers,
        {:sync_legacy_control, controls}
      )

    project(state, router, controls)
  end

  defp project(state, router, base) do
    %{
      state
      | control_router: router,
        controls: ControlRouter.to_control_input(router, state.sim.spec, base)
    }
  end

  defp has_opt?(map, key), do: Map.has_key?(map, key) or Map.has_key?(map, String.to_atom(key))

  defp fetch_opt(map, key, default) do
    cond do
      Map.has_key?(map, key) -> Map.get(map, key)
      Map.has_key?(map, String.to_atom(key)) -> Map.get(map, String.to_atom(key))
      true -> default
    end
  end

  # ---------------------------------------------------------------------------
  # JSON 序列化
  # ---------------------------------------------------------------------------

  defp encode_mounts(mounts) do
    for %{id: id, pos: pos} <- mounts, do: %{id: Atom.to_string(id), pos: Tuple.to_list(pos)}
  end

  defp encode_profile(profile) do
    positioned = fn item -> Map.put(Map.from_struct(item), :pos, Tuple.to_list(item.pos)) end

    %{
      stations: Enum.map(profile.stations, positioned),
      channels: Enum.map(profile.channels, positioned),
      allocations: Enum.map(profile.allocations, &Map.from_struct/1)
    }
  end

  defp encode_spec(%Spec{} = spec) do
    {{x0, y0, z0}, {x1, y1, z1}} = spec.bounds
    {cx, cy, cz} = spec.center_of_mass
    {bx, by, bz} = spec.burner_pos
    {tx, ty, tz} = spec.thruster_pos
    {hx, hy, hz} = spec.helm_pos

    %{
      id: spec.id,
      control_profile: encode_profile(spec.control_profile),
      name: spec.name,
      kind: Atom.to_string(spec.kind),
      powertrain_summary: spec.powertrain_summary,
      available_vehicles: Grid.catalog(),
      bounds_min: [x0, y0, z0],
      bounds_max: [x1, y1, z1],
      total_mass_kg: Float.round(spec.total_mass_kg, 2),
      center_of_mass: [Float.round(cx, 3), Float.round(cy, 3), Float.round(cz, 3)],
      envelope_volume_m3: Float.round(spec.envelope_volume_m3, 2),
      envelope_surface_m2: Float.round(spec.envelope_surface_m2, 2),
      frontal_area_m2: Float.round(spec.frontal_area_m2, 2),
      burner_pos: [Float.round(bx, 3), Float.round(by, 3), Float.round(bz, 3)],
      thruster_pos: [Float.round(tx, 3), Float.round(ty, 3), Float.round(tz, 3)],
      helm_pos: [Float.round(hx, 3), Float.round(hy, 3), Float.round(hz, 3)],
      thrusters:
        Enum.map(spec.thrusters, fn %Thruster{id: tid, pos: {px, py, pz}, lever_arm: {lx, ly, lz}} ->
          %{
            id: Atom.to_string(tid),
            pos: [Float.round(px, 3), Float.round(py, 3), Float.round(pz, 3)],
            lever_arm: [Float.round(lx, 3), Float.round(ly, 3), Float.round(lz, 3)]
          }
        end),
      fuel_cell_count: spec.fuel_cell_count,
      battery_cell_count: spec.battery_cell_count,
      anima_cell_count: spec.anima_cell_count,
      rotor_swept_area_m2: spec.rotor_swept_area_m2,
      rotors: encode_mounts(spec.rotors),
      repulsor_units: encode_mounts(spec.repulsor_units),
      collision_spheres:
        Enum.map(spec.collision_spheres, fn s ->
          {sx, sy, sz} = s.center

          %{
            center: [Float.round(sx, 2), Float.round(sy, 2), Float.round(sz, 2)],
            radius_m: Float.round(s.radius_m, 2),
            zone: Atom.to_string(s.zone)
          }
        end),
      cells:
        Enum.map(spec.cells, fn c ->
          {x, y, z} = c.pos
          %{x: x, y: y, z: z, material: c.material, role: Atom.to_string(c.role)}
        end)
    }
  end

  defp encode_state(%__MODULE__{sim: %{state: %State{} = st}} = srv) do
    env = st.envelope
    {px, py, pz} = st.pos
    {vx, vy, vz} = st.vel
    {wx, wy, wz} = env.wind_vec_mps
    {cdx, cdy, cdz} = env.com_shift_m
    speed = :math.sqrt(vx * vx + vy * vy + vz * vz)
    deg = 180.0 / :math.pi()

    %{
      spec_id: st.spec_id,
      channel_values: srv.control_router.channel_values,
      station_locks: srv.control_router.station_locks,
      last_control_event: srv.control_router.last_event,
      vehicle_kind: Atom.to_string(srv.sim.spec.kind),
      vehicle_name: srv.sim.spec.name,
      powertrain_summary: srv.sim.spec.powertrain_summary,
      sim_tick: st.sim_tick,
      emergence_tick: env.tick,
      demo_mode: Atom.to_string(srv.demo_mode),
      demo_elapsed_s: Float.round(srv.demo_elapsed_s, 2),
      pos: [Float.round(px, 4), Float.round(py, 4), Float.round(pz, 4)],
      vel: [Float.round(vx, 3), Float.round(vy, 3), Float.round(vz, 3)],
      speed_mps: Float.round(speed, 2),
      altitude_agl_m: Float.round(max(py - st.ground_y_m, 0.0), 2),
      yaw_deg: Float.round(st.yaw_rad * deg, 2),
      pitch_deg: Float.round(st.pitch_rad * deg, 2),
      roll_deg: Float.round(st.roll_rad * deg, 2),
      grounded: st.grounded,
      propeller_angle_deg: Float.round(st.propeller_angle_rad * deg, 1),
      propeller_rpm: Float.round(env.propeller_rpm, 1),
      port_rpm: Float.round(env.port_rpm, 1),
      starboard_rpm: Float.round(env.starboard_rpm, 1),
      mass_kg: Float.round(env.mass_kg, 1),
      passenger_mass_kg: Float.round(env.passenger_mass_kg, 1),
      com_shift_m: [Float.round(cdx, 3), Float.round(cdy, 3), Float.round(cdz, 3)],
      weight_n: Float.round(env.weight_n, 1),
      air_density_kg_m3: env.air_density_kg_m3,
      ground_effect_factor: env.ground_effect_factor,
      rotor_swept_area_m2: srv.sim.spec.rotor_swept_area_m2,
      repulsor_q_scale: srv.controls.repulsor_q_scale,
      repulsor_q: env.repulsor_q,
      repulsor_radius_m: srv.controls.repulsor_radius_m,
      repulsor_damping_on: srv.controls.repulsor_damping_on,
      substrate_kind: Atom.to_string(env.substrate_kind),
      substrate_density_kg_m3: env.substrate_density_kg_m3,
      repulsor_potential_j: env.repulsor_potential_j,
      attraction_reserve_j: env.attraction_reserve_j,
      damping_heat_w: env.damping_heat_w,
      anima_remaining_mj_total: env.anima_remaining_j / 1_000_000.0,
      anima_capacity_mj_total: env.anima_capacity_j / 1_000_000.0,
      anima_maintenance_kw: env.anima_maintenance_w / 1000.0,
      buoyancy_n: Float.round(env.buoyancy_n, 1),
      net_vertical_n: Float.round(env.buoyancy_n - env.weight_n, 1),
      actual_thrust_n: Float.round(env.actual_thrust_n, 1),
      port_thrust_n: Float.round(env.port_thrust_n, 1),
      starboard_thrust_n: Float.round(env.starboard_thrust_n, 1),
      yaw_torque_nm: Float.round(env.yaw_torque_nm, 1),
      max_thrust_n: Float.round(env.max_thrust_n, 1),
      ambient_temp_k: Float.round(env.ambient_temp_k, 2),
      envelope_temp_k: Float.round(env.envelope_temp_k, 2),
      delta_temp_k: Float.round(env.envelope_temp_k - env.ambient_temp_k, 2),
      burner_lit: env.burner_lit,
      burner_open: Float.round(srv.controls.burner_open, 2),
      burner_power_kw: Float.round(env.burner_power_w / 1000.0, 2),
      switch_closed: env.switch_closed,
      port_switch_closed: env.port_switch_closed,
      starboard_switch_closed: env.starboard_switch_closed,
      throttle: Float.round(srv.controls.throttle, 2),
      yaw_input: Float.round(srv.controls.yaw_input, 2),
      circuit_current_a: Float.round(env.circuit_current_a, 2),
      port_current_a: Float.round(env.port_current_a, 2),
      starboard_current_a: Float.round(env.starboard_current_a, 2),
      lift_current_a: Float.round(env.lift_current_a, 2),
      generator_power_kw: Float.round(env.generator_power_w / 1000.0, 2),
      circuit_voltage_v: Float.round(env.circuit_voltage_v, 2),
      electric_power_kw: Float.round(env.electric_power_w / 1000.0, 2),
      fuel_remaining_mj_total: Float.round(env.fuel_remaining_j / 1_000_000.0, 3),
      fuel_capacity_mj_total: Float.round(env.fuel_capacity_j / 1_000_000.0, 3),
      battery_remaining_mj_total: Float.round(env.battery_remaining_j / 1_000_000.0, 3),
      battery_capacity_mj_total: Float.round(env.battery_capacity_j / 1_000_000.0, 3),
      wind_vec_mps: [Float.round(wx, 2), Float.round(wy, 2), Float.round(wz, 2)],
      wind_speed_mps: Float.round(srv.wind_speed_mps, 2),
      wind_dir_deg: Float.round(srv.wind_dir_deg, 1),
      deck_material_id: srv.controls.deck_material_id,
      deck_surface: if(srv.controls.deck_material_id == 20, do: "ice", else: "wood"),
      emergency_vent: srv.controls.emergency_vent,
      passengers:
        Enum.map(st.passengers, fn %Passenger{} = p ->
          {lx, ly, lz} = p.local_pos
          {wpx, wpy, wpz} = p.world_pos

          %{
            id: p.id,
            name: p.name,
            role: Atom.to_string(p.role),
            mode: Atom.to_string(p.mode),
            mass_kg: Float.round(p.mass_kg, 1),
            local_pos: [Float.round(lx, 3), Float.round(ly, 3), Float.round(lz, 3)],
            local_yaw_deg: Float.round(p.local_yaw_rad * deg, 1),
            walk_speed_mps: Float.round(p.walk_speed_mps, 2),
            bracing: p.bracing,
            sliding: p.sliding,
            railing_arrested: p.railing_arrested,
            railing_grab: p.railing_grab,
            zero_g_floating: p.zero_g_floating,
            slip_timer_s: Float.round(p.slip_timer_s, 2),
            apparent_tilt_deg: Float.round(p.apparent_tilt_deg, 1),
            apparent_g_perp: Float.round(p.apparent_g_perp, 2),
            upright_pitch_deg: Float.round(p.upright_pitch_rad * deg, 2),
            upright_roll_deg: Float.round(p.upright_roll_rad * deg, 2),
            deck_mu: Float.round(p.deck_mu, 2),
            world_pos: [Float.round(wpx, 3), Float.round(wpy, 3), Float.round(wpz, 3)],
            grounded: p.grounded
          }
        end),
      ledger_mj: Map.from_struct(st.ledger)
    }
  end

  # ---------------------------------------------------------------------------
  # 零依赖轻量 HTTP/1.1 服务端
  # ---------------------------------------------------------------------------

  defp accept_loop(listen_socket, server_pid) do
    case :gen_tcp.accept(listen_socket) do
      {:ok, socket} ->
        spawn(fn -> handle_http(socket, server_pid) end)
        accept_loop(listen_socket, server_pid)

      {:error, :closed} ->
        :ok

      {:error, _other} ->
        accept_loop(listen_socket, server_pid)
    end
  end

  defp handle_http(socket, server_pid) do
    try do
      case :gen_tcp.recv(socket, 0, 5_000) do
        {:ok, {:http_request, method, {:abs_path, path}, _ver}} ->
          headers = read_headers(socket, %{})
          content_length = headers |> Map.get("content-length", "0") |> String.to_integer()
          :ok = :inet.setopts(socket, packet: :raw)
          body = if content_length > 0, do: read_exact(socket, content_length), else: ""

          {status, payload} = route_http(method, path, body, server_pid)
          send_http(socket, status, Jason.encode!(payload))

        _ ->
          :ok
      end
    rescue
      _ -> send_http(socket, 400, Jason.encode!(%{error: "bad_request"}))
    after
      :gen_tcp.close(socket)
    end
  end

  defp read_headers(socket, acc) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, :http_eoh} ->
        acc

      {:ok, {:http_header, _, key, _, value}} ->
        read_headers(
          socket,
          Map.put(acc, key |> to_string() |> String.downcase(), to_string(value))
        )

      _ ->
        acc
    end
  end

  defp read_exact(socket, n) do
    case :gen_tcp.recv(socket, n, 5_000) do
      {:ok, data} -> data
      _ -> ""
    end
  end

  defp route_http(:GET, "/airship/spec", _body, server_pid), do: {200, get_spec(server_pid)}
  defp route_http(:GET, "/airship/state", _body, server_pid), do: {200, get_state(server_pid)}
  defp route_http(:GET, "/health", _body, _server_pid), do: {200, %{ok: true}}

  defp route_http(:POST, "/airship/control", body, server_pid) do
    case Jason.decode(body) do
      {:ok, params} when is_map(params) -> {200, update_control(server_pid, params)}
      _ -> {400, %{error: "invalid_json"}}
    end
  end

  defp route_http(_, _, _, _), do: {404, %{error: "not_found"}}

  defp send_http(socket, status, json) do
    reason =
      case status do
        200 -> "OK"
        400 -> "Bad Request"
        404 -> "Not Found"
        _ -> "Error"
      end

    :gen_tcp.send(
      socket,
      "HTTP/1.1 #{status} #{reason}\r\n" <>
        "Content-Type: application/json; charset=utf-8\r\n" <>
        "Content-Length: #{byte_size(json)}\r\n" <>
        "Connection: close\r\n\r\n" <>
        json
    )
  end
end
