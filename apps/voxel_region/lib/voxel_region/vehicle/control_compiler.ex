defmodule VoxelRegion.Vehicle.ControlCompiler do
  @moduledoc "由 Grid 的已编译格、挂点和力臂产生控制面，不依赖载具型号或演示脚本。"

  alias MmoContracts.Vehicle.{
    ControlAllocation,
    ControlChannel,
    ControlProfile,
    ControlStation,
    Spec
  }

  @doc "按设备组合通道，并仅为有驾驶席的装配生成驾驶意图分配。"
  @spec compile(Spec.t()) :: ControlProfile.t()
  def compile(%Spec{} = spec) do
    panel = spec.helm_pos
    yaw_gain = differential_gain(spec.thrusters)

    channels =
      thermal(spec) ++
        rotor(spec) ++
        repulsor(spec) ++
        switches(spec) ++
        propulsion(spec, yaw_gain) ++
        [
          channel(:emergency_cut, "紧急切断 / Cut", :safety, panel, "V", :momentary),
          channel(:deck_surface_ice, "冰面 / Ice", :deck, panel, "I", :toggle, :helm_only)
        ]

    if Enum.any?(spec.cells, &(&1.role == :helm)) do
      rows = Enum.flat_map(channels, &allocation(&1.id, yaw_gain))

      station = %ControlStation{
        id: :helm,
        label: "驾驶席 / Helm",
        kind: :helm,
        pos: panel,
        interact_radius_m: 2.5,
        axes: Enum.uniq(Enum.map(rows, & &1.axis))
      }

      %ControlProfile{channels: channels, stations: [station], allocations: rows}
    else
      %ControlProfile{channels: channels, stations: [], allocations: []}
    end
  end

  defp thermal(%{fuel_cell_count: 0}), do: []

  defp thermal(%{burner_pos: pos}),
    do: [
      channel(:burner_ignite, "点火 / Ignite", :thermal, pos, "F", :toggle),
      channel(:burner_open, "风门 / Damper", :thermal, pos, "R/T", :axis)
    ]

  defp rotor(%{rotors: []}), do: []

  defp rotor(%{helm_pos: pos}),
    do: [
      channel(:rotor_power, "旋翼控阵 / Rotor power", :anima, pos, "F", :toggle),
      channel(:rotor_collective, "总距 / Collective", :anima, pos, "R/T", :axis)
    ]

  defp repulsor(%{repulsor_units: []}), do: []

  defp repulsor(%{helm_pos: pos}),
    do: [
      channel(:repulsor_enable, "质量耦合 / Coupling", :repulsor, pos, "F", :toggle),
      channel(:repulsor_gain, "耦合增益 / Gain", :repulsor, pos, "R/T", :axis),
      channel(
        :repulsor_q_scale,
        "吸斥 / Polarity",
        :repulsor,
        pos,
        "N",
        {:signed_axis, -1.0, 1.0, 1.0}
      ),
      channel(:repulsor_radius_m, "半径 / Radius", :repulsor, pos, nil, {:axis, 4.0, 45.0, 26.0}),
      channel(
        :repulsor_damping,
        "阻尼 / Damping",
        :repulsor,
        pos,
        "B",
        {:toggle, false, true, true}
      )
    ]

  # 频道与甲板格心保持不变，魔导艇的左右控阵只分配灵炁。
  defp drive_domain(%{kind: kind}) when kind in [:mass_repulsor, :quad_rotor], do: :anima
  defp drive_domain(_), do: :electric

  defp switches(%{cells: cells} = spec) do
    for %{role: role, pos: {x, y, z}} <- cells, role in [:switch_port, :switch_starboard] do
      pos = {x + 0.5, y + 0.5, z + 0.5}

      case role do
        :switch_port ->
          channel(:port_switch, "左舷 / Port", drive_domain(spec), pos, "G", :toggle)

        :switch_starboard ->
          channel(:starboard_switch, "右舷 / Starboard", drive_domain(spec), pos, "H", :toggle)
      end
    end
  end

  defp propulsion(%{thrusters: []}, _gain), do: []

  defp propulsion(%{helm_pos: pos} = spec, gain) do
    throttle =
      channel(
        :throttle,
        "推进 / Throttle",
        drive_domain(spec),
        pos,
        "W/S",
        {:signed_axis, -0.5, 1.0, 0.0},
        :helm_only
      )

    if gain do
      [
        throttle,
        channel(
          :yaw_input,
          "转向 / Yaw",
          drive_domain(spec),
          pos,
          "A/D",
          {:signed_axis, -1.0, 1.0, 0.0},
          :helm_only
        )
      ]
    else
      [throttle]
    end
  end

  # 动力层正偏航增大左支路。左支路反装在正 Z 时，分配行翻转符号。
  defp differential_gain(thrusters) do
    if Enum.any?(thrusters, &(elem(&1.lever_arm, 2) < 0)) and
         Enum.any?(thrusters, &(elem(&1.lever_arm, 2) > 0)) do
      if Enum.any?(thrusters, &(&1.id == :port and elem(&1.lever_arm, 2) > 0)),
        do: -1.0,
        else: 1.0
    end
  end

  defp channel(id, label, domain, pos, key, range, access \\ :helm_or_direct) do
    {type, min, max, default} =
      case range do
        :axis -> {:axis, 0.0, 1.0, 0.0}
        boolean when boolean in [:toggle, :momentary] -> {boolean, false, true, false}
        limits -> limits
      end

    %ControlChannel{
      id: id,
      label: label,
      domain: domain,
      type: type,
      min: min,
      max: max,
      default: default,
      pos: pos,
      access: access,
      interact_radius_m: 2.6,
      key_hint: key
    }
  end

  defp allocation(:throttle, _), do: row(:surge, :throttle, :held)
  defp allocation(:yaw_input, gain), do: row(:yaw, :yaw_input, :held, gain)

  defp allocation(id, _) when id in [:burner_open, :rotor_collective, :repulsor_gain],
    do: row(:heave, id, :latched)

  defp allocation(:emergency_cut, _), do: row(:cut, :emergency_cut, :momentary)
  defp allocation(_, _), do: []

  defp row(axis, target, mode, gain \\ 1.0) do
    [%ControlAllocation{axis: axis, target_channel: target, mode: mode, gain: gain}]
  end
end
