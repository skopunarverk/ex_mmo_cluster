defmodule GateServer.Session.SovereigntyDispatchTest do
  @moduledoc "Hello 69 GateServer.Session.Dispatch 国家主权实时查询与动作派发测试（kind 67..70）。"
  use ExUnit.Case, async: true

  alias GateServer.Session.Dispatch
  alias MmoContracts.Session

  defmodule FakeSovWire do
    def query_snapshot(_cid, world_id, opts) do
      send(self(), {:view_opts, opts})

      {:ok,
       %{
         world_id: world_id,
         actor_chain_text: "星海联邦 · 苍鹰团",
         can_declare_war: 1,
         current_utc_hour: 23,
         zones: [
           %{
             zx: 0,
             zz: 0,
             zone_id: 40,
             security_tier: 5,
             sovereign_id: 10,
             tax_bps: 250,
             name: "暮光裂隙 40 区",
             sovereign_name: "星海联邦"
           }
         ],
         hubs: [
           %{
             hub_id: 101,
             zone_id: 40,
             zone_name: "暮光裂隙 40 区",
             alliance_id: 10,
             alliance_name: "星海联邦",
             state: 2,
             fuel_units: 6400,
             base_hourly_fuel: 100,
             effective_hourly_fuel: 150,
             alliance_hub_count: 3,
             vuln_start_utc: 22,
             vuln_end_utc: 2,
             anchor_x: 1280,
             anchor_z: -640,
             can_manage: 1,
             can_contest: 0,
             next_transition_text: "持续生效"
           }
         ],
         wars: [],
         frozen_plots: [],
         vaults: []
       }}
    end

    def execute_action(_cid, 1, %{target_id: 101, amount: 2400}, _opts) do
      {:ok, %{action: :refuel_hub, target_id: 101, balance: 12000}}
    end

    def execute_action(
          701,
          action,
          %{target_id: id, param_a: -2, param_b: 3, text_param: y},
          opts
        )
        when action in 6..9 do
      send(self(), {:dispatched, action, id, y, opts[:world_ref], opts[:world_id]})
      {:ok, %{target_id: id}}
    end

    def execute_action(_, 9, _, _), do: {:error, {:voxel_anchor_failed, :occupied}}

    def execute_action(_cid, 3, _params, _opts) do
      {:error, :declare_war_permission_required}
    end
  end

  test "重摆和单位格操作传递会话世界、坐标与持有类型，成功刷新视图" do
    state = %{base_state() | world_ref: self()}
    world = self()

    for {action, id, y} <- [{6, 81, "-4"}, {7, 0, ""}, {8, 1, ""}, {9, 40, "12"}] do
      request = %Session.SovereigntyAction{
        identity: state.identity,
        request_id: action,
        world_id: "qinglan",
        action: action,
        target_id: id,
        param_a: -2,
        param_b: 3,
        amount: 0,
        text_param: y
      }

      assert {:ok, _} = Dispatch.handle({:sovereignty_action, request}, state)
      assert_receive {:dispatched, ^action, ^id, ^y, ^world, "qinglan"}
      assert_receive {:view_opts, view}
      if action in [7, 8], do: assert({view[:zone_x], view[:zone_z]} == {-2, 3})
      if action == 9, do: assert({view[:zone_x], view[:zone_z]} == {-1, 0})

      assert_receive {:mmo_reliable, _, 1,
                      %Session.SovereigntyResult{action: ^action, ok: 1, target_id: ^id}}

      assert_receive {:mmo_reliable, _, 1, %Session.SovereigntyView{request_id: ^action}}
    end
  end

  test "实体落点失败返回稳定原因，无成功视图" do
    state = base_state()

    req = %Session.SovereigntyAction{
      identity: state.identity,
      request_id: 998,
      world_id: "qinglan",
      action: 9,
      target_id: 40,
      amount: 0,
      param_a: 4000,
      param_b: 7,
      text_param: ""
    }

    assert {:ok, _} = Dispatch.handle({:sovereignty_action, req}, state)

    assert_receive {:mmo_reliable, _, 1,
                    %Session.SovereigntyResult{ok: 0, reason: "voxel_anchor_failed:occupied"}}

    refute_received {:view_opts, _}
  end

  defp base_state do
    id = %Session.Identity{session_epoch: 1, scene_id: 1, scene_epoch: 1}

    %{
      status: :in_scene,
      cid: 701,
      identity: id,
      sink: %GateServer.Session.Sink{
        transport: :fake,
        ref: {self(), make_ref()},
        event_prefix: "test"
      },
      sovereignty_wire_mod: FakeSovWire,
      scene: nil,
      scene_ref: nil,
      world_ref: nil
    }
  end

  test "SovereigntyQuery 下推权威 SovereigntyView；SovereigntyAction 成功推回执+刷新视图，越权返回显式错误" do
    state = base_state()

    q = %Session.SovereigntyQuery{
      identity: state.identity,
      request_id: 71,
      world_id: "qinglan",
      zone_x: 0,
      zone_z: 0,
      radius_units: 4
    }

    assert {:ok, _} = Dispatch.handle({:sovereignty_query, q}, state)

    assert_receive {:mmo_reliable, _, 1,
                    %Session.SovereigntyView{
                      request_id: 71,
                      world_id: "qinglan",
                      actor_chain_text: "星海联邦 · 苍鹰团",
                      zones: [%{zone_id: 40}],
                      hubs: [%{hub_id: 101, effective_hourly_fuel: 150}]
                    }}

    refuel = %Session.SovereigntyAction{
      identity: state.identity,
      request_id: 72,
      world_id: "qinglan",
      action: 1,
      target_id: 101,
      amount: 2400,
      param_a: 0,
      param_b: 0,
      text_param: ""
    }

    assert {:ok, _} = Dispatch.handle({:sovereignty_action, refuel}, state)

    assert_receive {:mmo_reliable, _, 1,
                    %Session.SovereigntyResult{
                      request_id: 72,
                      ok: 1,
                      action: 1,
                      reason: "ok",
                      target_id: 101,
                      balance: 12000
                    }}

    assert_receive {:mmo_reliable, _, 1, %Session.SovereigntyView{request_id: 72}}

    denied = %Session.SovereigntyAction{
      identity: state.identity,
      request_id: 73,
      world_id: "qinglan",
      action: 3,
      target_id: 19,
      amount: 5000,
      param_a: 0,
      param_b: 0,
      text_param: "qinglan"
    }

    assert {:ok, _} = Dispatch.handle({:sovereignty_action, denied}, state)

    assert_receive {:mmo_reliable, _, 1,
                    %Session.SovereigntyResult{
                      request_id: 73,
                      ok: 0,
                      action: 3,
                      reason: "declare_war_permission_required"
                    }}
  end
