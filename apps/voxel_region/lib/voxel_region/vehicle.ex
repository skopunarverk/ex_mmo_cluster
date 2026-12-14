defmodule VoxelRegion.Vehicle do
  @moduledoc """
  载具服务端入口。调用者串行持有每艘载具的返回值，包括命令被拒绝时的回执。

  1. Grid 接纳局部蓝图或主线 Assembly，编译静态物性与控制面。
  2. ControlRouter 裁决甲板操作和驾驶租约，向动力层投影输入（M-V1）。
  3. Simulator 以 60 Hz 推进动力、刚体、乘员和能量账。
  4. WorldBridge 提供只读宏格地表和主线质量耦合（M-V2）。未提供时沿用演示地形。

  M-V3 由 SceneServer.Vehicles 托管在线乘员，未指定乘员的本地示例沿用演示船员。

      {:ok, spec} = VoxelRegion.Vehicle.spec("ironclad_rover_v1")
      v = VoxelRegion.Vehicle.new(spec, world_bridge: bridge)
      {:ok, v} = VoxelRegion.Vehicle.command(v, {:set_channel, "captain", :port_switch, true})
      {:ok, v} = VoxelRegion.Vehicle.command(v, {:helm_intent, "captain", %{surge: 0.5}})
      VoxelRegion.Vehicle.snapshot(VoxelRegion.Vehicle.step_many(v, 60))
  """

  alias MmoContracts.Vehicle.{ControlInput, Spec}
  alias VoxelRegion.Vehicle.{ControlRouter, Grid, Simulator}

  @enforce_keys [:spec, :sim, :control_router]
  defstruct @enforce_keys
  @type t :: %__MODULE__{spec: Spec.t(), sim: Simulator.t(), control_router: ControlRouter.t()}

  @doc "内置蓝图的规范编号。"
  defdelegate catalog(), to: Grid

  @doc "按编号查找，返回编译结果或未知载具错误。"
  defdelegate spec(id), to: Grid, as: :by_id

  @doc "编译自定义本地网格。"
  defdelegate compile_grid(attrs), to: Grid, as: :compile

  @doc "复用主线刚体与指定的宏格角色表。"
  defdelegate from_assembly(body, attrs), to: Grid

  @doc "以已编译蓝图启动。支持 origin、ground_y_m、world_bridge、passengers、ambient_temp_k 等模拟器选项。"
  @spec new(Spec.t(), keyword()) :: t()
  def new(%Spec{} = spec, opts \\ []) do
    sim = Simulator.new(spec, opts)

    %__MODULE__{
      spec: spec,
      sim: sim,
      control_router: ControlRouter.new(spec, sim.state.passengers)
    }
  end

  @doc "裁决 claim_station、release_station、helm_intent 或 set_channel 元组。拒绝只更新回执。"
  @spec command(t(), tuple()) :: {:ok, t()} | {:error, atom(), t()}
  def command(v, {action, _, _} = cmd)
      when action in [:claim_station, :release_station, :helm_intent],
      do: dispatch(v, cmd)

  def command(v, {:set_channel, _, _, _} = cmd), do: dispatch(v, cmd)
  def command(v, _), do: {:error, :invalid_command, v}

  defp dispatch(v, cmd) do
    case ControlRouter.apply_command(v.control_router, v.spec, v.sim.state.passengers, cmd) do
      {:ok, router} ->
        {:ok, %{v | control_router: router, sim: Simulator.station_transition(v.sim, cmd)}}

      {:error, reason, router} ->
        {:error, reason, %{v | control_router: router}}
    end
  end

  @doc "添加已获准登船的真人，立即安装世界位姿。"
  def board(v, passenger) do
    update_in(v.sim.state.passengers, &(&1 ++ [Simulator.attach(v.sim, passenger)]))
  end

  @doc "移除已登船成员并同步撤销席位，返回离船点与速度，保留动力和储能。"
  def disembark(v, actor) do
    {[passenger], rest} = Enum.split_with(v.sim.state.passengers, &(&1.id == actor))
    point = Simulator.deck_point(v.sim, passenger.local_pos)
    router = ControlRouter.sync_passengers(v.control_router, rest)
    {point, %{put_in(v.sim.state.passengers, rest) | control_router: router}}
  end

  @doc "立即读取当前指令的动力输入，不等待热机采样。"
  def controls(v) do
    captain = Enum.find(v.sim.state.passengers, &(&1.role == :captain))
    base = %ControlInput{captain_mode: if(captain, do: captain.mode, else: :walking_deck)}
    ControlRouter.to_control_input(v.control_router, v.spec, base)
  end

  @doc "以当前通道推进一拍，按实际乘员同步租约。环境参数沿用 Simulator.step/3。"
  @spec step(t(), map()) :: t()
  def step(v, env \\ %{}) do
    state = v.sim.state
    controls = controls(v)

    sim =
      Simulator.step(
        v.sim,
        controls,
        Map.put_new(env, :ambient_temp_k, state.envelope.ambient_temp_k)
      )

    %{
      v
      | sim: sim,
        control_router: ControlRouter.sync_passengers(v.control_router, sim.state.passengers)
    }
  end

  @doc "固定环境下推进指定拍数，每拍重新投影控制值与席位。"
  @spec step_many(t(), non_neg_integer(), map()) :: t()
  def step_many(v, count, env \\ %{}) when is_integer(count) and count >= 0,
    do: Enum.reduce(1..count//1, v, fn _, acc -> step(acc, env) end)

  @doc "读回位姿、乘员、席位、控制回执、地层、实际动力包和整数毫焦账。"
  @spec snapshot(t()) :: map()
  def snapshot(%{sim: sim, control_router: r}) do
    s = sim.state
    deg = 180 / :math.pi()

    Map.merge(Map.from_struct(s.envelope), %{
      spec_id: s.spec_id,
      sim_tick: s.sim_tick,
      server_us: s.server_us,
      pos: s.pos,
      vel: s.vel,
      yaw_deg: s.yaw_rad * deg,
      pitch_deg: s.pitch_rad * deg,
      roll_deg: s.roll_rad * deg,
      grounded: s.grounded,
      ground_y_m: s.ground_y_m,
      world_seq: sim.world_bridge && sim.world_bridge.seq,
      station_locks: r.station_locks,
      channel_values: r.channel_values,
      last_control_event: r.last_event,
      last_control_rejection: r.last_rejection,
      passengers: Enum.map(s.passengers, &Map.from_struct/1),
      ledger_mj: Map.from_struct(s.ledger)
    })
  end
end
