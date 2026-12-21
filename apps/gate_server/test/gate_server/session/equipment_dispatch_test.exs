Code.require_file("item_case.exs", __DIR__)
Code.require_file("../../../../scene_server/test/support/scene_fixture.exs", __DIR__)

defmodule GateServer.Session.EquipmentDispatchTest do
  use GateServer.Session.ItemCase, async: false
  alias GateServer.Session.{Dispatch, QuicConnection}
  alias MmoContracts.Session
  alias SceneServer.Movement.Player
  import MmoTest.SceneFixture

  setup_all do
    MmoTest.Database.start!()
    :ok
  end

  test "51 查询与 52 操作发布 53 并刷新在线身体", %{state: state, world: world} do
    ctx = start_scene(%{})
    id = identity(1)
    {player, start} = join(ctx, id, 1001, "甲", "player")
    {:ok, conn} = QuicConnection.init(conn: :test_connection, listener: self(), hello: :unused)

    conn = %{
      conn
      | identity: id,
        player: player,
        cid: 1001,
        hello_seen: true,
        route: %{world_ref: world, scene_ref: ctx.scene},
        streams: %{control: %{purpose: 1, buffer: <<>>, started: true}}
    }

    {:ok, bytes} =
      Session.Codec.encode(%Session.Ready{
        identity: id,
        baseline_transaction_seq: start.baseline_transaction_seq,
        collision_revision: start.collision_revision
      })

    {:noreply, conn} =
      QuicConnection.handle_info(
        {:quic, <<byte_size(bytes)::32, bytes::binary>>, :control, %{}},
        conn
      )

    assert_receive {:mmo_reliable, ^id, 1, %Session.EquipmentState{request_id: 0, slots: []}}
    Player.time_probe(player, id, %Session.TimeProbe{request_id: 1, client_send_us: 0})
    tick(ctx)

    st =
      %{state | identity: id, sink: GateServer.Session.Sink.quic(self(), id)}
      |> Map.put(:player, player)

    assert {:ok, _} =
             Dispatch.handle(
               {:equipment_query, %Session.EquipmentQuery{identity: id, request_id: 2}},
               st
             )

    assert_receive {:mmo_reliable, ^id, 1, %Session.EquipmentState{request_id: 2, slots: []}}
    {:ok, a} = st.actor_context_reader.(st)
    {:ok, _} = VoxelRegion.World.craft_item(world, a, %{item_id: 10, slots: [{"lining", 19}]})

    assert_receive {:equipment_invalidated, 1001}

    req = %Session.EquipmentAction{
      identity: id,
      request_id: 3,
      action: 1,
      slot: 5,
      item_id: 10,
      slots_text: "lining=19"
    }

    assert {:ok, _} = Dispatch.handle({:equipment_action, req}, st)

    assert_receive {:mmo_reliable, ^id, 1,
                    %Session.EquipmentState{request_id: 3, ok: 1, slots: [%{slot: 5}]} = reply}

    assert_receive {:equipment_invalidated, 1001}
    {:ok, bytes} = Session.Codec.encode(reply)
    assert {:ok, ^reply} = Session.Codec.decode(bytes)
    assert Player.observe(player).equipment_mods.contact_heat_factor < 1
    assert {:ok, _} = Dispatch.handle({:equipment_action, %{req | slot: 2}}, st)

    assert_receive {:mmo_reliable, ^id, 1,
                    %Session.EquipmentState{ok: 0, reason: "wrong_slot", slots: [%{slot: 5}]}}

    assert {:ok, _} = Dispatch.handle({:equipment_ready, %{request_id: 0}}, st)

    assert_receive {:mmo_reliable, ^id, 1,
                    %Session.EquipmentState{ok: 1, request_id: 0, slots: [%{slot: 5}]}}

    {:ok, _} =
      CharacterServer.Economy.settle(%{
        settlement_id: "give",
        kind: "p2p_trade",
        scene_id: 1,
        transfers: [%{from: 1001, to: 1002, asset: {:item, 10, [{"lining", 19}], 1}}]
      })

    assert_receive {:equipment_invalidated, 1001} = event
    {:noreply, conn} = QuicConnection.handle_info(event, conn)
    worker = conn.edit_worker
    Process.unlink(worker)
    on_exit(fn -> if Process.alive?(worker), do: Process.exit(worker, :kill) end)
    assert_receive {:mmo_reliable, ^id, 1, %Session.ItemInventoryState{items: []}}
    assert_receive {:mmo_reliable, ^id, 1, %Session.EquipmentState{slots: []}}
    assert Player.observe(player).equipment_mods.contact_heat_factor == 1.0

    # 移交期间由目标 Ready 重新查询，旧上下文晚到不得终止 worker。
    assert {:noreply, _} = QuicConnection.handle_info(event, %{conn | pending_transfer: %{}})
    gone = spawn(fn -> :ok end)
    ref = Process.monitor(gone)
    assert_receive {:DOWN, ^ref, :process, ^gone, _}
    {:noreply, _} = QuicConnection.handle_info(event, %{conn | player: gone})
    assert_receive {:mmo_edit_finished, _, _, _}
    assert_receive {:mmo_edit_finished, _, _, _}
    assert Process.alive?(worker)
  end
end
