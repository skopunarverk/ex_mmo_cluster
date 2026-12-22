Code.require_file("../../support/scene_fixture.exs", __DIR__)

defmodule SceneServer.Movement.Phase4CombatLegalityAndLingerTest do
  use ExUnit.Case, async: false
  import MmoTest.SceneFixture

  alias MmoTest.SceneFixture.{Clock, Source}
  alias SceneServer.Movement.{Player, Scene}

  defp start_sovereignty_scene do
    ctx = start_scene(%{})

    # 重启一个带正式 combat_policy="sovereignty"（无 test_combat_bounds_m）的 Scene 验证正式分区范围。
    config =
      ctx.config
      |> Map.delete("test_combat_bounds_m")
      |> Map.put("combat_policy", "sovereignty")

    clock = :atomics.new(1, signed: true)

    scene =
      start_supervised!(
        {Scene,
         [
           scene_id: 41,
           scene_epoch: 1,
           world_ref: ctx.source,
           world_api: Source,
           config: config,
           clock: {Clock, clock},
           body_store: {MmoTest.BodyStore, store: ctx.store}
         ]},
        id: :phase4_scene
      )

    await(fn -> Scene.observe(scene).initialized end)
    %{ctx | scene: scene, clock: clock, config: config}
  end

  defp join_ready_player(ctx, epoch, cid, extra_cfg \\ %{}) do
    who = %MmoContracts.Session.Identity{session_epoch: epoch, scene_id: 41, scene_epoch: 1}
    {player, start} = join(ctx, who, cid, "p#{cid}", 0)
    ready(ctx, who, player, start)

    if extra_cfg != %{} do
      :sys.replace_state(player, fn s -> %{s | config: Map.merge(s.config, extra_cfg)} end)
    end

    {who, player}
  end

  test "正式 combat_policy=sovereignty 跨 512 米接缝仍服从主权" do
    ctx = start_sovereignty_scene()
    {_who, player} = join_ready_player(ctx, 1, 1000)
    state = :sys.get_state(player)
    scope = state.config.combat_scope
    assert scope == :sovereignty
    a = {511.8, 2, 0}
    b = {512.2, 2, 0}
    law = %{zone: %{security_tier: :null_sec}, attacker: %{}, victim: %{kind: :beast}}
    assert {:ok, %{reason: :wildlife}} = MmoContracts.Harm.evaluate_harm(scope, a, b, law)
    refute MmoContracts.Harm.permitted?({{0, 0, -1}, {512, 5, 1}}, a, b)
    refute MmoContracts.Harm.permitted?(nil, a, b)
    refute MmoContracts.Harm.permitted?(scope, a, b, nil)
    raw = ctx.config |> Map.drop(["combat_policy", "test_combat_bounds_m", "combat_bounds_m"])

    closed =
      start_supervised!(
        {Scene,
         [
           scene_id: 42,
           scene_epoch: 1,
           world_ref: ctx.source,
           world_api: Source,
           config: raw,
           clock: {Clock, ctx.clock},
           body_store: {MmoTest.BodyStore, store: ctx.store}
         ]},
        id: :closed
      )

    assert :sys.get_state(closed).config.combat_scope == nil
  end

  test "CombatAccess.evaluate 保留完整犯罪判词并通过 enforcement_sink 通知执法，城区阻断外源热且仅放行持案卫兵" do
    ctx = start_sovereignty_scene()
    test_pid = self()

    # 1. 高安犯罪：命中成功同时将完整 :crime 判词与 effects 透传给 enforcement_sink
    high_sec_resolver = fn actor, target ->
      %{
        zone: %{security_tier: :high_sec, sovereign_id: 10},
        attacker: %{kind: actor.controller, cid: actor.cid, nation_id: 10},
        victim: %{kind: target.kind, id: target.id, nation_id: 20, zone_reputation: 0}
      }
    end

    {_who, player} =
      join_ready_player(ctx, 2, 1001, %{
        legality_resolver: high_sec_resolver,
        enforcement_sink: fn payload -> send(test_pid, {:crime_reported, payload}) end
      })

    {:ok, hctx} = GenServer.call(player, {:hit_context, nil})

    hit = %{
      key: {:p4_crime, 1},
      actor: %{
        cid: 2002,
        controller: :player,
        identity: %MmoContracts.Session.Identity{
          session_epoch: 2002,
          scene_id: 41,
          scene_epoch: 1
        },
        life_generation: 1,
        position: hctx.position
      },
      target: hctx,
      part: :torso,
      request_id: 1,
      impact: %{energy_j: 450.0, impulse_ns: 0.0, contact_kind: :blunt}
    }

    assert {:ok, receipt} = GenServer.call(player, {:receive_effect, hit})
    assert receipt.legality.reason == :crime
    assert receipt.legality.effects.flag == :criminal
    assert receipt.legality.effects.notify_guards == true

    assert_receive {:crime_reported,
                    %{
                      source_id: 2002,
                      target_id: 1001,
                      reason: :crime,
                      effects: %{flag: :criminal, notify_guards: true, zone_sovereign_id: 10}
                    }},
                   1_000

    # 2. 切换为城区安全区：玩家/野兽/无案 NPC 全被拦截，外源热注入也被阻断（已有外伤不洗伤），持案卫兵获放行
    city_resolver = fn actor, target ->
      %{
        zone: %{security_tier: :city, sovereign_id: 10},
        attacker: %{kind: actor.controller, cid: actor.cid},
        victim: %{kind: target.kind, id: target.id},
        guard_enforcing?: Map.get(actor, :enforcing_target_id) == target.id
      }
    end

    :sys.replace_state(player, fn s ->
      %{s | config: Map.put(s.config, :legality_resolver, city_resolver)}
    end)

    assert {:error, :combat_not_permitted} =
             GenServer.call(player, {:receive_effect, %{hit | key: {:p4_city_player, 2}}})

    beast_hit = %{hit | key: {:p4_city_beast, 3}, actor: %{hit.actor | controller: :beast}}
    assert {:error, :combat_not_permitted} = GenServer.call(player, {:receive_effect, beast_hit})

    # 外源热（同产权上下层火源/熔岩）在城区被阻断，body_exchange_j 零增量且已有外伤保留
    before_state = :sys.get_state(player)

    send(
      player,
      {:body_heat,
       %{
         seq: 99,
         q_j: 25_000.0,
         tissue_j: 25_000.0,
         max_contact_k: 900.0,
         sole_k: 900.0,
         immersed: 0.0
       }}
    )

    _ = Player.observe(player)
    after_state = :sys.get_state(player)
    assert after_state.body_exchange_j == before_state.body_exchange_j
    assert after_state.body.traumas == before_state.body.traumas

    # 持真实执法案件的卫兵 NPC 在城区获放行
    guard_hit = %{
      hit
      | key: {:p4_city_guard, 4},
        actor: Map.merge(hit.actor, %{cid: 9001, controller: :npc, enforcing_target_id: 1001})
    }

    assert {:ok, guard_receipt} = GenServer.call(player, {:receive_effect, guard_hit})
    assert guard_receipt.legality.reason == :npc_enforcement
  end

  test "12 秒有效敌对战斗留场：断线保留唯一可受击身体、重连接管同一生命、超时自动离场" do
    ctx = start_sovereignty_scene()

    # 1. 未交战断线：立即离场
    {idle_who, idle_player} = join_ready_player(ctx, 3, 3001)
    assert :ok = Scene.disconnect(ctx.scene, idle_who)
    refute Process.alive?(idle_player)

    # 2. 受击进入 12s 战斗留场窗口 -> 断线后保留唯一 Player，可继续受击且零崩溃，重连接管同一生命
    null_resolver = fn actor, target ->
      %{
        zone: %{security_tier: :null_sec, sovereign_id: nil},
        attacker: %{kind: actor.controller, cid: actor.cid},
        victim: %{kind: target.kind, id: target.id}
      }
    end

    {combat_who, player} = join_ready_player(ctx, 4, 3002, %{legality_resolver: null_resolver})
    {:ok, hctx} = GenServer.call(player, {:hit_context, nil})
    orig_life_gen = hctx.life_generation

    hit = %{
      key: {:p4_linger, 1},
      actor: %{
        cid: 4001,
        controller: :player,
        identity: %MmoContracts.Session.Identity{
          session_epoch: 4001,
          scene_id: 41,
          scene_epoch: 1
        },
        life_generation: 1,
        position: hctx.position
      },
      target: hctx,
      part: :torso,
      request_id: 10,
      impact: %{energy_j: 400.0, impulse_ns: 0.0, contact_kind: :blunt}
    }

    assert {:ok, _} = GenServer.call(player, {:receive_effect, hit})

    # 断线 -> 进入 12s (720 拍) 留场
    assert {:ok, :lingering, remaining} = Scene.disconnect(ctx.scene, combat_who)
    assert remaining == 720
    assert Process.alive?(player)

    for _ <- 1..5, do: tick(ctx)
    expiry = :sys.get_state(player).detached_linger_until_tick
    # 留场期间仍可被二次命中且不因 gate=nil 崩溃
    assert {:ok, r2} = GenServer.call(player, {:receive_effect, %{hit | key: {:p4_linger, 2}}})
    assert r2.target_life == orig_life_gen
    assert :sys.get_state(player).detached_linger_until_tick == expiry + 5

    # 重连接管同一生命
    assert {:error, :stale_owner} = Scene.reattach_linger(ctx.scene, {3002, combat_who}, self())

    assert {:ok, %{life_generation: ^orig_life_gen}} =
             Scene.reattach_linger(ctx.scene, combat_who, self())

    # 再次断线并推进满 720 拍 -> 自动过期离场
    assert {:ok, :lingering, _} = Scene.disconnect(ctx.scene, combat_who)

    for _ <- 1..719 do
      tick(ctx)
    end

    assert :sys.get_state(player).simulation_tick ==
             :sys.get_state(player).detached_linger_until_tick - 1

    tick(ctx)
    await(fn -> not Process.alive?(player) end)
  end

  test "已退出的 Player 不能击穿场景的断开与重接", _ do
    pid = spawn(fn -> :ok end)
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, _, _, _}
    assert {:ok, :not_in_combat} = Player.begin_disconnect_linger(pid)
    assert {:error, :not_lingering} = Player.reattach_linger(pid, self())
  end
end
