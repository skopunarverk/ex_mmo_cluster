defmodule MmoContracts.Vehicle do
  @moduledoc """
  全局系统功能：本地网格载具（飞空艇、四旋翼艇、质量排斥浮舟、陆地载具）的纯数据契约单一事实源（SSOT）。

  覆盖：
  - `Spec`：本地静态体素网格经信任边界一次编译后的物理包（含多推进器力臂、甲板可行走范围与碰撞代理球）；
  - `Passenger`：本地坐标系附着乘客（驾驶位 `:piloting`、飞行甲板自由行走 `:walking_deck`、跳船脱离 `:free_world`）；
  - `PowerEnvelope`：热机 2 Hz、魔导艇 60 Hz 产出的不可变动力/力矩包（并联直流电路电流、差动偏航力矩、含乘客动态质心偏移）；
  - `ControlInput`：驾驶与乘客步行输入；
  - `State`：60 Hz 连续位姿、有界姿态与全体乘客实时状态。
  """

  defmodule Cell do
    @moduledoc "载具本地坐标系（轴对齐整数格，+X 船头、+Y 向上、+Z 右舷）中的单个体素格。"
    @enforce_keys [:pos, :material, :role]
    defstruct [:pos, :material, :role, mass_kg: 0.0]

    @type role ::
            :hull
            | :keel
            | :railing
            | :ornament
            | :glass
            | :lantern
            | :furnace_wall
            | :fuel
            | :battery
            | :switch
            | :switch_port
            | :switch_starboard
            | :conductor
            | :thruster
            | :thruster_port
            | :thruster_starboard
            | :rotor_fl
            | :rotor_fr
            | :rotor_rl
            | :rotor_rr
            | :duct
            | :repulsor_fl
            | :repulsor_fr
            | :repulsor_rl
            | :repulsor_rr
            | :anima
            | :generator
            | :track_pod
            | :helm
            | :rigging
            | :envelope
            | :envelope_stripe
            | :fin

    @type t :: %__MODULE__{
            pos: {integer(), integer(), integer()},
            material: non_neg_integer(),
            role: role(),
            mass_kg: float()
          }
  end

  defmodule Thruster do
    @moduledoc "由本地网格编译出的推进器挂载点与相对空船质心的力臂（m）。"
    @enforce_keys [:id, :pos, :lever_arm]
    defstruct [:id, :pos, :lever_arm]

    @type t :: %__MODULE__{
            id: :port | :starboard | :center,
            pos: {float(), float(), float()},
            lever_arm: {float(), float(), float()}
          }
  end

  defmodule CollisionSphere do
    @moduledoc "由载具本地网格派生的局部碰撞代理球，供 60 Hz 运动层投影到主世界扫掠。"
    @enforce_keys [:center, :radius_m, :zone]
    defstruct [:center, :radius_m, :zone]

    @type t :: %__MODULE__{
            center: {float(), float(), float()},
            radius_m: float(),
            zone: atom()
          }
  end

  defmodule Passenger do
    @moduledoc "载具上的真实乘员（船长/司炉员/玩家）：附着时受等效表观重力、坡度阻力与库仑摩擦滑移约束，离船时合成世界速度切回主世界。"
    @enforce_keys [:id, :name, :role, :mass_kg, :mode, :local_pos]
    defstruct @enforce_keys ++
                [
                  local_yaw_rad: 0.0,
                  local_vel: {0.0, 0.0},
                  local_vel_y: 0.0,
                  walk_speed_mps: 0.0,
                  bracing: false,
                  sliding: false,
                  railing_arrested: false,
                  railing_grab: false,
                  zero_g_floating: false,
                  slip_timer_s: 0.0,
                  apparent_tilt_deg: 0.0,
                  apparent_g_perp: 1.0,
                  upright_pitch_rad: 0.0,
                  upright_roll_rad: 0.0,
                  deck_mu: 0.6,
                  world_pos: {0.0, 0.0, 0.0},
                  world_vel: {0.0, 0.0, 0.0},
                  grounded: true
                ]

    @type mode :: :piloting | :walking_deck | :free_world
    @type t :: %__MODULE__{}
  end

  defmodule ControlChannel do
    @moduledoc "本地物理控件。名称供界面显示，快捷键只作提示，身份和权限由服务端给出。"
    @enforce_keys [
      :id,
      :label,
      :domain,
      :type,
      :min,
      :max,
      :default,
      :pos,
      :access,
      :interact_radius_m,
      :key_hint
    ]
    defstruct @enforce_keys

    @type value :: boolean() | number()
    @type t :: %__MODULE__{
            id: atom(),
            label: String.t(),
            domain: :thermal | :electric | :anima | :repulsor | :deck | :safety,
            type: :toggle | :axis | :signed_axis | :momentary,
            min: value(),
            max: value(),
            default: value(),
            pos: {float(), float(), float()},
            access: :helm_or_direct | :direct_only | :helm_only,
            interact_radius_m: float(),
            key_hint: String.t() | nil
          }
  end

  defmodule ControlStation do
    @moduledoc "驾驶站的本地位置、占用半径和可用意图轴。"
    @enforce_keys [:id, :label, :kind, :pos, :interact_radius_m, :axes]
    defstruct @enforce_keys

    @type axis :: :surge | :yaw | :heave | :cut
    @type t :: %__MODULE__{
            id: atom(),
            label: String.t(),
            kind: :helm,
            pos: {float(), float(), float()},
            interact_radius_m: float(),
            axes: [axis()]
          }
  end

  defmodule ControlAllocation do
    @moduledoc "驾驶意图到执行通道的一行分配，模式区分手握量、保持量与瞬时动作。"
    @enforce_keys [:axis, :target_channel, :gain, :mode]
    defstruct @enforce_keys

    @type t :: %__MODULE__{
            axis: ControlStation.axis(),
            target_channel: atom(),
            gain: float(),
            mode: :held | :latched | :momentary
          }
  end

  defmodule ControlProfile do
    @moduledoc "装配时一次生成的驾驶席、物理控件与意图分配。"
    @enforce_keys [:stations, :channels, :allocations]
    defstruct @enforce_keys

    @type t :: %__MODULE__{
            stations: [ControlStation.t()],
            channels: [ControlChannel.t()],
            allocations: [ControlAllocation.t()]
          }
  end

  defmodule Spec do
    @moduledoc "载具本地网格经信任边界一次编译后的不可变静态物理包。"
    @enforce_keys [
      :id,
      :name,
      :kind,
      :bounds,
      :cells,
      :total_mass_kg,
      :center_of_mass,
      :envelope_volume_m3,
      :envelope_surface_m2,
      :frontal_area_m2,
      :lateral_area_m2,
      :vertical_area_m2,
      :collision_spheres,
      :burner_pos,
      :thruster_pos,
      :thrusters,
      :helm_pos,
      :deck_bounds,
      :deck_floor_y,
      :fuel_cell_count,
      :battery_cell_count
    ]
    defstruct @enforce_keys ++
                [
                  control_profile: nil,
                  inertia_kg_m2: nil,
                  rotor_swept_area_m2: 0.0,
                  rotors: [],
                  repulsor_units: [],
                  anima_cell_count: 0,
                  max_pitch_rad: 0.35,
                  max_roll_rad: 0.35,
                  powertrain_summary: "Thermal Buoyancy + Dual DC Props"
                ]

    @type vec3f :: {float(), float(), float()}
    @type vec3i :: {integer(), integer(), integer()}

    @type t :: %__MODULE__{
            id: String.t(),
            name: String.t(),
            kind: :airship | :quad_rotor | :ground_vehicle | :mass_repulsor,
            control_profile: ControlProfile.t() | nil,
            rotor_swept_area_m2: float(),
            rotors: [%{id: atom(), pos: vec3f()}],
            repulsor_units: [%{id: atom(), pos: vec3f()}],
            anima_cell_count: non_neg_integer(),
            bounds: {vec3i(), vec3i()},
            cells: [Cell.t()],
            total_mass_kg: float(),
            center_of_mass: vec3f(),
            inertia_kg_m2: {vec3f(), vec3f(), vec3f()} | nil,
            envelope_volume_m3: float(),
            envelope_surface_m2: float(),
            frontal_area_m2: float(),
            lateral_area_m2: float(),
            vertical_area_m2: float(),
            collision_spheres: [CollisionSphere.t()],
            burner_pos: vec3f(),
            thruster_pos: vec3f(),
            thrusters: [Thruster.t()],
            helm_pos: vec3f(),
            deck_bounds: {{float(), float()}, {float(), float()}},
            deck_floor_y: float(),
            fuel_cell_count: non_neg_integer(),
            battery_cell_count: non_neg_integer(),
            max_pitch_rad: float(),
            max_roll_rad: float()
          }
  end

  defmodule ControlInput do
    @moduledoc "驾驶员操控、左右独立开关 41 状态、船长甲板行走/稳姿（brace）以及甲板材质状态。"
    defstruct burner_lit: false,
              burner_open: 0.0,
              repulsor_q_scale: 1.0,
              repulsor_radius_m: 26.0,
              repulsor_damping_on: true,
              switch_closed: false,
              port_switch_closed: nil,
              starboard_switch_closed: nil,
              throttle: 0.0,
              yaw_input: 0.0,
              captain_mode: :piloting,
              walk_forward: 0.0,
              walk_right: 0.0,
              bracing: false,
              deck_material_id: 49,
              emergency_vent: false,
              jump_off: false

    @type t :: %__MODULE__{}

    @doc "在信任边界一次规范化控制输入范围；未单独指定左右开关时继承 `switch_closed`。"
    @spec normalize(map() | t()) :: t()
    def normalize(%__MODULE__{} = c) do
      port_sw =
        if is_nil(c.port_switch_closed), do: !!c.switch_closed, else: !!c.port_switch_closed

      stbd_sw =
        if is_nil(c.starboard_switch_closed),
          do: !!c.switch_closed,
          else: !!c.starboard_switch_closed

      deck_mat = if c.deck_material_id in [20, 49], do: c.deck_material_id, else: 49

      %__MODULE__{
        burner_lit: !!c.burner_lit,
        burner_open: clamp(c.burner_open, 0.0, 1.0),
        repulsor_q_scale: clamp(c.repulsor_q_scale, -1.0, 1.6),
        repulsor_radius_m: clamp(c.repulsor_radius_m, 4.0, 45.0),
        repulsor_damping_on: c.repulsor_damping_on == true,
        switch_closed: port_sw or stbd_sw,
        port_switch_closed: port_sw,
        starboard_switch_closed: stbd_sw,
        throttle: clamp(c.throttle, -0.5, 1.0),
        yaw_input: clamp(c.yaw_input, -1.0, 1.0),
        captain_mode: normalize_mode(c.captain_mode),
        walk_forward: clamp(c.walk_forward, -1.0, 1.0),
        walk_right: clamp(c.walk_right, -1.0, 1.0),
        bracing: !!c.bracing,
        deck_material_id: deck_mat,
        emergency_vent: !!c.emergency_vent,
        jump_off: !!c.jump_off
      }
    end

    def normalize(map) when is_map(map) do
      base_sw = !!Map.get(map, :switch_closed, false)
      port_raw = Map.get(map, :port_switch_closed, nil)
      stbd_raw = Map.get(map, :starboard_switch_closed, nil)

      normalize(%__MODULE__{
        burner_lit: !!Map.get(map, :burner_lit, false),
        burner_open: Map.get(map, :burner_open, 0.0),
        repulsor_q_scale: Map.get(map, :repulsor_q_scale, 1.0),
        repulsor_radius_m: Map.get(map, :repulsor_radius_m, 26.0),
        repulsor_damping_on: Map.get(map, :repulsor_damping_on, true),
        switch_closed: base_sw,
        port_switch_closed: port_raw,
        starboard_switch_closed: stbd_raw,
        throttle: Map.get(map, :throttle, 0.0),
        yaw_input: Map.get(map, :yaw_input, 0.0),
        captain_mode: Map.get(map, :captain_mode, :piloting),
        walk_forward: Map.get(map, :walk_forward, 0.0),
        walk_right: Map.get(map, :walk_right, 0.0),
        bracing: !!Map.get(map, :bracing, false),
        deck_material_id: Map.get(map, :deck_material_id, 49),
        emergency_vent: !!Map.get(map, :emergency_vent, false),
        jump_off: !!Map.get(map, :jump_off, false)
      })
    end

    defp normalize_mode(m) when m in [:piloting, :walking_deck, :free_world], do: m
    defp normalize_mode("piloting"), do: :piloting
    defp normalize_mode("walking_deck"), do: :walking_deck
    defp normalize_mode("free_world"), do: :free_world
    defp normalize_mode(_), do: :piloting

    defp clamp(v, lo, hi) when is_number(v), do: max(lo, min(hi, v * 1.0))
    defp clamp(_, lo, _hi), do: lo
  end

  defmodule PowerEnvelope do
    @moduledoc "热机每 500 ms、魔导艇每运动拍产出的不可变动力/力矩/环境包，是涌现与运动层之间的唯一契约。"
    @enforce_keys [
      :tick,
      :mass_kg,
      :passenger_mass_kg,
      :com_shift_m,
      :ambient_temp_k,
      :envelope_temp_k,
      :buoyancy_n,
      :weight_n,
      :max_thrust_n,
      :actual_thrust_n,
      :port_thrust_n,
      :starboard_thrust_n,
      :yaw_torque_nm,
      :burner_power_w,
      :electric_power_w,
      :circuit_current_a,
      :port_current_a,
      :starboard_current_a,
      :circuit_voltage_v,
      :fuel_remaining_j,
      :fuel_capacity_j,
      :battery_remaining_j,
      :battery_capacity_j,
      :wind_vec_mps,
      :wind_gust_mps,
      :burner_lit,
      :switch_closed,
      :port_switch_closed,
      :starboard_switch_closed
    ]
    defstruct @enforce_keys ++
                [
                  propeller_rpm: 0.0,
                  port_rpm: 0.0,
                  starboard_rpm: 0.0,
                  air_density_kg_m3: 1.204,
                  ground_effect_factor: 1.0,
                  substrate_kind: :flat,
                  substrate_density_kg_m3: 0.0,
                  repulsor_q: 0.0,
                  repulsor_potential_j: 0.0,
                  attraction_reserve_j: 0.0,
                  damping_heat_w: 0.0,
                  anima_remaining_j: 0.0,
                  anima_capacity_j: 0.0,
                  anima_propulsion_w: 0.0,
                  anima_maintenance_w: 0.0,
                  lift_current_a: 0.0,
                  generator_power_w: 0.0
                ]

    @type t :: %__MODULE__{}
  end

  defmodule EnergyLedger do
    @moduledoc "整数毫焦（mJ）能量闭账，分别记录燃料、蒸汽轴功、电池及灵炁推进和质量耦合支出。"
    defstruct fuel_spent_mj: 0,
              bag_heat_gain_mj: 0,
              cooling_loss_mj: 0,
              furnace_loss_mj: 0,
              generator_recharge_mj: 0,
              battery_spent_mj: 0,
              propulsion_work_mj: 0,
              electrical_loss_mj: 0,
              steam_work_mj: 0,
              anima_propulsion_mj: 0,
              anima_recovered_mj: 0,
              anima_maintenance_mj: 0,
              repulsor_parameter_work_mj: 0,
              repulsor_motion_work_mj: 0,
              repulsor_release_loss_mj: 0,
              damping_heat_mj: 0,
              rounding_mj: 0

    @type t :: %__MODULE__{
            fuel_spent_mj: non_neg_integer(),
            bag_heat_gain_mj: integer(),
            cooling_loss_mj: integer(),
            furnace_loss_mj: non_neg_integer(),
            battery_spent_mj: non_neg_integer(),
            propulsion_work_mj: non_neg_integer(),
            electrical_loss_mj: non_neg_integer(),
            generator_recharge_mj: non_neg_integer(),
            steam_work_mj: non_neg_integer(),
            anima_propulsion_mj: non_neg_integer(),
            anima_recovered_mj: non_neg_integer(),
            anima_maintenance_mj: non_neg_integer(),
            repulsor_parameter_work_mj: integer(),
            repulsor_motion_work_mj: integer(),
            repulsor_release_loss_mj: non_neg_integer(),
            damping_heat_mj: non_neg_integer(),
            rounding_mj: integer()
          }
  end

  defmodule State do
    @moduledoc "60 Hz 权威连续位姿、双桨角度、全体乘员状态与当前最新涌现摘要。"
    @enforce_keys [:spec_id, :sim_tick, :server_us, :pos, :vel, :yaw_rad, :pitch_rad, :roll_rad]
    defstruct @enforce_keys ++
                [
                  yaw_rate: 0.0,
                  pitch_rate: 0.0,
                  roll_rate: 0.0,
                  grounded: true,
                  ground_y_m: 0.0,
                  propeller_angle_rad: 0.0,
                  port_prop_angle_rad: 0.0,
                  starboard_prop_angle_rad: 0.0,
                  passengers: [],
                  envelope: nil,
                  repulsor: nil,
                  controls: %ControlInput{},
                  ledger: %EnergyLedger{}
                ]

    @type t :: %__MODULE__{}
  end
end
