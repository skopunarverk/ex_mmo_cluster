defmodule VoxelRegion.Vehicle.Simulator do
  @moduledoc """
  全局系统功能：载具 60 Hz 连续运动学（纯差动偏航力矩 `τ_yaw = Σ(-r_z · F_x)` + 动态质心偏移配平 +
  本地坐标系乘员附着与跳船速度合成）。

  设计亮点：
  - 转向不再使用拍脑袋的固定转向角速度，而是由 `Propulsion` 解出的双侧推进器真实力矩 `env.yaw_torque_nm`
    除以偏航转动惯量 `I_yaw` 驱动（外加极弱尾翼气动稳定阻尼），单侧开关断开时自然不对称偏航；
  - 乘员在甲板上行走时，实时修改本地坐标 `(lx, ly, lz)` 并反馈质心偏移 `com_shift_m` 微调船体俯仰/侧倾；
  - 乘员离船（`:free_world`）时精确合成世界速度 `v_world = v_veh + ω × r + v_local` 进入自由抛物线运动。
  """

  alias MmoContracts.Vehicle.{ControlInput, Passenger, PowerEnvelope, Spec, State}
  alias MmoContracts.VoxelMaterialCatalog
  alias VoxelRegion.Vehicle.Propulsion

  @fixed_hz 60
  @dt 1.0 / @fixed_hz
  @emergence_stride 30
  @max_speed_mps 22.0

  @cd_forward 0.16
  @cd_lateral 0.55
  @cd_vertical 0.85
  @air_density 1.204

  # 飞空艇偏航转动惯量（kg·m²，近似长 16 m、质量 1450 kg 的细长体）与气动偏航阻尼
  @yaw_inertia_kg_m2 12_500.0
  @yaw_damping 1.15
  @max_yaw_rate 0.65

  @pitch_stiffness 4.2
  @pitch_damping 2.8
  @roll_stiffness 4.6
  @roll_damping 2.6

  @deck_walk_speed_mps 2.4

  defstruct [
    :spec,
    :propulsion,
    :state,
    :sim_tick,
    :ground_y_m
  ]

  @type t :: %__MODULE__{}

  def fixed_hz, do: @fixed_hz
  def emergence_stride, do: @emergence_stride

  @doc "初始化一艘载有船长（舵位）与司炉员（炉旁）的飞空艇仿真实例。"
  @spec new(Spec.t(), keyword()) :: t()
  def new(%Spec{} = spec, opts \\ []) do
    {ox, oy, oz} = Keyword.get(opts, :origin, {0.0, 2.0, 0.0})
    ground_y = Keyword.get(opts, :ground_y_m, oy) * 1.0
    ambient_k = Keyword.get(opts, :ambient_temp_k, 293.15) * 1.0
    yaw = Keyword.get(opts, :yaw_rad, 0.0) * 1.0
    server_us = Keyword.get(opts, :server_us, 0)

    passengers =
      Keyword.get_lazy(opts, :passengers, fn ->
        default_crew(spec)
      end)

    prop = Propulsion.new(spec, ambient_k)
    controls = %ControlInput{}
    {prop, env} = Propulsion.step(prop, controls, %{ambient_temp_k: ambient_k, passengers: passengers})

    pos = {ox * 1.0, max(oy * 1.0, ground_y), oz * 1.0}

    state = %State{
      spec_id: spec.id,
      sim_tick: 0,
      server_us: server_us,
      pos: pos,
      vel: {0.0, 0.0, 0.0},
      yaw_rad: yaw,
      pitch_rad: 0.0,
      roll_rad: 0.0,
      grounded: oy <= ground_y + 0.05,
      ground_y_m: ground_y,
      passengers: sync_passengers_world(passengers, pos, {0.0, 0.0, 0.0}, yaw, 0.0, 0.0, 0.0),
      envelope: env,
      controls: controls,
      ledger: prop.ledger
    }

    %__MODULE__{
      spec: spec,
      propulsion: prop,
      state: state,
      sim_tick: 0,
      ground_y_m: ground_y
    }
  end

  @doc "默认两位乘员：船长（舵位，75 kg）与司炉员（炉膛旁，70 kg）。"
  @spec default_crew(Spec.t()) :: [Passenger.t()]
  def default_crew(%Spec{} = spec) do
    [
      %Passenger{
        id: "captain",
        name: "船长",
        role: :captain,
        mass_kg: 75.0,
        mode: :piloting,
        local_pos: spec.helm_pos,
        local_yaw_rad: 0.0
      },
      %Passenger{
        id: "stoker",
        name: "司炉员",
        role: :stoker,
        mass_kg: 70.0,
        mode: :walking_deck,
        local_pos: {0.3, spec.deck_floor_y, -0.45},
        local_yaw_rad: :math.pi() * 0.5
      }
    ]
  end

  @doc "推进一个 60 Hz 固定运动拍；每满 30 拍自动推进 2 Hz 涌现动力层。"
  @spec step(t(), ControlInput.t(), map()) :: t()
  def step(%__MODULE__{} = sim, %ControlInput{} = raw_controls, env \\ %{}) do
    controls = ControlInput.normalize(raw_controls)
    next_tick = sim.sim_tick + 1
    ground_y = Map.get(env, :ground_y_m, sim.ground_y_m) * 1.0
    server_us = Map.get(env, :server_us, sim.state.server_us + 16_667)

    {next_prop, next_envelope} =
      if rem(next_tick, @emergence_stride) == 0 do
        {vx, vy, vz} = sim.state.vel
        {wx, wy, wz} = Map.get(env, :wind_vec_mps, {0.0, 0.0, 0.0})
        airspeed = :math.sqrt((vx - wx) ** 2 + (vy - wy) ** 2 + (vz - wz) ** 2)

        Propulsion.step(
          sim.propulsion,
          controls,
          env |> Map.put(:airspeed_mps, airspeed) |> Map.put(:passengers, sim.state.passengers)
        )
      else
        {sim.propulsion, sim.state.envelope}
      end

    next_state =
      step_kinematics(sim.spec, sim.state, next_envelope, controls, ground_y, next_tick, server_us)
      |> Map.put(:ledger, next_prop.ledger)

    %{
      sim
      | propulsion: next_prop,
        state: next_state,
        sim_tick: next_tick,
        ground_y_m: ground_y
    }
  end

  def step_many(sim, 0, _controls, _env), do: sim

  def step_many(sim, n, controls, env) when is_integer(n) and n > 0 do
    Enum.reduce(1..n, sim, fn _, acc -> step(acc, controls, env) end)
  end

  @doc "纯 60 Hz 连续位姿、差动偏航力矩积分与乘员本地坐标系步进。"
  @spec step_kinematics(
          Spec.t(),
          State.t(),
          PowerEnvelope.t(),
          ControlInput.t(),
          float(),
          non_neg_integer(),
          non_neg_integer()
        ) :: State.t()
  def step_kinematics(
        %Spec{} = spec,
        %State{} = st,
        %PowerEnvelope{} = env,
        %ControlInput{} = controls,
        ground_y,
        next_tick,
        server_us
      ) do
    mass = max(env.mass_kg, 1.0)
    {px, py, pz} = st.pos
    {vx, vy, vz} = st.vel
    {wx, wy, wz} = env.wind_vec_mps

    cos_y = :math.cos(st.yaw_rad)
    sin_y = :math.sin(st.yaw_rad)
    fwd = {cos_y, 0.0, sin_y}
    right = {-sin_y, 0.0, cos_y}

    rel_x = vx - wx
    rel_y = vy - wy
    rel_z = vz - wz

    v_fwd_air = rel_x * elem(fwd, 0) + rel_z * elem(fwd, 2)
    v_lat_air = rel_x * elem(right, 0) + rel_z * elem(right, 2)
    v_vert_air = rel_y

    f_drag_fwd = -0.5 * @air_density * @cd_forward * spec.frontal_area_m2 * v_fwd_air * abs(v_fwd_air) - 18.0 * v_fwd_air
    f_drag_lat = -0.5 * @air_density * @cd_lateral * spec.lateral_area_m2 * v_lat_air * abs(v_lat_air) - 42.0 * v_lat_air
    f_drag_vert = -0.5 * @air_density * @cd_vertical * spec.vertical_area_m2 * v_vert_air * abs(v_vert_air) - 35.0 * v_vert_air

    {f_ground_x, f_ground_z} =
      if st.grounded do
        {-mass * 1.8 * vx, -mass * 1.8 * vz}
      else
        {0.0, 0.0}
      end

    f_fwd_total = env.actual_thrust_n + f_drag_fwd
    f_lat_total = f_drag_lat

    # 紧急放气急坠（[V]）：泄放气囊顶阀并压低俯仰，在安全高度以上产生真实抛物线失重/微负G
    venting_dive? = controls.emergency_vent and not st.grounded and py > ground_y + 14.0
    eff_drag_vert = if venting_dive?, do: f_drag_vert * 0.22, else: f_drag_vert
    f_vent_dive = if venting_dive?, do: -mass * 15.0, else: 0.0

    fx = f_fwd_total * elem(fwd, 0) + f_lat_total * elem(right, 0) + f_ground_x
    fz = f_fwd_total * elem(fwd, 2) + f_lat_total * elem(right, 2) + f_ground_z
    fy = env.buoyancy_n - env.weight_n + eff_drag_vert + f_vent_dive

    ax = fx / mass
    ay = fy / mass
    az = fz / mass

    nvx = vx + ax * @dt
    nvy = vy + ay * @dt
    nvz = vz + az * @dt

    horiz_speed = :math.sqrt(nvx * nvx + nvz * nvz)

    {nvx, nvz} =
      if horiz_speed > @max_speed_mps do
        scale = @max_speed_mps / horiz_speed
        {nvx * scale, nvz * scale}
      else
        {nvx, nvz}
      end

    min_vy = if venting_dive?, do: -24.0, else: -9.5
    nvy = clamp(nvy, min_vy, 7.5)

    npx = px + nvx * @dt
    raw_py = py + nvy * @dt
    npz = pz + nvz * @dt

    {npy, nvy, grounded} =
      if raw_py <= ground_y do
        {ground_y, max(nvy, 0.0), true}
      else
        {raw_py, nvy, false}
      end

    # 100% 涌现差动偏航动力学：由双侧推进器真实力矩 τ_yaw = Σ(-r_z · F_x) 驱动！
    # （尾翼只提供微小气动定直阻尼，着地时增加地面转向阻尼）
    ground_yaw_damp = if grounded, do: 3.5, else: 0.0
    yaw_accel = env.yaw_torque_nm / @yaw_inertia_kg_m2 - (@yaw_damping + ground_yaw_damp) * st.yaw_rate
    nyaw_rate = clamp(st.yaw_rate + yaw_accel * @dt, -@max_yaw_rate, @max_yaw_rate)
    nyaw = wrap_angle(st.yaw_rad + nyaw_rate * @dt)

    # 连续有界 Pitch / Roll（融合爬升、加速度、转弯向心力、侧风阵风以及乘员走动带来的质心偏移！）
    a_fwd = ax * elem(fwd, 0) + az * elem(fwd, 2)
    v_fwd = nvx * elem(fwd, 0) + nvz * elem(fwd, 2)
    {com_dx, _com_dy, com_dz} = env.com_shift_m

    t_s = next_tick * @dt
    gust_wave = env.wind_gust_mps * (0.6 * :math.sin(t_s * 1.7) + 0.4 * :math.sin(t_s * 3.1 + 0.8))

    target_pitch =
      if grounded do
        0.0
      else
        # 质心前移 (com_dx > 0) 使船头略微下沉 (-pitch)；紧急放气急坠时压低机头强化俯冲感
        com_pitch_trim = -0.35 * com_dx
        vent_pitch_trim = if venting_dive?, do: -0.28, else: 0.0
        clamp(0.065 * nvy + 0.055 * a_fwd + com_pitch_trim + vent_pitch_trim + 0.014 * gust_wave, -spec.max_pitch_rad, spec.max_pitch_rad)
      end

    target_roll =
      if grounded do
        0.0
      else
        centripetal = v_fwd * nyaw_rate
        crosswind_roll = -0.018 * v_lat_air + 0.022 * gust_wave
        # 质心右移 (com_dz > 0) 使右舷略微下倾 (+roll)
        com_roll_trim = 0.45 * com_dz
        clamp(0.090 * centripetal + crosswind_roll + com_roll_trim, -spec.max_roll_rad, spec.max_roll_rad)
      end

    pitch_accel = @pitch_stiffness * (target_pitch - st.pitch_rad) - @pitch_damping * st.pitch_rate
    npitch_rate = st.pitch_rate + pitch_accel * @dt
    npitch = clamp(st.pitch_rad + npitch_rate * @dt, -spec.max_pitch_rad, spec.max_pitch_rad)

    roll_accel = @roll_stiffness * (target_roll - st.roll_rad) - @roll_damping * st.roll_rate
    nroll_rate = st.roll_rate + roll_accel * @dt
    nroll = clamp(st.roll_rad + nroll_rate * @dt, -spec.max_roll_rad, spec.max_roll_rad)

    # 双侧独立螺旋桨积分（左右电流各自驱动各自转速）
    rpm_to_rad_s = 2.0 * :math.pi() / 60.0
    nport_angle = wrap_angle(st.port_prop_angle_rad + env.port_rpm * rpm_to_rad_s * @dt)
    nstbd_angle = wrap_angle(st.starboard_prop_angle_rad + env.starboard_rpm * rpm_to_rad_s * @dt)

    # 步进全体乘员（4 级等效表观重力反馈：反倾直立 + 坡度阻力 + 库仑静摩擦滑移与栏杆阻挡 + 负G/跳船离船）
    # 使用刚体真实实现的运动学加速度 dv/dt（避免着地或限速夹紧时注入虚假惯性加速度）
    ship_accel = {(nvx - vx) / @dt, (nvy - vy) / @dt, (nvz - vz) / @dt}

    next_passengers =
      step_passengers(
        st.passengers,
        spec,
        controls,
        {npx, npy, npz},
        {nvx, nvy, nvz},
        ship_accel,
        nyaw,
        npitch,
        nroll,
        nyaw_rate,
        ground_y,
        t_s
      )

    %State{
      st
      | sim_tick: next_tick,
        server_us: server_us,
        pos: {npx, npy, npz},
        vel: {nvx, nvy, nvz},
        yaw_rad: nyaw,
        pitch_rad: npitch,
        roll_rad: nroll,
        yaw_rate: nyaw_rate,
        pitch_rate: npitch_rate,
        roll_rate: nroll_rate,
        grounded: grounded,
        ground_y_m: ground_y,
        propeller_angle_rad: (nport_angle + nstbd_angle) * 0.5,
        port_prop_angle_rad: nport_angle,
        starboard_prop_angle_rad: nstbd_angle,
        passengers: next_passengers,
        envelope: env,
        controls: controls
    }
  end

  # ---------------------------------------------------------------------------
  # 乘员 4 级等效表观重力反馈：反倾直立 + 坡度行走阻力 + 库仑摩擦滑移/栏杆拦截 + 负G/跳船离船
  # ---------------------------------------------------------------------------

  defp deck_friction_mu(material_id) do
    case VoxelMaterialCatalog.surface_class(material_id) do
      0 -> 0.6
      class_id -> VoxelMaterialCatalog.surface_response(class_id).friction_mu
    end
  end

  defp step_passengers(passengers, spec, controls, ship_pos, ship_vel, ship_accel, yaw, pitch, roll, yaw_rate, ground_y, t_s) do
    deck_mu = deck_friction_mu(controls.deck_material_id)

    Enum.map(passengers, fn %Passenger{} = pax ->
      case pax.role do
        :captain ->
          step_captain(pax, spec, controls, deck_mu, ship_pos, ship_vel, ship_accel, yaw, pitch, roll, yaw_rate, ground_y)

        :stoker ->
          # 司炉员也受完全相同的真实表观重力与甲板摩擦约束（不稳姿，结冰甲板下会真实打滑撞栏杆！）
          {lx, _ly, _lz} = pax.local_pos
          target_x = 0.2 + 0.75 * :math.sin(t_s * 0.45)
          want_fwd = clamp((target_x - lx) * 1.4, -0.45, 0.45)

          step_on_deck_passenger(
            pax,
            spec,
            deck_mu,
            :walking_deck,
            want_fwd,
            0.0,
            false,
            ship_pos,
            ship_vel,
            ship_accel,
            yaw,
            pitch,
            roll,
            yaw_rate,
            ground_y
          )

        _ ->
          {wp, wv} = local_to_world_pos_vel(pax.local_pos, {0.0, 0.0, 0.0}, ship_pos, ship_vel, yaw, pitch, roll, yaw_rate)
          %{pax | world_pos: wp, world_vel: wv}
      end
    end)
  end

  defp step_captain(pax, spec, controls, deck_mu, ship_pos, ship_vel, ship_accel, yaw, pitch, roll, yaw_rate, ground_y) do
    cond do
      # 重新登船回到舵位
      controls.captain_mode == :piloting and pax.mode == :free_world ->
        local_p = spec.helm_pos
        {wp, wv} = local_to_world_pos_vel(local_p, {0.0, 0.0, 0.0}, ship_pos, ship_vel, yaw, pitch, roll, yaw_rate)

        %{
          pax
          | mode: :piloting,
            local_pos: local_p,
            local_vel: {0.0, 0.0},
            local_vel_y: 0.0,
            local_yaw_rad: 0.0,
            walk_speed_mps: 0.0,
            bracing: false,
            sliding: false,
            railing_arrested: false,
            railing_grab: false,
            zero_g_floating: false,
            slip_timer_s: 0.0,
            deck_mu: deck_mu,
            world_pos: wp,
            world_vel: wv,
            grounded: true
        }

      # 主动跳船脱离：合成世界速度 v_world = v_ship + ω × r + v_local + 起跳速度
      (controls.jump_off or controls.captain_mode == :free_world) and pax.mode != :free_world ->
        {vlx, vlz} = pax.local_vel

        {wp, {wvx, wvy, wvz}} =
          local_to_world_pos_vel(pax.local_pos, {vlx, 4.2, vlz + 1.8}, ship_pos, ship_vel, yaw, pitch, roll, yaw_rate)

        %{
          pax
          | mode: :free_world,
            world_pos: wp,
            world_vel: {wvx, wvy, wvz},
            walk_speed_mps: 0.0,
            local_vel_y: 0.0,
            sliding: false,
            railing_arrested: false,
            railing_grab: false,
            zero_g_floating: false,
            slip_timer_s: 0.0,
            upright_pitch_rad: 0.0,
            upright_roll_rad: 0.0,
            grounded: false
        }

      # 已在主世界自由落体（保留轻微空中微调 Air Control，方便调整落点）
      pax.mode == :free_world ->
        step_free_world(pax, controls, yaw, ground_y)

      # 在船上（驾驶位握舵 或 甲板步行，统一走 4 级表观重力物理）
      controls.captain_mode == :walking_deck ->
        step_on_deck_passenger(
          pax,
          spec,
          deck_mu,
          :walking_deck,
          controls.walk_forward,
          controls.walk_right,
          controls.bracing,
          ship_pos,
          ship_vel,
          ship_accel,
          yaw,
          pitch,
          roll,
          yaw_rate,
          ground_y
        )

      true ->
        # 回到舵位并握紧舵轮（握舵自带高附着抓力，除非负G失重否则不被甩离舵位）
        {hx, _hy, hz} = spec.helm_pos
        {lx, _ly, lz} = pax.local_pos
        dx = hx - lx
        dz = hz - lz
        dist = :math.sqrt(dx * dx + dz * dz)

        {want_f, want_r, at_helm?} =
          if dist > 0.10 do
            {dx / dist, dz / dist, false}
          else
            {0.0, 0.0, true}
          end

        next =
          step_on_deck_passenger(
            pax,
            spec,
            deck_mu,
            if(at_helm?, do: :piloting, else: :walking_deck),
            want_f,
            want_r,
            at_helm? or controls.bracing,
            ship_pos,
            ship_vel,
            ship_accel,
            yaw,
            pitch,
            roll,
            yaw_rate,
            ground_y
          )

        if at_helm? and next.mode != :free_world do
          %{next | mode: :piloting, local_pos: spec.helm_pos, local_yaw_rad: 0.0, walk_speed_mps: 0.0}
        else
          %{next | mode: if(next.mode == :free_world, do: :free_world, else: :piloting)}
        end
    end
  end

  defp step_free_world(pax, controls, ship_yaw, ground_y) do
    {wx, wy, wz} = pax.world_pos
    {vx, vy, vz} = pax.world_vel

    # 真正腾空时仍给予轻微空中微调（Air Control），不剥夺全部操控权
    cy = :math.cos(ship_yaw)
    sy = :math.sin(ship_yaw)
    air_a = 2.8
    ax_air = (controls.walk_forward * cy - controls.walk_right * sy) * air_a
    az_air = (controls.walk_forward * sy + controls.walk_right * cy) * air_a

    nvx = vx + ax_air * @dt
    nvy = vy - Propulsion.gravity() * @dt
    nvz = vz + az_air * @dt
    nwx = wx + nvx * @dt
    raw_wy = wy + nvy * @dt
    nwz = wz + nvz * @dt

    if raw_wy <= ground_y do
      %{pax | world_pos: {nwx, ground_y, nwz}, world_vel: {nvx * 0.7, 0.0, nvz * 0.7}, grounded: true}
    else
      %{pax | world_pos: {nwx, raw_wy, nwz}, world_vel: {nvx, nvy, nvz}, grounded: false}
    end
  end

  # 统一的 4 级甲板表观重力物理步进（含两段式正交失重：舱内本地失重漂浮 + 抓栏杆拉回 + 强负G抛离）
  defp step_on_deck_passenger(
         pax,
         spec,
         deck_mu,
         mode,
         want_fwd,
         want_right,
         bracing?,
         ship_pos,
         ship_vel,
         {ax, ay, az},
         yaw,
         pitch,
         roll,
         yaw_rate,
         _ground_y
       ) do
    {{min_x, min_z}, {max_x, max_z}} = spec.deck_bounds
    floor_y = spec.deck_floor_y
    {lx, ly, lz} = pax.local_pos
    {vlx, vlz} = pax.local_vel
    vly = pax.local_vel_y

    # 1. 计算等效表观重力 g_eff = g - a_ship - ω × (ω × r) 并变换至载具本地甲板系
    {rx_w, _ry_w, rz_w} = local_vec_to_world({lx, 0.0, lz}, yaw, pitch, roll)
    centrifugal_x = yaw_rate * yaw_rate * rx_w
    centrifugal_z = yaw_rate * yaw_rate * rz_w

    g_eff_world = {-ax + centrifugal_x, -Propulsion.gravity() - ay, -az + centrifugal_z}
    {gx_l, gy_l, gz_l} = world_vec_to_local(g_eff_world, yaw, pitch, roll)

    g_perp = -gy_l
    apparent_g_perp = g_perp / Propulsion.gravity()
    g_par_mag = :math.sqrt(gx_l * gx_l + gz_l * gz_l)
    apparent_tilt_deg = :math.atan2(g_par_mag, max(abs(g_perp), 0.05)) * 180.0 / :math.pi()

    # 级别 1：视觉反倾直立姿态（角色脊柱对准 -g_eff_local，打破“磁力鞋焊死斜甲板”感！）
    up_x = -gx_l
    up_y = max(-gy_l, 0.5)
    up_z = -gz_l
    target_up_pitch = clamp(-:math.atan2(up_x, up_y), -0.46, 0.46)
    target_up_roll = clamp(:math.atan2(up_z, up_y), -0.46, 0.46)
    up_pitch = pax.upright_pitch_rad + (target_up_pitch - pax.upright_pitch_rad) * min(1.0, 10.0 * @dt)
    up_roll = pax.upright_roll_rad + (target_up_roll - pax.upright_roll_rad) * min(1.0, 10.0 * @dt)

    # 自动扶栏判据：已扶住栏杆且仍在栏杆 0.16m 范围内，或贴近栏杆主动稳姿时持续握持扶手
    near_railing? =
      lx <= min_x + 0.16 or lx >= max_x - 0.16 or lz <= min_z + 0.16 or lz >= max_z - 0.16

    holding_rail? = (pax.railing_grab and near_railing?) or (bracing? and near_railing?)
    anchored? = mode == :piloting or bracing? or holding_rail?

    # 有效摩擦抓力：复用目录 friction_mu + 握舵/稳姿（brace）/扶栏（railing_grab）增益
    mu_eff =
      cond do
        mode == :piloting -> deck_mu + 0.90
        holding_rail? -> deck_mu + 0.78
        bracing? -> deck_mu + 0.65
        true -> deck_mu
      end

    input_len = :math.sqrt(want_fwd * want_fwd + want_right * want_right)
    {in_x, in_z} = if input_len > 1.0, do: {want_fwd / input_len, want_right / input_len}, else: {want_fwd, want_right}

    # 两段式失重判据：
    # - 阶段 A（舱内本地失重漂浮）：g_perp <= 0.45 m/s²（≤ 0.045 G）且未锚定时双脚离地漂浮，支持 WASD 微推与靠近栏杆按 Shift 拉回；
    # - 阶段 B（强负 G 抛离）：持续强负 G（g_perp < -2.4）将未锚定角色抬高越过栏杆/顶篷高度（floor_y + 2.35m）时才脱离进入 :free_world！
    currently_floating? = pax.zero_g_floating or ly > floor_y + 0.03
    lift_off_now? = not currently_floating? and g_perp <= 0.45 and not anchored?

    if currently_floating? or lift_off_now? do
      pulling_down? = (bracing? or holding_rail?) and near_railing? and ly <= floor_y + 1.50

      nvly0 =
        cond do
          lift_off_now? -> max(0.85, -g_perp * 0.45)
          pulling_down? -> -2.8
          true -> clamp(vly + (gy_l - 0.45 * vly) * @dt, -6.0, 2.8)
        end

      raw_ly = ly + nvly0 * @dt

      if raw_ly > floor_y + 2.35 and g_perp < -2.4 and not anchored? and not pulling_down? do
        {wp, wv} = local_to_world_pos_vel({lx, raw_ly, lz}, {vlx, max(nvly0, 1.0), vlz}, ship_pos, ship_vel, yaw, pitch, roll, yaw_rate)

        %{
          pax
          | mode: :free_world,
            world_pos: wp,
            world_vel: wv,
            local_vel_y: 0.0,
            sliding: false,
            railing_arrested: false,
            railing_grab: false,
            zero_g_floating: false,
            slip_timer_s: 0.0,
            bracing: false,
            apparent_tilt_deg: apparent_tilt_deg,
            apparent_g_perp: apparent_g_perp,
            upright_pitch_rad: 0.0,
            upright_roll_rad: 0.0,
            deck_mu: deck_mu,
            grounded: false
        }
      else
        nvlx = clamp(vlx + (in_x * 1.9 + gx_l * 0.18 - 0.55 * vlx) * @dt, -2.2, 2.2)
        nvlz = clamp(vlz + (in_z * 1.9 + gz_l * 0.18 - 0.55 * vlz) * @dt, -2.2, 2.2)
        raw_x = clamp(lx + nvlx * @dt, min_x, max_x)
        raw_z = clamp(lz + nvlz * @dt, min_z, max_z)
        {nlx, nlz} = avoid_furnace({lx, lz}, {raw_x, raw_z})

        max_cabin_y = floor_y + 1.35
        {nly, final_vly, still_floating?, landed_grab?} =
          cond do
            raw_ly <= floor_y ->
              {floor_y, 0.0, false, pulling_down?}

            raw_ly > max_cabin_y ->
              {max_cabin_y, min(nvly0, 0.0), true, false}

            true ->
              {raw_ly, nvly0, true, false}
          end

        actual_vx = (nlx - lx) / @dt
        actual_vz = (nlz - lz) / @dt
        move_speed = :math.sqrt(actual_vx * actual_vx + actual_vz * actual_vz)
        facing = if input_len > 0.15, do: :math.atan2(in_z, in_x), else: pax.local_yaw_rad
        local_p = {nlx, nly, nlz}
        {wp, wv} = local_to_world_pos_vel(local_p, {actual_vx, final_vly, actual_vz}, ship_pos, ship_vel, yaw, pitch, roll, yaw_rate)

        %{
          pax
          | mode: mode,
            local_pos: local_p,
            local_vel: {nvlx, nvlz},
            local_vel_y: final_vly,
            local_yaw_rad: facing,
            walk_speed_mps: move_speed,
            bracing: bracing?,
            sliding: false,
            railing_arrested: false,
            railing_grab: landed_grab?,
            zero_g_floating: still_floating?,
            slip_timer_s: 0.0,
            apparent_tilt_deg: apparent_tilt_deg,
            apparent_g_perp: apparent_g_perp,
            upright_pitch_rad: up_pitch,
            upright_roll_rad: up_roll,
            deck_mu: deck_mu,
            world_pos: wp,
            world_vel: wv,
            grounded: not still_floating?
        }
      end
    else
      max_static_accel = mu_eff * max(g_perp, 0.0)
      exceeds_friction? = g_par_mag > max_static_accel + 0.05

      grace_window_s = 0.28

      next_slip_timer =
        cond do
          not exceeds_friction? or holding_rail? -> max(0.0, pax.slip_timer_s - 2.5 * @dt)
          pax.sliding -> grace_window_s
          true -> min(grace_window_s, pax.slip_timer_s + @dt)
        end

      active_slide? = exceeds_friction? and not holding_rail? and next_slip_timer >= grace_window_s - 1.0e-5

      {nvlx, nvlz, sliding?} =
        if active_slide? do
          dir_x = gx_l / max(g_par_mag, 1.0e-6)
          dir_z = gz_l / max(g_par_mag, 1.0e-6)
          perp_x = -dir_z
          perp_z = dir_x

          v_down = vlx * dir_x + vlz * dir_z
          v_cross = vlx * perp_x + vlz * perp_z

          in_down = in_x * dir_x + in_z * dir_z
          in_cross = in_x * perp_x + in_z * perp_z

          net_slide_a = max(g_par_mag - max_static_accel, 0.0)

          input_down_a =
            if in_down >= 0.0 do
              in_down * 2.4
            else
              in_down * (2.6 + 2.0 * mu_eff)
            end

          a_down = net_slide_a + input_down_a - 0.35 * v_down
          nv_down = clamp(v_down + a_down * @dt, -1.2, 5.2)

          target_v_cross = in_cross * (@deck_walk_speed_mps * 0.85)
          nv_cross = v_cross + (target_v_cross - v_cross) * min(1.0, 5.2 * @dt)

          vx1 = nv_down * dir_x + nv_cross * perp_x
          vz1 = nv_down * dir_z + nv_cross * perp_z
          {vx1, vz1, true}
        else
          base_speed =
            cond do
              bracing? -> @deck_walk_speed_mps * 0.40
              holding_rail? -> @deck_walk_speed_mps * 0.65
              true -> @deck_walk_speed_mps
            end

          slope_factor =
            if input_len > 0.05 do
              dot_slope = (in_x * gx_l + in_z * gz_l) / max(input_len, 1.0e-6)
              clamp(1.0 + 0.14 * dot_slope, 0.38, 1.45)
            else
              1.0
            end

          target_vx = in_x * base_speed * slope_factor
          target_vz = in_z * base_speed * slope_factor
          grip_rate = clamp(5.0 + 18.0 * mu_eff, 5.0, 20.0)
          vx1 = vlx + (target_vx - vlx) * min(1.0, grip_rate * @dt)
          vz1 = vlz + (target_vz - vlz) * min(1.0, grip_rate * @dt)
          still_sliding? = :math.sqrt(vx1 * vx1 + vz1 * vz1) > 0.55 and input_len < 0.05 and not holding_rail? and not bracing?
          {vx1, vz1, still_sliding?}
        end

      raw_x = lx + nvlx * @dt
      raw_z = lz + nvlz * @dt
      clamped_x = clamp(raw_x, min_x, max_x)
      clamped_z = clamp(raw_z, min_z, max_z)
      hit_railing? = raw_x < min_x or raw_x > max_x or raw_z < min_z or raw_z > max_z

      {nlx, nlz} = avoid_furnace({lx, lz}, {clamped_x, clamped_z})
      actual_vx = (nlx - lx) / @dt
      actual_vz = (nlz - lz) / @dt

      next_near_rail? =
        nlx <= min_x + 0.16 or nlx >= max_x - 0.16 or nlz <= min_z + 0.16 or nlz >= max_z - 0.16

      caught_rail? = hit_railing? and sliding?
      next_railing_grab = caught_rail? or (pax.railing_grab and next_near_rail?)

      {final_vlx, final_vlz, final_sliding, final_slip_timer} =
        if caught_rail? do
          {0.0, 0.0, false, 0.0}
        else
          fx = if abs(clamped_x - raw_x) > 1.0e-5, do: 0.0, else: nvlx
          fz = if abs(clamped_z - raw_z) > 1.0e-5, do: 0.0, else: nvlz
          {fx, fz, sliding? and not next_railing_grab, next_slip_timer}
        end

      move_speed = :math.sqrt(actual_vx * actual_vx + actual_vz * actual_vz)

      facing =
        cond do
          input_len > 0.15 -> :math.atan2(in_z, in_x)
          move_speed > 0.20 and not final_sliding -> :math.atan2(actual_vz, actual_vx)
          true -> pax.local_yaw_rad
        end

      local_p = {nlx, floor_y, nlz}
      {wp, wv} = local_to_world_pos_vel(local_p, {actual_vx, 0.0, actual_vz}, ship_pos, ship_vel, yaw, pitch, roll, yaw_rate)

      %{
        pax
        | mode: mode,
          local_pos: local_p,
          local_vel: {final_vlx, final_vlz},
          local_vel_y: 0.0,
          local_yaw_rad: facing,
          walk_speed_mps: move_speed,
          bracing: bracing?,
          sliding: final_sliding,
          railing_arrested: caught_rail? or (pax.railing_arrested and next_railing_grab and move_speed < 0.15),
          railing_grab: next_railing_grab,
          zero_g_floating: false,
          slip_timer_s: final_slip_timer,
          apparent_tilt_deg: apparent_tilt_deg,
          apparent_g_perp: apparent_g_perp,
          upright_pitch_rad: up_pitch,
          upright_roll_rad: up_roll,
          deck_mu: deck_mu,
          world_pos: wp,
          world_vel: wv,
          grounded: true
      }
    end
  end

  # 避开中央煤炉实体（占据 x ∈ [-1..2], z ∈ [0..1]，居中在 z = 0.5）
  defp avoid_furnace({old_x, old_z}, {nx, nz}) do
    if nx > -1.25 and nx < 2.25 and nz > -0.20 and nz < 1.20 do
      if old_z <= -0.20 or old_z >= 1.20 do
        {nx, old_z}
      else
        # 沿右舷/左舷平滑绕开煤炉，避免单 tick 瞬移
        step_z = if nz >= 0.5, do: min(old_z + 0.08, 1.28), else: max(old_z - 0.08, -0.28)
        {old_x, step_z}
      end
    else
      {nx, nz}
    end
  end

  defp sync_passengers_world(passengers, pos, vel, yaw, pitch, roll, yaw_rate) do
    Enum.map(passengers, fn pax ->
      {wp, wv} = local_to_world_pos_vel(pax.local_pos, {0.0, 0.0, 0.0}, pos, vel, yaw, pitch, roll, yaw_rate)
      %{pax | world_pos: wp, world_vel: wv}
    end)
  end

  # 旋转矩阵 Local(lx,ly,lz) → World(x,y,z)（Roll 符号与 UE FRotator 严格对齐：+Roll 右舷下沉）
  defp local_vec_to_world({lx, ly, lz}, yaw, pitch, roll) do
    cr = :math.cos(roll)
    sr = :math.sin(roll)
    cp = :math.cos(pitch)
    sp = :math.sin(pitch)
    cy = :math.cos(yaw)
    sy = :math.sin(yaw)

    y1 = ly * cr - lz * sr
    z1 = ly * sr + lz * cr
    x1 = lx

    x2 = x1 * cp - y1 * sp
    y2 = x1 * sp + y1 * cp
    z2 = z1

    {x2 * cy - z2 * sy, y2, x2 * sy + z2 * cy}
  end

  # 精确正交逆变换 World(wx,wy,wz) → Local(lx,ly,lz)
  defp world_vec_to_local({wx, wy, wz}, yaw, pitch, roll) do
    cr = :math.cos(roll)
    sr = :math.sin(roll)
    cp = :math.cos(pitch)
    sp = :math.sin(pitch)
    cy = :math.cos(yaw)
    sy = :math.sin(yaw)

    x2 = wx * cy + wz * sy
    y2 = wy
    z2 = -wx * sy + wz * cy

    x1 = x2 * cp + y2 * sp
    y1 = -x2 * sp + y2 * cp
    z1 = z2

    {x1, y1 * cr + z1 * sr, -y1 * sr + z1 * cr}
  end

  defp local_to_world_pos_vel(local_pos, {vlx, vly, vlz}, {px, py, pz}, {vx, vy, vz}, yaw, pitch, roll, yaw_rate) do
    {rx, ry, rz} = local_vec_to_world(local_pos, yaw, pitch, roll)
    cy = :math.cos(yaw)
    sy = :math.sin(yaw)
    vwx = vx + vlx * cy - vlz * sy - yaw_rate * rz
    vwy = vy + vly
    vwz = vz + vlx * sy + vlz * cy + yaw_rate * rx
    {{px + rx, py + ry, pz + rz}, {vwx, vwy, vwz}}
  end

  defp clamp(v, lo, hi), do: max(lo, min(hi, v))

  defp wrap_angle(rad) do
    two_pi = 2.0 * :math.pi()
    r = :math.fmod(rad + :math.pi(), two_pi)
    r = if r < 0.0, do: r + two_pi, else: r
    r - :math.pi()
  end
end
