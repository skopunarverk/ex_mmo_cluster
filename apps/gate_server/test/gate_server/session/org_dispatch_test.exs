defmodule GateServer.Session.OrgDispatchTest do
  use ExUnit.Case, async: false
  alias GateServer.Session.{Dispatch, Sink}
  alias MmoContracts.Session
  alias Session.Codec

  defp frame(msg, kind) do
    assert {:ok, <<255, 1::16, 1, ^kind, _::binary>> = bytes} = Codec.encode(msg)
    assert {:ok, ^msg} = Codec.decode(bytes)
    msg
  end

  test "真实查询和建会回执按序返回会话权威视图" do
    MmoTest.Database.start!()

    DataService.Repo.insert!(%DataService.Schema.Character{
      id: 8107,
      account: 8107,
      name: "协议成员",
      kind: "player"
    })

    id = %Session.Identity{session_epoch: 1, scene_id: 2, scene_epoch: 3}

    state = %{
      identity: id,
      cid: 8107,
      status: :in_scene,
      sink: %Sink{transport: :fake, ref: {self(), make_ref()}, event_prefix: "test"}
    }

    q = %Session.OrgQuery{identity: id, request_id: 51}
    assert {:ok, _} = Dispatch.handle({:org_query, frame(q, 63)}, state)
    assert_receive {:mmo_reliable, _, 1, first}
    assert %Session.OrgView{identity: ^id, request_id: 51, guild_id: 0} = frame(first, 64)

    a = %Session.OrgAction{
      identity: id,
      request_id: 52,
      action: 1,
      target_id: 0,
      secondary_id: 0,
      value: 0,
      text_param: "协议公会"
    }

    assert {:ok, _} = Dispatch.handle({:org_action, frame(a, 65)}, state)
    assert_receive {:mmo_reliable, _, 1, result}

    assert %Session.OrgResult{identity: ^id, request_id: 52, ok: 1, target_id: g} =
             frame(result, 66)

    assert g > 0
    assert_receive {:mmo_reliable, _, 1, view}

    assert %Session.OrgView{
             identity: ^id,
             request_id: 52,
             guild_id: ^g,
             my_permissions_mask: 1023
           } = frame(view, 64)

    assert {:ok, _} = Dispatch.handle({:org_action, frame(%{a | request_id: 53}, 65)}, state)
    assert_receive {:mmo_reliable, _, 1, error}
    assert %Session.OrgResult{ok: 0, request_id: 53} = frame(error, 66)
    alias GateServer.Session.QuicConnection

    conn = %QuicConnection{
      identity: id,
      cid: state.cid,
      route: %{world_ref: nil, scene_ref: nil},
      edit_worker: self()
    }

    assert {:noreply, _} = QuicConnection.handle_info({:mmo_org_changed, id}, conn)
    assert_receive {{:org_query, %Session.OrgQuery{request_id: 0}} = message, ctx, _}
    assert {:ok, _} = Dispatch.handle(message, ctx)
    assert_receive {:mmo_reliable, ^id, 1, pushed}
    assert %Session.OrgView{identity: ^id, request_id: 0, guild_id: ^g} = frame(pushed, 64)

    assert {:noreply, ^conn} =
             QuicConnection.handle_info({:mmo_org_changed, %{id | session_epoch: 10}}, conn)

    refute_received {:mmo_reliable, _, 1, _}
  end
end
