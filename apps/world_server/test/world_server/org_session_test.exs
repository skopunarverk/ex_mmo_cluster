defmodule WorldServer.OrgSessionTest do
  @moduledoc "真实 Session、Player 和治理事务；替代连接、场景装载和移交路由，不推进物理。"
  use ExUnit.Case, async: false
  alias WorldServer.{Session, Orgs}
  alias WorldServer.Org.Wire
  alias SceneServer.Movement.Player
  alias DataService.{Repo, Schema.Character}

  defmodule Route do
    @moduledoc false
    alias SceneServer.Movement.{Scene, CollisionUpdates}
    def leave(_, _, _), do: :ok
    def route(2), do: {:ok, %{scene_ref: :target, scene_epoch: 8}}
    def commit_transfer(_old, _fresh), do: :ok

    def prepare_transfer(_old, fresh, artifact, gate),
      do: join(artifact.ref, fresh, artifact, gate)

    def join({sup, store}, identity, character, gate) do
      config =
        Scene.load_config!(
          Path.expand("../../../../../Voxim/Docs/M1/fixtures/demo-config.json", __DIR__)
        )

      opts = [
        scene: sup,
        gate: gate,
        id: character.id,
        identity: identity,
        epoch: identity.session_epoch,
        kind: 0,
        config: config,
        profile: character.profile,
        updates: CollisionUpdates.new(SceneServer.Native.VoximMovement),
        body_store: {MmoTest.BodyStore, store: store}
      ]

      DynamicSupervisor.start_child(sup, {Player, opts})
    end
  end

  setup do
    MmoTest.Database.start!()
    server = start_supervised!({Session, route_module: Route})
    %{server: server}
  end

  test "组织投递在移交前后只触达当前 Player，连接投递语义不变", %{server: server} do
    cid = 15601
    c = Repo.insert!(%Character{id: cid, account: cid, name: "交接"})
    sup = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
    ref = {sup, start_supervised!({MmoTest.BodyStore, []})}
    route = %{scene_id: 1, scene_epoch: 7, scene_ref: ref}

    {old, {:ok, player}} =
      Session.claim(server, Route, route, %{c | profile: DataService.Orgs.profile(c)})

    refute player == self()
    assert Session.lookup_owners(server, [cid])[cid].pid == self()
    opts = [session_server: server]
    assert {:ok, %{target_id: g}} = Wire.execute_action(cid, 1, %{text_param: "在途"}, opts)
    assert Player.observe(player).profile.guild.id == g
    artifact = %{id: cid, ref: ref, profile: Player.observe(player).profile}
    {:ok, fresh, _, next} = Session.prepare_transfer(server, old, 2, artifact)
    refute next in [player, self()]
    assert :ok = Session.commit_transfer(server, old, fresh, cid)
    assert {:ok, %{target_id: a}} = Wire.execute_action(cid, 2, %{text_param: "千里"}, opts)
    assert Player.observe(next).profile.nation.id == a
    assert Player.observe(player).profile.nation == nil
    assert Session.lookup_owners(server, [cid])[cid].pid == self()
  end

  test "被招募、调职、改权、踢出的目标连接按当前身份收到刷新通知", %{server: server} do
    cid = 15604
    leader = 15603
    Repo.insert!(%Character{id: leader, account: leader, name: "邀请方"})
    c = Repo.insert!(%Character{id: cid, account: cid, name: "接收方"})
    sup = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
    ref = {sup, start_supervised!({MmoTest.BodyStore, []})}
    route = %{scene_id: 1, scene_epoch: 7, scene_ref: ref}

    {id, {:ok, _}} =
      Session.claim(server, Route, route, %{c | profile: DataService.Orgs.profile(c)})

    opts = [session_server: server]
    {:ok, _} = Wire.execute_action(leader, 1, %{text_param: "飞鸿"}, opts)
    {:ok, view} = Wire.query_snapshot(leader)
    builder = Enum.find(view.roles, &(&1.system_key == "builder"))

    for {action, params} <- [
          {5, %{target_id: cid}},
          {8, %{target_id: cid, secondary_id: builder.role_id}},
          {9, %{target_id: builder.role_id, value: 1}},
          {6, %{target_id: cid}}
        ] do
      assert {:ok, _} = Wire.execute_action(leader, action, params, opts)
      assert_receive {:mmo_org_changed, ^id}
    end
  end

  test "查询服务不可用不当成离线，已提交治理不重放", %{server: server} do
    cid = 15602

    assert %{offline: [^cid], failed: []} =
             Orgs.sync_online_members([cid], session_server: server)

    :ok = stop_supervised(Session)

    assert %{offline: [], failed: [{^cid, :session_unavailable}]} =
             Orgs.sync_online_members([cid], session_server: server)

    Repo.insert!(%Character{id: cid, account: cid, name: "断线"})

    assert {:ok, %{target_id: g}} =
             Wire.execute_action(cid, 1, %{text_param: "云雾"}, session_server: server)

    assert DataService.Orgs.profile_by_cid(cid).guild.id == g
  end
end
