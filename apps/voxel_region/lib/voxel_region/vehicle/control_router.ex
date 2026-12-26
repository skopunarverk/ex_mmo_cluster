defmodule VoxelRegion.Vehicle.ControlRouter do
  @moduledoc """
  每艘载具的控制值、席位租约和最近命令回执。调用方串行交付乘员快照和命令，
  物理层只读 ControlInput，换人不重建能源账。左右频道只表达独立启停，电闸和魔导控阵使用相同权限。
  """

  alias MmoContracts.Vehicle.{ControlInput, ControlProfile, ControlStation, Passenger, Spec}
  alias VoxelRegion.Vehicle.Simulator

  defstruct [
    :station_locks,
    :channel_values,
    :last_event,
    :last_rejection,
    :helm,
    :released_by,
    :neutral
  ]

  @type t :: %__MODULE__{}
  @type command ::
          {:claim_station | :release_station, String.t(), atom() | String.t()}
          | {:helm_intent, String.t(), %{optional(ControlStation.axis()) => number() | boolean()}}
          | {:set_channel, String.t(), atom() | String.t(), number() | boolean()}
          | {:sync_legacy_control, ControlInput.t()}

  @doc "从安装通道的默认值和模拟器初始乘员建立控制状态。"
  @spec new(Spec.t()) :: t()
  def new(spec), do: new(spec, Simulator.default_crew(spec))

  @doc "以当前仿真实际乘员开局，空船保持空席。"
  @spec new(Spec.t(), [Passenger.t()]) :: t()
  def new(%Spec{control_profile: %ControlProfile{} = profile}, passengers) do
    values = Map.new(profile.channels, &{&1.id, &1.default})
    held = for row <- profile.allocations, row.mode != :latched, do: row.target_channel

    %__MODULE__{
      channel_values: values,
      neutral: Map.take(values, held),
      helm: List.first(profile.stations),
      station_locks: Map.new(profile.stations, &{&1.id, nil})
    }
    |> sync_passengers(passengers)
  end

  @doc "每次乘员发生变化后调用。保留有效持有人，离席即清手握量，允许空席重新接管。"
  @spec sync_passengers(t(), [Passenger.t()]) :: t()
  def sync_passengers(%{helm: nil} = r, _), do: r

  def sync_passengers(r, passengers) do
    pilots =
      for %{id: id, mode: :piloting, zero_g_floating: false} = p <- passengers,
          near?(p, r.helm),
          do: id

    # 显式释放后，旧的驾驶姿态快照不能立即重新抢回席位。
    released = if r.released_by in pilots, do: r.released_by
    owner = r.station_locks.helm
    r = %{r | released_by: released}

    if owner in pilots do
      r
    else
      r = if owner, do: release(r), else: r
      %{r | station_locks: %{helm: Enum.find(pilots, &(&1 != released))}}
    end
  end

  defp release(r) do
    %{r | station_locks: %{helm: nil}, channel_values: Map.merge(r.channel_values, r.neutral)}
  end

  @doc "裁决一条命令。拒绝时仅更新回执，旧输入同步不淹没最近的交互回执。"
  @spec apply_command(t(), Spec.t(), [Passenger.t()], command()) ::
          {:ok, t()} | {:error, atom(), t()}
  def apply_command(r, _spec, _passengers, {:sync_legacy_control, %ControlInput{} = controls}) do
    c = ControlInput.normalize(controls)

    values =
      Map.new(r.channel_values, fn {id, _} ->
        value =
          if id == :deck_surface_ice, do: c.deck_material_id == 20, else: Map.fetch!(c, field(id))

        {id, value}
      end)

    {:ok, %{r | channel_values: values}}
  end

  def apply_command(r, spec, passengers, cmd) do
    actor = elem(cmd, 1)
    event = %{action: elem(cmd, 0), actor_id: actor, ok: true, reason: nil}

    result =
      with %Passenger{mode: mode} = p when mode != :free_world <-
             Enum.find(passengers, &(&1.id == actor)) do
        execute(cmd, r, spec.control_profile, p)
      else
        _ -> {:error, :not_onboard}
      end

    case result do
      {:ok, next} ->
        {:ok, %{next | last_event: event}}

      {:error, reason} ->
        rejection = %{event | ok: false, reason: reason}
        {:error, reason, %{r | last_event: rejection, last_rejection: rejection}}
    end
  end

  defp execute({action, actor, id}, r, _, p) when action in [:claim_station, :release_station] do
    cond do
      is_nil(r.helm) or id not in [:helm, "helm"] ->
        {:error, :unknown_station}

      action == :release_station ->
        with :ok <- holds_helm(r, p), do: {:ok, %{release(r) | released_by: actor}}

      r.station_locks.helm not in [nil, actor] ->
        {:error, :station_occupied}

      p.zero_g_floating or not near?(p, r.helm) ->
        {:error, :out_of_range}

      true ->
        {:ok, %{r | station_locks: %{helm: actor}, released_by: nil}}
    end
  end

  defp execute({:set_channel, _, id, value}, r, profile, p) do
    with {:ok, c} <- lookup(profile, id),
         :ok <- authorize(r, p, c),
         {:ok, value} <- validate(c, value) do
      {:ok, %{r | channel_values: Map.put(r.channel_values, c.id, value)}}
    end
  end

  defp execute({:helm_intent, _, intent}, r, profile, p) do
    with :ok <- holds_helm(r, p),
         true <-
           is_map(intent) and map_size(intent) > 0 and
             Enum.all?(Map.keys(intent), &(&1 in r.helm.axes)),
         {:ok, values} <- allocate(profile, intent, r.channel_values) do
      {:ok, %{r | channel_values: values}}
    else
      false -> {:error, :invalid_value}
      error -> error
    end
  end

  # 局部意图只更新所给轴。任意一行失败都不提交本次分配。
  defp allocate(profile, intent, values) do
    rows = Enum.filter(profile.allocations, &Map.has_key?(intent, &1.axis))

    Enum.reduce_while(rows, {:ok, values}, fn row, {:ok, acc} ->
      {:ok, c} = lookup(profile, row.target_channel)

      case validate(c, Map.fetch!(intent, row.axis)) do
        {:ok, value} ->
          output = if row.mode == :momentary, do: value, else: value * row.gain
          {:cont, {:ok, Map.put(acc, c.id, output)}}

        error ->
          {:halt, error}
      end
    end)
  end

  defp lookup(profile, id) do
    case Enum.find(profile.channels, &(&1.id == id or Atom.to_string(&1.id) == id)) do
      nil -> {:error, :unknown_channel}
      c -> {:ok, c}
    end
  end

  defp authorize(r, p, %{access: :helm_only}), do: holds_helm(r, p)

  defp authorize(r, p, c) do
    if (c.access == :helm_or_direct and holds_helm(r, p) == :ok) or near?(p, c),
      do: :ok,
      else: {:error, :out_of_range}
  end

  defp holds_helm(%{station_locks: %{helm: id}}, %{id: id, zero_g_floating: false}), do: :ok
  defp holds_helm(_, _), do: {:error, :station_not_held}

  defp near?(%{local_pos: {x, y, z}}, %{pos: {cx, cy, cz}, interact_radius_m: radius}) do
    (x - cx) ** 2 + (y - cy) ** 2 + (z - cz) ** 2 <= radius ** 2
  end

  defp validate(%{type: t}, v) when t in [:toggle, :momentary] and is_boolean(v), do: {:ok, v}

  defp validate(%{type: t, min: lo, max: hi}, v)
       when t in [:axis, :signed_axis] and is_number(v) and v >= lo and v <= hi,
       do: {:ok, v * 1.0}

  defp validate(_, _), do: {:error, :invalid_value}

  @doc "从设定生成旧动力输入，保留步行、跳船等非载具通道。"
  @spec to_control_input(t(), Spec.t(), ControlInput.t()) :: ControlInput.t()
  def to_control_input(r, spec, base) do
    c =
      Enum.reduce(r.channel_values, base, fn
        {:deck_surface_ice, ice}, c ->
          %{c | deck_material_id: if(ice, do: 20, else: 49)}

        {id, v}, c ->
          if consumed?(id, spec.kind), do: Map.replace!(c, field(id), v), else: c
      end)

    %{c | switch_closed: c.port_switch_closed == true or c.starboard_switch_closed == true}
  end

  # 旧物理只有一对启停与开度字段，混装时只投影当前动力内核消费的那一组。
  defp consumed?(id, kind) when id in [:rotor_power, :rotor_collective], do: kind == :quad_rotor

  defp consumed?(id, kind) when id in [:repulsor_enable, :repulsor_gain],
    do: kind == :mass_repulsor

  defp consumed?(id, kind) when id in [:burner_ignite, :burner_open],
    do: kind not in [:quad_rotor, :mass_repulsor]

  defp consumed?(_, _), do: true

  defp field(id) when id in [:burner_ignite, :rotor_power, :repulsor_enable], do: :burner_lit
  defp field(id) when id in [:burner_open, :rotor_collective, :repulsor_gain], do: :burner_open
  defp field(:repulsor_damping), do: :repulsor_damping_on
  defp field(:port_switch), do: :port_switch_closed
  defp field(:starboard_switch), do: :starboard_switch_closed
  defp field(:emergency_cut), do: :emergency_vent
  defp field(id), do: id
end
