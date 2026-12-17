defmodule SceneServer.Mob.ActionCueTest do
  use ExUnit.Case, async: true
  @moduletag :t0
  alias MmoContracts.{Movement, Session}
  alias SceneServer.Movement.Replication

  test "同一模拟拍内，进入、动作、离开和重入在控制流按序投递" do
    rep = start_supervised!({Replication, sink: Session.Outbound})
    who = %Session.Identity{session_epoch: 1, scene_id: 2, scene_epoch: 3}

    state = %Session.State{
      position: {0.0, 0.0, 0.0},
      velocity: {0.0, 0.0, 0.0},
      grounded: 1,
      yaw: 0
    }

    observer = %{
      identity: who,
      entity_id: 1,
      entity_epoch: 1,
      player_pid: self(),
      active: true,
      simulation_tick: 42,
      state: state
    }

    mob = %{
      identity: %{who | session_epoch: 2},
      entity_id: 99,
      entity_epoch: 7,
      kind: 2,
      life_generation: 1,
      body_status: 0,
      simulation_tick: 42,
      collision_revision: 1,
      state: %{state | position: {1.0, 0.0, 0.0}}
    }

    cue = %Movement.ActionCue{
      identity: nil,
      server_tick: 42,
      entity_id: 99,
      entity_epoch: 7,
      life_generation: 1,
      cue_seq: 1,
      action_id: "attack",
      phase: 1,
      duration_ms: 300
    }

    Replication.join(rep, who, 1, 1, self(), self())
    Replication.result(rep, observer)
    Replication.put_targets(rep, [mob])
    Replication.publish(rep, 42)
    Replication.broadcast_action_cue(rep, cue)
    Replication.put_targets(rep, [])
    Replication.publish(rep, 42)
    Replication.broadcast_action_cue(rep, %{cue | phase: 3, cue_seq: 2, duration_ms: 0})
    Replication.put_targets(rep, [mob])
    Replication.publish(rep, 42)
    Replication.observe(rep)

    # 按实际投递顺序取出，不能用选择性接收按消息类型重排。
    packets =
      for _ <- 1..4 do
        assert_received {:mmo_reliable, ^who, purpose, message}
        {purpose, message}
      end

    assert [
             {1, %Session.EntityEnter{entity_id: 99, server_tick: 42, interest_generation: 1}},
             {1, %Movement.ActionCue{identity: ^who, entity_id: 99, server_tick: 42, cue_seq: 1}},
             {1, %Session.EntityLeave{entity_id: 99, server_tick: 42, interest_generation: 1}},
             {1, %Session.EntityEnter{entity_id: 99, server_tick: 42, interest_generation: 2}}
           ] = packets

    refute_received {:mmo_reliable, ^who, _, _}
  end
end
