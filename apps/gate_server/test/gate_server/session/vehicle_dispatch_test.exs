Code.require_file("../../../../scene_server/test/support/scene_fixture.exs", __DIR__)

defmodule GateServer.Session.VehicleDispatchTest do
  use ExUnit.Case, async: false
  alias GateServer.Session.QuicConnection
  alias MmoContracts.Session
  alias SceneServer.Movement.Scene
  import MmoTest.SceneFixture
  setup :start_scene

  @tag :tmp_dir
  test "已鉴权连接经控制流解帧、串行 worker 和真实 Scene 产生可靠回执", ctx do
    path = Path.join(ctx.tmp_dir, "vehicle.log")
    old = Application.fetch_env(:gate_server, :cli_observe_log)

    on_exit(fn ->
      case old do
        {:ok, value} -> Application.put_env(:gate_server, :cli_observe_log, value)
        :error -> Application.delete_env(:gate_server, :cli_observe_log)
      end
    end)

    Application.put_env(:gate_server, :cli_observe_log, path)
    who = identity(1)
    {p, start} = join(ctx, who, 10, "甲", "player")
    ready(ctx, who, p, start)
    owner = self()

    write = fn :ctrl, bytes, _ ->
      send(owner, {:control_frame, IO.iodata_to_binary(bytes)})
      {:ok, IO.iodata_length(bytes)}
    end

    {:ok, base} =
      QuicConnection.init(conn: :test, listener: self(), hello: :unused, quicer_send: write)

    state = %{
      base
      | identity: who,
        player: p,
        cid: 10,
        hello_seen: true,
        route: %{scene_ref: ctx.scene, world_ref: ctx.source},
        purposes: %{1 => :ctrl},
        streams: %{ctrl: %{purpose: 1, buffer: <<>>, started: true}}
    }

    for {id, pending, reason} <- [
          {identity(2), nil, "invalid_session"},
          {who, %{}, "transfer_in_progress"}
        ] do
      assert {:noreply, %{edit_pending: 0, closing: false}} =
               inbound(%{state | pending_transfer: pending}, id)

      assert %Session.VehicleActionResult{
               identity: ^who,
               request_id: 7,
               vehicle_id: 0,
               ok: 0,
               reason: ^reason
             } = result()
    end

    assert Scene.observe_vehicles(ctx.scene).entries == %{}
    assert {:noreply, %{edit_pending: 1, edit_worker: worker} = queued} = inbound(state, who)
    Process.unlink(worker)
    on_exit(fn -> Process.exit(worker, :kill) end)
    assert_receive {:mmo_reliable, ^who, 1, %Session.VehicleActionResult{}} = reply
    assert {:noreply, _} = QuicConnection.handle_info(reply, queued)

    assert %Session.VehicleActionResult{
             identity: ^who,
             request_id: 7,
             vehicle_id: 1,
             action_kind: 0,
             ok: 1,
             reason: "ok"
           } = result()

    assert Scene.observe_vehicles(ctx.scene).entries[1].owner_cid == 10
    assert_receive {:mmo_edit_finished, _, _, _}
    GateServer.CliObserve.flush()
    line = File.read!(path)
    assert line =~ "quic_vehicle.action_result"
    assert line =~ "request_id: 7"
    assert line =~ "vehicle_id: 1"
    assert line =~ "cid: 10"
    IO.puts(line)
  end

  defp inbound(state, id) do
    {:ok, payload} =
      Session.Codec.encode(%Session.VehicleAction{
        identity: id,
        request_id: 7,
        vehicle_id: 0,
        action_kind: 0,
        target_id: "airship",
        surge: 0.0,
        yaw: 0.0,
        heave: 0.0,
        value: 0.0,
        flags: 0
      })

    QuicConnection.handle_info(
      {:quic, <<byte_size(payload)::32, payload::binary>>, :ctrl, %{}},
      state
    )
  end

  defp result do
    assert_receive {:control_frame, <<size::32, payload::binary-size(size)>>}
    assert {:ok, result} = Session.Codec.decode(payload)
    result
  end
end
