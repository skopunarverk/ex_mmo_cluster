defmodule SceneServer.Vehicles do
  @moduledoc """
  Scene 串行持有的载具集合。船员以鉴权角色编号登记，反向索引随登离船和整船移交一起提交。
  动力、席位及能源账仅由 Vehicle 维护，网络视图只从同一拍状态投影。
  """
  import Bitwise
  alias MmoContracts.Session
  alias MmoContracts.Vehicle.Passenger
  alias VoxelRegion.Vehicle

  defmodule Entry do
    @moduledoc "一艘船的完整运行态，亦为可信 Scene 间移交单元。"
    @enforce_keys [:id, :owner_cid, :vehicle]
    defstruct @enforce_keys ++
                [
                  last_broadcast_tick: nil,
                  trajectories: %{},
                  valid_from_us: nil,
                  boarding: %{},
                  envelope_m: nil,
                  transfer: nil
                ]
  end

  @kinds %{airship: 0, quad_rotor: 1, ground_vehicle: 2, mass_repulsor: 3}
  @substrates %{flat: 0, solid: 0, bedrock: 0, water: 1, chasm: 2}

  @doc "新场景从非零编号开始。"
  def new, do: %{next_id: 1, entries: %{}, rider_index: %{}}

  @doc "由权威位置生成空船，不加载演示乘员。"
  def spawn(v, cid, spec_id, pos, opts, valid_from_us \\ 0) do
    with {:ok, spec} <- Vehicle.spec(spec_id) do
      # 由玩家落脚面部署时令最下缘不低于部署点，避免新船代理初始插入脚下地面。
      pos =
        if opts[:canonical] do
          bottom = Enum.min(for b <- spec.collision_spheres, do: elem(b.center, 1) - b.radius_m)
          put_elem(pos, 1, elem(pos, 1) - min(bottom, 0.0))
        else
          pos
        end

      opts = Keyword.merge(opts, origin: pos, ground_y_m: elem(pos, 1), passengers: [])

      entry = %Entry{
        id: v.next_id,
        envelope_m: Vehicle.Hull.envelope(spec),
        owner_cid: cid,
        vehicle: Vehicle.new(spec, opts),
        valid_from_us: valid_from_us
      }

      {:ok, entry, put_entry(%{v | next_id: entry.id + 1}, entry)}
    end
  end

  @doc "同一角色只能登一艘船，按三维距离和甲板容量接纳。"
  def board(v, cid, id, pos) do
    with {:ok, e} <- fetch(v, id) do
      passengers = e.vehicle.sim.state.passengers

      cond do
        Map.has_key?(v.rider_index, cid) ->
          {:error, :already_onboard}

        not in_range?(pos, e.vehicle.sim.state.pos) ->
          {:error, :out_of_range}

        length(passengers) >= Session.VehicleState.max_riders() ->
          {:error, :vehicle_full}

        true ->
          actor = actor(cid)

          p = %Passenger{
            id: actor,
            name: actor,
            role: :rider,
            mass_kg: 75.0,
            mode: :walking_deck,
            local_pos: boarding_point(e.vehicle.spec, passengers)
          }

          vehicle = Vehicle.board(e.vehicle, p)
          seat = List.last(vehicle.sim.state.passengers)
          save(put_in(v.rider_index[cid], id), put_in(e.boarding[actor], seat.world_pos), vehicle)
      end
    end
  end

  # 青岚艇后登船者位于炉前中央通道左缘，拨闸和接管仍须分别通过原控制面判距。
  defp boarding_point(%{kind: :airship, deck_floor_y: y}, [_ | _]), do: {0.0, y, -0.2}
  defp boarding_point(spec, _), do: spec.helm_pos

  defp in_range?({x, y, z}, {a, b, c}),
    do: (x - a) ** 2 + (y - b) ** 2 + (z - c) ** 2 <= 12.0 ** 2

  @doc "返回离船点位置与速度，撤销占席并删除反向索引。"
  def disembark(v, cid, id) do
    with {:ok, e} <- aboard(v, cid, id) do
      {point, vehicle} = Vehicle.disembark(e.vehicle, actor(cid))
      next = %{v | rider_index: Map.delete(v.rider_index, cid)}

      {:ok, point,
       put_entry(next, %{e | vehicle: vehicle, boarding: Map.delete(e.boarding, actor(cid))})}
    end
  end

  @doc "成员离场与主动离船使用同一撤席路径。"
  def on_player_leave(v, cid) do
    case v.rider_index[cid] do
      nil ->
        v

      id ->
        {:ok, _, next} = disembark(v, cid, id)
        next
    end
  end

  @doc "申请席位。"
  def claim_station(v, cid, id, target),
    do: command(v, cid, id, {:claim_station, actor(cid), target})

  @doc "释放本人席位。"
  def release_station(v, cid, id, target),
    do: command(v, cid, id, {:release_station, actor(cid), target})

  @doc "只提交存在位明确给出的轴。"
  def helm_intent(v, cid, id, request) do
    fields = [
      {2, :surge, request.surge},
      {4, :yaw, request.yaw},
      {8, :heave, request.heave},
      {16, :cut, (request.flags &&& 1) == 1}
    ]

    axes =
      for {mask, axis, value} <- fields,
          (request.flags &&& mask) != 0,
          into: %{},
          do: {axis, value}

    command(v, cid, id, {:helm_intent, actor(cid), axes})
  end

  @doc "根据蓝图控制通道的类型区分开关与连续值，目标字符串不转原子。"
  def set_channel(v, cid, id, request) do
    with {:ok, e} <- aboard(v, cid, id) do
      channel =
        Enum.find(
          e.vehicle.spec.control_profile.channels,
          &(Atom.to_string(&1.id) == request.target_id)
        )

      value =
        case channel do
          %{type: type} when type in [:toggle, :momentary] -> (request.flags &&& 1) == 1
          _ -> request.value
        end

      apply_command(v, e, {:set_channel, actor(cid), request.target_id, value})
    end
  end

  defp command(v, cid, id, cmd) do
    with {:ok, e} <- aboard(v, cid, id), do: apply_command(v, e, cmd)
  end

  defp apply_command(v, e, cmd) do
    case Vehicle.command(e.vehicle, cmd) do
      {:ok, vehicle} -> save(v, e, vehicle)
      {:error, reason, vehicle} -> {:error, reason, put_entry(v, %{e | vehicle: vehicle})}
    end
  end

  defp save(v, e, vehicle) do
    e = %{e | vehicle: vehicle}
    {:ok, e, put_entry(v, e)}
  end

  defp put_entry(v, e), do: put_in(v.entries[e.id], e)

  defp fetch(v, id) do
    case v.entries[id] do
      nil -> {:error, :unknown_vehicle}
      %{transfer: transfer} when transfer != nil -> {:error, :transferring}
      e -> {:ok, e}
    end
  end

  defp aboard(v, cid, id) do
    if v.rider_index[cid] == id, do: fetch(v, id), else: {:error, :not_onboard}
  end

  @doc "仅所有者可以删除空船。"
  def despawn(v, cid, id) do
    with {:ok, e} <- fetch(v, id) do
      cond do
        e.owner_cid != cid -> {:error, :not_owner}
        e.vehicle.sim.state.passengers != [] -> {:error, :vehicle_occupied}
        true -> export_vehicle(v, id)
      end
    end
  end

  @doc "移出完整运行态，源场景不再推进该船。"
  def export_vehicle(v, id) do
    with {:ok, e} <- fetch(v, id) do
      {:ok, e,
       %{v | entries: Map.delete(v.entries, id), rider_index: Map.drop(v.rider_index, riders(e))}}
    end
  end

  @doc "接收另一 Scene 导出的整船，冲突时拒绝覆盖；公共拍号归新场景。"
  def import_vehicle(v, %Entry{id: id, vehicle: %Vehicle{}} = e, valid_from_us)
      when is_integer(id) and id > 0 do
    cids = riders(e)

    cond do
      Map.has_key?(v.entries, id) ->
        {:error, :vehicle_exists}

      Enum.any?(cids, &Map.has_key?(v.rider_index, &1)) ->
        {:error, :already_onboard}

      true ->
        index = Enum.reduce(cids, v.rider_index, &Map.put(&2, &1, id))
        e = %{e | last_broadcast_tick: nil, trajectories: %{}, valid_from_us: valid_from_us}
        {:ok, e, put_entry(%{v | next_id: max(v.next_id, id + 1), rider_index: index}, e)}
    end
  end

  def import_vehicle(_, _, _), do: {:error, :invalid_snapshot}

  @doc "按公共时间线推进一拍。"
  def step(v, u0, u1, advance) do
    entries =
      Map.new(v.entries, fn {id, e} ->
        next = advance.(e)
        vehicle = next.vehicle

        tracks =
          Map.new(vehicle.spec.collision_spheres, fn sphere ->
            history = Map.get(e.trajectories, sphere, [])
            p0 = center(e.vehicle, sphere, history)
            p1 = center(vehicle, sphere)
            {sphere, [{u0, u1, p0, p1} | Enum.take(history, 11)]}
          end)

        {id, %{next | trajectories: tracks, boarding: %{}}}
      end)

    %{v | entries: entries}
  end

  @doc "将蓝图碰撞球按甲板同一刚体变换投影，仅参与弹道阻挡。"
  def projectile_targets(v, scene_id) do
    for {id, e} <- v.entries, {sphere, i} <- Enum.with_index(e.vehicle.spec.collision_spheres) do
      history = Map.get(e.trajectories, sphere, [])

      %{
        kind: :vehicle,
        valid_from_us: e.valid_from_us,
        id: {:vehicle, scene_id, id, i},
        vehicle_id: id,
        position: center(e.vehicle, sphere, history),
        radius_m: sphere.radius_m,
        trajectory: history
      }
    end
  end

  defp center(_, _, [{_, _, _, p} | _]), do: p
  defp center(vehicle, sphere, []), do: center(vehicle, sphere)

  defp center(vehicle, sphere),
    do: Vehicle.Simulator.deck_point(vehicle.sim, sphere.center).position_m

  @doc "从船员身份读出角色编号。"
  def rider_cid(%Passenger{id: id}), do: cid(id)
  @doc "整船成员按甲板次序冻结。"
  def riders(e), do: Enum.map(e.vehicle.sim.state.passengers, &rider_cid/1)
  defp actor(cid), do: "cid:#{cid}"
  defp cid(nil), do: 0
  defp cid("cid:" <> id), do: String.to_integer(id)

  defp pose(identity, e, tick) do
    st = e.vehicle.sim.state

    [
      identity: identity,
      vehicle_id: e.id,
      server_tick: tick,
      pos: st.pos,
      vel: st.vel,
      yaw_rad: st.yaw_rad,
      pitch_rad: st.pitch_rad,
      roll_rad: st.roll_rad,
      helm_holder_cid: cid(e.vehicle.control_router.station_locks[:helm]),
      grounded: if(st.grounded, do: 1, else: 0)
    ]
  end

  @doc "首次可见时发送蓝图与全量局部格。"
  def enter_msg(identity, e, tick) do
    spec = e.vehicle.spec

    cells =
      for %{pos: {x, y, z}, material: m, role: role} <- spec.cells do
        %Session.VehicleCell{
          x: x,
          y: y,
          z: z,
          material: m,
          role: Session.VehicleCell.role_id(role)
        }
      end

    struct!(
      Session.VehicleEnter,
      pose(identity, e, tick) ++
        [
          spec_id: spec.id,
          name: spec.name,
          vehicle_kind: Map.fetch!(@kinds, spec.kind),
          cells: cells
        ]
    )
  end

  @doc "立即投影控制设定，动力与冻结额取上一次实际结算。"
  def state_msg(identity, e, tick) do
    env = e.vehicle.sim.state.envelope
    c = Vehicle.controls(e.vehicle)

    flags =
      [
        c.burner_lit,
        c.port_switch_closed,
        c.starboard_switch_closed,
        e.vehicle.control_router.channel_values[:repulsor_damping],
        c.emergency_vent
      ]
      |> Enum.with_index()
      |> Enum.reduce(0, fn {on, bit}, acc -> if on, do: acc ||| 1 <<< bit, else: acc end)

    struct!(
      Session.VehicleState,
      pose(identity, e, tick) ++
        [
          flags: flags,
          port_rpm: env.port_rpm,
          starboard_rpm: env.starboard_rpm,
          lift_current_a: env.lift_current_a,
          repulsor_q: env.repulsor_q,
          repulsor_potential_j: env.repulsor_potential_j,
          attraction_reserve_j: env.attraction_reserve_j,
          substrate_kind: Map.fetch!(@substrates, env.substrate_kind),
          riders:
            Enum.map(e.vehicle.sim.state.passengers, fn p ->
              %Session.VehicleRider{
                cid: rider_cid(p),
                local_pos: p.local_pos,
                local_yaw_rad: p.local_yaw_rad
              }
            end)
        ]
    )
  end

  @doc "删除、转移或离开视野。"
  def leave_msg(identity, id, reason),
    do: %Session.VehicleLeave{identity: identity, vehicle_id: id, reason: reason}
end