end

Code.require_file("../../../../voxel_region/test/support/world_fixtures.exs", __DIR__)

defmodule GateServer.Session.SovereigntyAnchorTest do
  @moduledoc "动作 9 实际派发到主权监督树和空地形 World，仅以进程邮箱替代控制流传输。"
  use ExUnit.Case, async: false
  alias MmoContracts.Session
  alias WorldServer.Sovereignty
  alias VoxelRegion.World

  @tag :tmp_dir
  test "锚定回执关联新核心的在线快照和实际体素", %{tmp_dir: root} do
    MmoTest.Database.start!()
    cid = 71209

    {:ok, _} =
      DataService.Repo.insert(%DataService.Schema.Character{
        id: cid,
        name: "锚定测试",
        kind: "player",
        account: cid
      })

    {:ok, alliance} = DataService.Orgs.ensure_alliance("锚定联盟")
    {:ok, guild} = DataService.Orgs.ensure_guild("锚定公会", alliance.id)
    {:ok, _} = DataService.Orgs.join(cid, guild.id, role: "leader")

    world =
      start_supervised!(
        {World,
         name: nil,
         root: root,
         source: VoxelRegion.TestSupport.Source,
         observer: self(),
         log: VoxelRegion.OverlayLog.File,
         voxel_edit_guard_fn: &WorldServer.SovereigntyHub.guard_voxel_edits/3,
         on_voxels_committed_fn: &Sovereignty.Supervisor.voxels_committed/4}
      )

    start_supervised!(
      {Sovereignty.Supervisor, auto_tick_ms: :disabled, world_resolver: fn "qinglan" -> world end}
    )

    {:ok, _} =
      Sovereignty.seed_zone_with_cells(
        %{
          world_id: "qinglan",
          zone_id: 809,
          name: "锚定分区",
          sovereign_id: nil,
          security_tier: :null_sec,
          tax_bps: 0
        },
        [{0, 0}]
      )

    identity = %Session.Identity{session_epoch: 1, scene_id: 1, scene_epoch: 1}

    state = %{
      status: :in_scene,
      cid: cid,
      identity: identity,
      scene: nil,
      scene_ref: nil,
      world_ref: world,
      world_id: "qinglan",
      sink: %GateServer.Session.Sink{
        transport: :fake,
        ref: {self(), make_ref()},
        event_prefix: "test"
      }
    }

    req = %Session.SovereigntyAction{
      identity: identity,
      request_id: 91,
      action: 9,
      world_id: "qinglan",
      target_id: 809,
      amount: 0,
      param_a: 6,
      param_b: 7,
      text_param: ""
    }

    assert {:ok, _} = GateServer.Session.Dispatch.handle({:sovereignty_action, req}, state)

    assert_receive {:mmo_reliable, _, 1,
                    %Session.SovereigntyResult{action: 9, ok: 1, target_id: id}}

    assert_receive {:mmo_reliable, _, 1,
                    %Session.SovereigntyView{
                      request_id: 91,
                      hubs: [
                        %{
                          hub_id: ^id,
                          zone_id: 809,
                          base_hourly_fuel: 25,
                          anchor_x: 6,
                          anchor_z: 7
                        }
                        | _
                      ]
                    } = view}

    assert {:ok, bytes} = Session.Codec.encode(view)
    assert {:ok, ^view} = Session.Codec.decode(bytes)
    payload = VoxelRegion.TestSupport.payload(world, 0, {0, 0, 0})

    assert MmoContracts.Voxel.Payload.material(payload, {7, 1, 8}) ==
             MmoContracts.SovereigntyHub.core_voxel_material()
  end
end
