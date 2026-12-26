defmodule VoxelRegion.VehicleControlRouterTest do
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog, only: [capture_log: 1]

  alias MmoContracts.Vehicle.{Cell, ControlInput}
  alias VoxelRegion.Vehicle.{ControlRouter, DemoServer, Grid, Propulsion, Simulator}

  @common ~w(port_switch starboard_switch throttle yaw_input emergency_cut deck_surface_ice)a
  @thermal ~w(burner_ignite burner_open)a
  @rotor ~w(rotor_power rotor_collective)a
  @repulsor ~w(repulsor_enable repulsor_gain repulsor_q_scale repulsor_radius_m repulsor_damping)a

  test "五款现有蓝图和临时混合艇按真实硬件生成通道、舵位与分配" do
    for {{:ok, spec}, extra, heave} <- [
          {Grid.qinglan_airship(), @thermal, [:burner_open]},
          {Grid.ironclad_rover(), @thermal, [:burner_open]},
          {Grid.aether_interceptor(), @rotor, [:rotor_collective]},
          {Grid.quad_rotor_skiff(), @rotor, [:rotor_collective]},
          {Grid.mass_repulsor_barge(), @repulsor, [:repulsor_gain]},
          {hybrid(), @thermal ++ @repulsor, [:burner_open, :repulsor_gain]}
        ] do
      profile = Map.fetch!(spec, :control_profile)

      assert [%{id: :helm, kind: :helm, pos: pos, interact_radius_m: 2.5, axes: axes}] =
               profile.stations

      assert pos == spec.helm_pos
      assert Enum.sort(axes) == [:cut, :heave, :surge, :yaw]
      assert Enum.sort(Enum.map(profile.channels, & &1.id)) == Enum.sort(@common ++ extra)

      if spec.kind in [:quad_rotor, :mass_repulsor] do
        refute Enum.any?(profile.channels, &(&1.domain == :electric))
      end

      expected =
        [surge: :throttle, yaw: :yaw_input, cut: :emergency_cut] ++ Enum.map(heave, &{:heave, &1})

      assert Enum.sort(for a <- profile.allocations, do: {a.axis, a.target_channel}) ==
               Enum.sort(expected)

      for {id, role} <- [port_switch: :switch_port, starboard_switch: :switch_starboard] do
        %{pos: {x, y, z}} = Enum.find(spec.cells, &(&1.role == role))
        assert Enum.find(profile.channels, &(&1.id == id)).pos == {x + 0.5, y + 0.5, z + 0.5}
      end
    end
  end

  defp hybrid do
    {:ok, barge} = Grid.mass_repulsor_barge()
    furnace = %Cell{role: :fuel, material: 15, pos: {0, 1, 0}}

    Grid.compile(%{
      id: "hybrid",
      name: "煤炉四柱混合艇",
      kind: :airship,
      cells: [furnace, %Cell{role: :battery, material: 42, pos: {1, 1, 0}} | barge.cells]
    })
  end

  test "混合艇升力请求同时调节两组设备，反装双推保持正偏航力矩" do
    {:ok, hybrid} = hybrid()

    cells =
      Enum.map(hybrid.cells, fn
        %{role: :thruster_port} = c -> %{c | role: :thruster_starboard}
        %{role: :thruster_starboard} = c -> %{c | role: :thruster_port}
        c -> c
      end)

    {:ok, spec} = Grid.compile(%{id: "reversed", name: "反装", kind: :airship, cells: cells})
    crew = Simulator.default_crew(spec)

    r =
      ControlRouter.new(spec)
      |> apply_ok(spec, crew, {:set_channel, "captain", :port_switch, true})
      |> apply_ok(spec, crew, {:set_channel, "captain", :starboard_switch, true})
      |> apply_ok(spec, crew, {:helm_intent, "captain", %{heave: 0.6, yaw: 1.0}})

    assert %{burner_open: 0.6, repulsor_gain: 0.6, yaw_input: -1.0} = r.channel_values
    {_, env} = Propulsion.step(Propulsion.new(spec), input(r, spec), %{})
    assert env.yaw_torque_nm > 0
  end

  test "同一舵位或闸刀不能由多个物理位置冒充同一控件" do
    for role <- [:helm, :switch_port, :switch_starboard] do
      cells = for x <- [0, 6], do: %Cell{role: role, material: 41, pos: {x, 1, 0}}

      assert {:error, :duplicate_control_role} =
               Grid.compile(%{id: "ambiguous", name: "重名控件", kind: :airship, cells: cells})
    end
  end

  test "同侧双推没有偏航，无舵格不凭默认坐标生成驾驶席" do
    cells =
      for {z, role} <- [{-10, :keel}, {1, :thruster_port}, {2, :thruster_starboard}] do
        %Cell{role: role, material: 24, pos: {0, 0, z}}
      end

    {:ok, spec} = Grid.compile(%{id: "one_side", name: "偏置", kind: :airship, cells: cells})
    assert spec.control_profile.stations == []
    assert ControlRouter.new(spec).station_locks == %{}

    assert Enum.sort(Enum.map(spec.control_profile.channels, & &1.id)) == [
             :deck_surface_ice,
             :emergency_cut,
             :throttle
           ]

    refute Enum.any?(spec.control_profile.allocations, &(&1.axis == :yaw))
  end

  test "舵位四轴整笔写入，越权、未知控件和非法值只更新审计" do
    {:ok, spec} = Grid.qinglan_airship()
    crew = Simulator.default_crew(spec)
    intent = %{surge: 0.6, yaw: -0.3, heave: 0.85, cut: false}
    r = apply_ok(ControlRouter.new(spec), spec, crew, {:helm_intent, "captain", intent})

    assert %{throttle: 0.6, yaw_input: -0.3, burner_open: 0.85, emergency_cut: false} =
             r.channel_values

    for {cmd, reason} <- [
          {{:helm_intent, "stoker", intent}, :station_not_held},
          {{:helm_intent, "captain", %{intent | surge: 0.1, heave: 1.2}}, :invalid_value},
          {{:claim_station, "stoker", :helm}, :station_occupied},
          {{:release_station, "stoker", :helm}, :station_not_held},
          {{:claim_station, "captain", :fake}, :unknown_station},
          {{:set_channel, "stoker", :throttle, 0.2}, :station_not_held},
          {{:set_channel, "captain", :unknown, true}, :unknown_channel},
          {{:set_channel, "captain", :burner_open, -1}, :invalid_value},
          {{:set_channel, "captain", :burner_ignite, 1}, :invalid_value}
        ] do
      assert {:error, ^reason, rejected} = ControlRouter.apply_command(r, spec, crew, cmd)
      assert rejected.channel_values == r.channel_values
      assert rejected.station_locks == r.station_locks
      assert %{ok: false, reason: ^reason} = rejected.last_rejection
      assert rejected.last_event == rejected.last_rejection
    end
  end

  test "开关按三维格心含边界判距，司炉员接通左舷即产生实际单侧电流" do
    {:ok, spec} = Grid.qinglan_airship()
    [captain, stoker] = crew = Simulator.default_crew(spec)
    r = apply_ok(ControlRouter.new(spec), spec, crew, {:helm_intent, "captain", %{surge: 0.7}})
    cmd = {:set_channel, "stoker", :port_switch, true}
    near = %{stoker | local_pos: {-2.5, 1.5, 2.1}}

    assert {:error, :out_of_range, _} =
             ControlRouter.apply_command(
               r,
               spec,
               [captain, %{near | local_pos: {-2.5, 1.51, 2.1}}],
               cmd
             )

    assert {:error, :not_onboard, _} =
             ControlRouter.apply_command(r, spec, [captain, %{near | mode: :free_world}], cmd)

    active = apply_ok(r, spec, [captain, near], cmd)
    prop = Propulsion.new(spec, 293.15)
    {_, off} = Propulsion.step(prop, input(r, spec), %{})
    {_, on} = Propulsion.step(prop, input(active, spec), %{})
    assert off.port_current_a == 0.0
    assert on.port_current_a > 0 and on.port_thrust_n > 0
    assert on.starboard_current_a == 0.0
  end

  test "离席、失重和移除释放手握量，保持物理开关和负势担保，副手可接管" do
    {:ok, spec} = Grid.mass_repulsor_barge()
    sim = Simulator.new(spec)
    [captain, stoker] = crew = sim.state.passengers

    r =
      ControlRouter.new(spec)
      |> apply_ok(spec, crew, {:set_channel, "captain", :port_switch, true})
      |> apply_ok(spec, crew, {:set_channel, "captain", :repulsor_enable, true})
      |> apply_ok(spec, crew, {:set_channel, "captain", :repulsor_q_scale, -0.6})
      |> apply_ok(
        spec,
        crew,
        {:helm_intent, "captain", %{heave: 0.8, yaw: 0.4, surge: 0.5, cut: true}}
      )

    walking = %{captain | mode: :walking_deck}

    for passengers <- [
          [walking, stoker],
          [%{captain | mode: :free_world}],
          [%{captain | zero_g_floating: true}],
          [stoker]
        ] do
      idle = ControlRouter.sync_passengers(r, passengers)
      assert idle.station_locks == %{helm: nil}

      assert %{
               yaw_input: +0.0,
               throttle: +0.0,
               emergency_cut: false,
               port_switch: true,
               repulsor_gain: 0.8,
               repulsor_q_scale: -0.6
             } = idle.channel_values

      assert ControlRouter.sync_passengers(idle, crew).station_locks.helm == "captain"
    end

    active = apply_ok(r, spec, crew, {:set_channel, "captain", :emergency_cut, false})
    held = Simulator.step(sim, input(active, spec))
    assert held.state.envelope.attraction_reserve_j > 0
    idle = ControlRouter.sync_passengers(active, [walking, stoker])
    assert Simulator.step(held, input(idle, spec)).state.envelope.attraction_reserve_j > 0
    cmd = {:claim_station, "stoker", :helm}

    assert {:error, :out_of_range, _} =
             ControlRouter.apply_command(idle, spec, [walking, stoker], cmd)

    near = %{stoker | local_pos: spec.helm_pos}
    next = apply_ok(idle, spec, [walking, near], cmd)
    assert next.station_locks.helm == "stoker"

    assert ControlRouter.sync_passengers(next, [captain, %{near | mode: :piloting}]).station_locks.helm ==
             "stoker"

    resized =
      apply_ok(
        next,
        spec,
        [walking, %{near | mode: :piloting}],
        {:set_channel, "stoker", :repulsor_radius_m, 4}
      )

    assert Simulator.step(held, input(resized, spec)).state.controls.repulsor_radius_m == 4.0
  end

  defp input(r, spec), do: ControlRouter.to_control_input(r, spec, %ControlInput{})

  defp apply_ok(router, spec, crew, cmd) do
    assert {:ok, next} = ControlRouter.apply_command(router, spec, crew, cmd)
    next
  end

  test "真实 HTTP 暴露控制面、拒绝原因、接管保持、旧输入与展示逐拍同步" do
    server = start_supervised!({DemoServer, name: nil, port: 0})
    port = DemoServer.port(server)
    profile = request(port, "spec")["control_profile"]
    assert [%{"id" => "helm", "pos" => [_, _, _]}] = profile["stations"]
    assert Enum.any?(profile["allocations"], &(&1["target_channel"] == "yaw_input"))
    assert Enum.any?(profile["channels"], &(&1["id"] == "port_switch" and &1["key_hint"] == "G"))
    state = request(port, "state")
    assert state["station_locks"] == %{"helm" => "captain"}
    assert Map.fetch!(state, "last_control_event") == nil
    assert state["channel_values"]["port_switch"] == false

    switch = %{action: "set_channel", actor_id: "captain", channel_id: "port_switch", value: true}
    assert post(port, switch)["channel_values"]["port_switch"]

    intent = %{
      action: "helm_intent",
      actor_id: "captain",
      surge: 0.6,
      yaw: -0.3,
      heave: 0.85,
      cut: false
    }

    result = post(port, intent)
    assert result["throttle"] == 0.6
    assert result["channel_values"]["burner_open"] == 0.85

    assert result["last_control_event"] == %{
             "ok" => true,
             "actor_id" => "captain",
             "action" => "helm_intent",
             "reason" => nil
           }

    for {cmd, reason} <- [
          {%{switch | actor_id: "stoker", value: false}, "out_of_range"},
          {%{intent | actor_id: "stoker"}, "station_not_held"},
          {%{switch | channel_id: "missing"}, "unknown_channel"},
          {%{intent | yaw: "left"}, "invalid_value"}
        ] do
      log =
        capture_log(fn ->
          assert %{"ok" => false, "reason" => ^reason} = post(port, cmd)["last_control_event"]
        end)

      assert log =~ "vehicle_control_rejected"
      assert log =~ reason
      assert request(port, "state")["channel_values"] == result["channel_values"]
    end

    release = %{action: "release_station", actor_id: "captain", station_id: "helm"}
    released = post(port, release)
    assert next_tick(server, released)["station_locks"] == %{"helm" => nil}
    taken = post(port, %{release | action: "claim_station", actor_id: "stoker"})
    assert next_tick(server, taken)["station_locks"]["helm"] == "stoker"
    assert post(port, %{intent | actor_id: "stoker"})["last_control_event"]["ok"]
    assert post(port, %{action: "reset"})["station_locks"]["helm"] == "captain"
    old = post(port, %{switch_closed: true, burner_lit: true, burner_open: 0.4})

    assert %{
             "port_switch" => true,
             "starboard_switch" => true,
             "burner_ignite" => true,
             "burner_open" => 0.4
           } = old["channel_values"]

    start = post(port, %{action: "select_vehicle", vehicle_id: "quad_rotor_skiff_v1"})
    frame = next_tick(server, start)

    assert %{"rotor_power" => true, "rotor_collective" => 0.92, "port_switch" => true} =
             frame["channel_values"]

    refute Map.has_key?(frame["channel_values"], "burner_ignite")
    direct = post(port, %{switch | actor_id: "stoker", value: false})
    assert direct["last_control_event"]["ok"]
    assert direct["demo_mode"] == "manual"
    assert next_tick(server, direct)["port_switch_closed"] == false
  end

  defp next_tick(server, prev) do
    Enum.find_value(1..50, fn _ ->
      state = DemoServer.get_state(server)

      if state.sim_tick > prev["sim_tick"] do
        Jason.decode!(Jason.encode!(state))
      else
        Process.sleep(5)
        nil
      end
    end) || flunk("等待模拟拍超时")
  end

  defp post(port, cmd), do: request(port, "control", cmd)

  defp request(port, path, params \\ nil) do
    {method, body} = if params, do: {"POST", Jason.encode!(params)}, else: {"GET", ""}
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 2000)

    try do
      :ok =
        :gen_tcp.send(
          socket,
          "#{method} /airship/#{path} HTTP/1.1\r\nHost: localhost\r\nContent-Length: #{byte_size(body)}\r\n\r\n#{body}"
        )

      response =
        Enum.reduce_while(1..64, "", fn _, acc ->
          case :gen_tcp.recv(socket, 0, 2000) do
            {:ok, data} -> {:cont, acc <> data}
            {:error, :closed} -> {:halt, acc}
          end
        end)

      ["HTTP/1.1 200 OK" <> _, json] = String.split(response, "\r\n\r\n", parts: 2)
      Jason.decode!(json)
    after
      :gen_tcp.close(socket)
    end
  end
end
