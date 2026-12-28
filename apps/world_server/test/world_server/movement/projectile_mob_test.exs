Code.require_file("../../../../scene_server/test/support/scene_fixture.exs", __DIR__)

defmodule WorldServer.Movement.ProjectileMobTest do
  use ExUnit.Case, async: false
  import MmoTest.SceneFixture
  alias MmoTest.SceneFixture.{Clock, Source}
  alias SceneServer.Movement.{Player, Scene}
  alias WorldServer.Movement.Projectile
  alias VoxelRegion.World.Projectiles
  @moduletag :t0
  @moduletag capture_log: true
  defmodule Fixed do
    def now(us), do: us
  end

  setup tags do
    base = start_scene(tags)

    config =
      if tags[:closed],
        do: base.config,
        else: Map.put(base.config, "test_combat_bounds_m", [[-20, -20, -20], [20, 20, 20]])

    config =
      if tags[:rear], do: Map.put(config, "spawn_probes_m", [[8.0, 10.0, 2.0]]), else: config

    clock = :atomics.new(1, [])

    env = %{
      protected_fn: fn _ -> false end,
      occluded_fn: fn _, _ -> false end,
      grid_fn: fn {_, y, _} -> if y == 0, do: :solid, else: :open end
    }

    scene =
      start_supervised!(
        {Scene,
         [
           scene_id: 2,
           scene_epoch: 7,
           world_api: Source,
           world_ref: base.source,
           clock: {Clock, clock},
           config: config,
           corpse_retain_ms: 100,
           mob_env: env,
           body_store: {MmoTest.BodyStore, store: base.store}
         ]},
        id: :combat
      )

    await(fn -> Scene.observe(scene).initialized end)
    old = Application.fetch_env(:world_server, :movement_routes)

    on_exit(fn ->
      case old do
        :error -> Application.delete_env(:world_server, :movement_routes)
        {:ok, v} -> Application.put_env(:world_server, :movement_routes, v)
      end
    end)

    Application.put_env(:world_server, :movement_routes, %{
      2 => %{scene_ref: scene, world_ref: base.source, scene_epoch: 7}
    })

    c = %{scene: scene, clock: clock}
    who = %{identity(77) | scene_id: 2}
    {p, start} = join(c, who, 20, "甲", "player")
    ready(c, who, p, start)
    unless tags[:rear], do: {:ok, 1} = Scene.spawn_mob(scene, :wolf, {6.0, 1.0, 2.0})
    for _ <- 1..32, do: tick(c)
    await(fn -> Enum.any?(Scene.observe(scene).characters, & &1.active) end)
    for _ <- 1..2, do: tick(c)
    await(fn -> Scene.observe_mobs(scene).server_tick == 36 end)
    {:ok, a} = Player.hit_context(p)
    actor = %{cid: 20, identity: who, life_generation: a.life_generation, position: a.position}

    Map.merge(c, %{
      config: config,
      base: base,
      env: env,
      actor: actor,
      # 第 36 拍步末为第 37 拍步首，采样最后 12 个实步。
      t0_us: start.timeline_origin_us + div(25 * 1_000_000, 60),
      epoch: start.entity_epoch,
      p: p
    })
  end

  defp sample(c, actor) do
    shot = %{
      projectile_source: actor,
      origin: {3.0, 1.5, 2.0},
      velocity: {20.0, 0.0, 0.0},
      t0_us: c.t0_us,
      age_s: 0.0,
      massless: true,
      radius_m: 0.1
    }

    [{_, _, result}] =
      Projectile.poll(
        [{{12, 0}, shot}],
        {Fixed, c.t0_us + 200_000 - MmoContracts.ServerTime.server_us({Fixed, 0})}
      )

    result
  end

  defp hit(c, actor, q) do
    assert {:sample, _, actor, {frac, target}, _, _} = sample(c, actor)
    assert frac > 0 and frac < 1 and target.identity.mob
    frozen = Map.take(target, [:id, :identity, :life_generation, :position, :velocity])

    Projectiles.receipt(%{
      key: {7, 12, 0},
      actor: actor,
      target: frozen,
      q_mj: q * 1000,
      position: target.position
    })
  end

  @world %{kind: :world, cid: 0, identity: nil, life_generation: 0, position: {3.0, 1.5, 2.0}}
  test "火球扫掠、冻结重投、真实实体威胁与玩家收据", c do
    assert {:ok, [p]} = Scene.tool_candidates(c.scene)
    assert p == c.p
    h = hit(c, c.actor, 150_000)
    assert h.actor.entity_epoch == c.epoch
    {:ok, before} = Scene.observe_mob(c.scene, 1)
    assert {:ok, r} = Projectile.deliver(h)
    assert {:ok, ^r} = Projectile.deliver(h)
    {:ok, after_hit} = Scene.observe_mob(c.scene, 1)
    assert_in_delta after_hit.skin_k - before.skin_k, 15.0, 0.001
    assert [{key, _}] = after_hit.threat_top
    assert key == {20, c.epoch, c.actor.life_generation}
    assert :ok = Projectile.notify(h, 101)

    assert_receive {:mmo_reliable, _, _,
                    %MmoContracts.Session.ProjectileHit{world_seq: 101, target_id: id}}

    assert id == h.target.id
    for _ <- 1..6, do: tick(c)
    await(fn -> Scene.observe_mobs(c.scene).server_tick == 42 end)
    assert {:ok, %{burn_dose: dose}} = Scene.observe_mob(c.scene, 1)
    assert dose > 0

    # 同代热致死保留重投窗口，退休后即使重放冻结交付也必须拒绝。
    lethal = %{h | key: {7, 13, 0}, q_j: 300_000.0}
    assert {:ok, r} = Projectile.deliver(lethal)
    for _ <- 1..6, do: tick(c)
    await(fn -> Scene.observe_mobs(c.scene).server_tick == 48 end)
    assert {:ok, %{body_status: :dead, died_at_ms: 800}} = Scene.observe_mob(c.scene, 1)

    assert_receive {:mmo_reliable, _, _,
                    %MmoContracts.Session.ToolState{target_id: ^id, source_id: 0, life: 0}}

    assert {:error, :no_target} =
             Projectile.track_target(nil, c.actor, id, h.target.life_generation)

    assert {:error, :dead} = Projectile.deliver(%{lethal | key: {7, 14, 0}})
    assert {:ok, ^r} = Projectile.deliver(lethal)
    for _ <- 1..6, do: tick(c)
    await(fn -> Scene.observe_mobs(c.scene).server_tick == 54 end)
    assert {:error, :not_found} = Projectile.deliver(lethal)
  end

  test "世界源热和机械作用同键生效，爆发消耗物种质量，均不伪造玩家", c do
    h = hit(c, @world, 10_000)
    # 狼的 E50 对应 49% 损伤，原 60 J 在 Hill 最低伤害阈值以下。
    e50 = SceneServer.Mob.Species.fetch!(:wolf).toughness_j
    h = Map.put(h, :mechanical, %{energy_j: e50, part: :torso, contact_kind: :blunt})
    assert {:ok, r} = Projectile.deliver(h)
    assert {:ok, ^r} = Projectile.deliver(h)
    assert :ok = Projectile.notify(h, 9)
    assert {:ok, %{life: 51, threat_top: [], skin_k: k}} = Scene.observe_mob(c.scene, 1)
    assert_in_delta k, 309.5, 0.001
    candidates = Projectile.burst_candidates()

    {plan, _} =
      VoxelRegion.Magic.Momentum.burst_targets(
        h.position,
        1.0,
        200_000,
        candidates,
        fn _, _, _, s -> {false, s} end,
        nil,
        mech_budget_mj: 120_000
      )

    assert [d] = plan.deliveries

    burst = %{
      key: {:burst_shockwave, 7, {12, 0}, d.target.id},
      actor: %{cid: 20, position: h.position, identity: nil},
      target: d.target,
      energy_j: d.energy_j,
      impulse_ns: d.impulse_ns,
      source_kind: 0
    }

    assert {:ok, _} = Projectile.deliver(burst)
    assert {:ok, %{life: life, threat_top: []}} = Scene.observe_mob(c.scene, 1)

    assert d.energy_j > 0
    # 该预算给狼的冲击低于最小创伤深度，热与机械同键已各结算一次。
    assert d.energy_j < e50 / 14
    assert life == 51
  end

  @tag rear: true
  test "同轮前区缺样不会穿透狼命中后方玩家，独立弹道照常结算", c do
    front_clock = :atomics.new(1, [])

    front =
      start_supervised!(
        {Scene,
         [
           scene_id: 1,
           scene_epoch: 7,
           world_api: Source,
           world_ref: c.base.source,
           clock: {Clock, front_clock},
           config: c.config,
           mob_env: c.env,
           body_store: {MmoTest.BodyStore, store: c.base.store}
         ]},
        id: :front
      )

    await(fn -> Scene.observe(front).initialized end)
    {:ok, 1} = Scene.spawn_mob(front, :wolf, {5, 1, 2})
    # 前区无本地玩家，逐个 AI 步用公开嘲讽入口让狼参与真实步进。
    for i <- 1..36 do
      if rem(i, 6) == 0,
        do:
          :ok = Scene.taunt_mob(front, 1, {20, c.epoch, c.actor.life_generation}, {8, 1, 2}, 500)

      tick(%{scene: front, clock: front_clock})
      if rem(i, 6) == 0, do: await(fn -> Scene.observe_mobs(front).server_tick == i end)
    end

    {:ok, [{:mob, pid, 1}]} = Scene.combat_targets(front)

    Application.put_env(:world_server, :movement_routes, %{
      1 => %{scene_ref: front, bounds: {{0, 0, 0}, {6, 5, 6}}},
      2 => %{scene_ref: c.scene}
    })

    shot = %{
      projectile_source: @world,
      origin: {3, 1.5, 2},
      velocity: {30, 0, 0},
      age_s: 0.0,
      t0_us: c.t0_us,
      radius_m: 0.1,
      massless: true
    }

    clock = {Fixed, c.t0_us + 200_000 - MmoContracts.ServerTime.server_us({Fixed, 0})}

    assert [{_, _, {:sample, _, _, {_, %{identity: %{mob: true}}}, _, _}}] =
             Projectile.poll([{1, shot}], clock)

    healthy = %{shot | origin: {7, 1.5, 2}}
    :ok = :sys.suspend(pid)

    try do
      [a, b, d, other] = Projectile.poll([{1, shot}, {2, shot}, {3, shot}, {4, healthy}], clock)
      for result <- [a, b, d], do: assert({_, _, {:sample, +0.0, _, nil, _, []}} = result)
      assert {4, _, {:sample, _, _, {_, %{id: 20}}, _, _}} = other
      assert [%{id: 20}] = Projectile.burst_candidates()
    after
      :sys.resume(pid)
    end

    # 本轮缺样与 Scene 已确认撤下全部野怪是两个独立状态。
    GenServer.stop(pid)
    await(fn -> Scene.combat_targets(front) == {:ok, []} end)

    Application.put_env(:world_server, :movement_routes, %{
      1 => %{scene_ref: front},
      2 => %{scene_ref: c.scene}
    })

    for i <- 1..2 do
      assert [{^i, _, {:sample, age, _, {_, %{id: 20}}, _, _}}] =
               Projectile.poll([{i, shot}], clock)

      assert age > 0
    end
  end

  test "冻结命中超时与 owner 退出均要求重投，恢复时排队请求已失效", c do
    h = hit(c, @world, 100_000)
    stale = update_in(h.target.life_generation, &(&1 + 1))
    assert {:error, :stale_life_generation} = Projectile.deliver(stale)
    {:ok, [_, {:mob, pid, 1}]} = Scene.combat_targets(c.scene)
    {:ok, before} = Scene.observe_mob(c.scene, 1)

    burst = %{
      key: {:burst_shockwave, 7, {12, 0}, h.target.id},
      actor: %{cid: 0, position: h.actor.position, identity: nil},
      target: h.target,
      energy_j: 60.0,
      impulse_ns: {1.0, 0.0, 0.0},
      source_kind: 0
    }

    :ok = :sys.suspend(pid)

    try do
      assert {:retry, :target_unavailable} = Projectile.deliver(h)
      assert {:error, :target_unavailable} = Projectile.deliver(burst)
    after
      :sys.resume(pid)
    end

    assert {:ok, ^before} = Scene.observe_mob(c.scene, 1)
    GenServer.stop(pid)
    assert {:retry, :target_unavailable} = Projectile.deliver(h)
    assert {:error, :target_unavailable} = Projectile.deliver(burst)
    await(fn -> Scene.combat_targets(c.scene) == {:ok, [c.p]} end)
    assert {:sample, age, _, nil, _, [%{id: 20}]} = sample(c, @world)
    assert age > 0
  end

  test "同一生命发射后跨区换会话，按实体纪元拉仇恨并通知当前会话", c do
    old = %{c.actor.identity | scene_id: 1, session_epoch: 11}
    h = hit(c, %{c.actor | identity: old}, 150_000)
    assert {:ok, _} = Projectile.deliver(h)
    assert {:ok, %{threat_top: [{key, _}]}} = Scene.observe_mob(c.scene, 1)
    assert key == {20, c.epoch, c.actor.life_generation}
    assert :ok = Projectile.notify(h, 102)
    assert_receive {:mmo_reliable, who, _, %MmoContracts.Session.ProjectileHit{world_seq: 102}}
    assert who == c.actor.identity

    assert hit(c, Map.merge(c.actor, %{identity: old, entity_epoch: 99}), 50).actor.entity_epoch ==
             99
  end

  test "未参与步进的休眠野怪不入弹丸或爆发候选", c do
    {:ok, 2} = Scene.spawn_mob(c.scene, :wolf, {95, 1, 2})
    assert [%{id: 20}, %{identity: %{mob_id: 1}}] = Projectile.burst_candidates()
  end

  @tag closed: true
  test "禁伤场域在采样和提交均拒绝", c do
    assert {:sample, _, _, nil, _, []} = sample(c, @world)
    target = Enum.find(Projectile.burst_candidates(), &match?(%{identity: %{mob: true}}, &1))

    assert {:error, :combat_not_permitted} =
             Projectile.deliver(%{key: {7, 12, 0}, target: target, actor: @world, q_j: 500.0})
  end

  test "野兽快照与投射物采样、最终接纳共同遵守城区和飞地停火", c do
    assert {:sample, _, _, {_, target}, _, _} = sample(c, c.actor)
    assert target.kind == :beast

    assert {:error, :combat_not_permitted} =
             Projectile.track_target(
               nil,
               Map.put(c.actor, :combat_scope, nil),
               target.id,
               target.life_generation
             )

    assert :ok = Projectile.track_target(nil, c.actor, target.id, target.life_generation)
    :sys.suspend(c.p)

    try do
      assert {:error, :target_unavailable} =
               Projectile.track_target(nil, c.actor, target.id, target.life_generation)
    after
      :sys.resume(c.p)
    end

    assert {:error, :stale_life} =
             Projectile.track_target(nil, c.actor, target.id, target.life_generation + 1)

    h = hit(c, c.actor, 500)

    for {tier, enclave} <- [{:city, false}, {:null_sec, true}] do
      resolver = fn _, t ->
        %{
          zone: %{security_tier: tier},
          in_order_enclave?: enclave,
          attacker: %{},
          victim: %{kind: t.kind}
        }
      end

      actor = Map.put(c.actor, :legality_resolver, resolver)

      assert {:error, :combat_not_permitted} =
               Projectile.track_target(nil, actor, target.id, target.life_generation)

      assert {:sample, _, _, nil, _, []} = sample(c, actor)
      assert {:error, :combat_not_permitted} = Projectile.deliver(%{h | actor: actor})

      tool = %{
        key: {actor.identity, 9},
        actor: Map.put(actor, :entity_epoch, c.epoch),
        target: target,
        part: :torso,
        impact: %{energy_j: 200.0, impulse_ns: 0.0, contact_kind: :blunt}
      }

      assert {:error, :combat_not_permitted} = Scene.receive_mob_effect(c.scene, 1, tool)
    end

    assert {:ok, _} = Projectile.deliver(h)
  end

  test "旁观者收到野兽投射物命中和生命，攻击者只收到一次并进入战斗", c do
    h = hit(c, c.actor, 150_000)
    who = %{identity(78) | scene_id: 2}
    {p, start} = join(c, who, 21, "乙", "player", {9.0, 3.0, 2.0})
    ready(c, who, p, start)
    for _ <- 1..36, do: tick(c)

    await(fn ->
      Enum.any?(Scene.observe(c.scene).characters, &(&1.identity == who and &1.active))
    end)

    rep = Scene.observe(c.scene).replication_pid
    SceneServer.Movement.Replication.flush(rep)
    id = h.target.id
    assert_receive {:mmo_reliable, ^who, _, %MmoContracts.Session.EntityEnter{entity_id: ^id}}
    assert {:ok, _} = Projectile.deliver(h)
    Projectile.notify(h, 103)

    for recipient <- [c.actor.identity, who] do
      assert_receive {:mmo_reliable, ^recipient, _,
                      %MmoContracts.Session.ProjectileHit{world_seq: 103}}

      assert_receive {:mmo_reliable, ^recipient, _,
                      %MmoContracts.Session.ToolState{target_id: ^id, source_id: 0, life: life} =
                        hp}

      assert life == 100

      assert %{
               identity: ^recipient,
               source_life: 0,
               source_session: 0,
               action_seq: 0,
               request_id: 0,
               target_life: generation,
               recoverable: 0
             } = hp

      assert generation == h.target.life_generation
      assert {:ok, bytes} = MmoContracts.Session.Codec.encode(hp)
      assert {:ok, ^hp} = MmoContracts.Session.Codec.decode(IO.iodata_to_binary(bytes))
    end

    Player.observe(c.p)
    Scene.observe(c.scene)
    SceneServer.Movement.Replication.observe(Scene.observe(c.scene).replication_pid)
    refute_received {:mmo_reliable, _, _, %MmoContracts.Session.ToolState{target_id: ^id}}
    refute_received {:mmo_reliable, _, _, %MmoContracts.Session.ProjectileHit{world_seq: 103}}
    for _ <- 1..6, do: tick(c)
    assert {:ok, :lingering, _} = Scene.disconnect(c.scene, c.actor.identity)
  end

  test "Session 断开战斗双方保留身体，同生命重新握手，闲置立即离场", c do
    srv = start_supervised!({WorldServer.Session, []})
    route = %{scene_id: 2, scene_epoch: 7, scene_ref: c.scene}

    claim = fn cid ->
      WorldServer.Session.claim(srv, Scene, route, %{id: cid, spawn: {8.0, 3.0, 2.0}})
    end

    connect = fn cid ->
      parent = self()

      gate =
        spawn_link(fn ->
          send(parent, {:joined, claim.(cid)})
          relay(parent)
        end)

      assert_receive {:joined, {who, {:ok, player}}}
      await(fn -> Scene.observe(c.scene).queue_length > 0 end)
      tick(c)
      assert_receive {:mmo_reliable, ^who, 1, %MmoContracts.Session.SessionStart{} = start}
      ready(c, who, player, start)
      {gate, who, player}
    end

    {idle, _, p0} = connect.(40)
    send(idle, :stop)
    await(fn -> not Process.alive?(p0) end)
    {gate, who, p} = connect.(41)
    {source_gate, source_id, source} = connect.(42)
    for _ <- 1..36, do: tick(c)

    await(fn ->
      Enum.any?(Scene.observe(c.scene).characters, &(&1.identity == who and &1.active))
    end)

    SceneServer.Movement.Replication.flush(Scene.observe(c.scene).replication_pid)
    observer = c.actor.identity
    assert_receive {:mmo_reliable, ^observer, _, %MmoContracts.Session.EntityEnter{entity_id: 41}}

    {:ok, actor} =
      Player.authorize_tool(source, source_id, %{client_intent_seq: 123, action: 1}, %{})

    {:ok, ctx} = Player.hit_context(p)

    attack = %{
      key: actor.action_key,
      actor: actor,
      target: ctx,
      part: :torso,
      request_id: 45,
      impact: %{energy_j: 400.0, impulse_ns: 0.0, contact_kind: :blunt}
    }

    assert {:ok, r} = Player.receive_effect(p, attack)
    assert {:body, ^r} = Player.finish_tool(source, actor.action_key, {:body, r})

    assert_receive {:mmo_reliable, ^observer, _,
                    %MmoContracts.Session.ToolState{source_id: 42, target_id: 41}}

    assert_receive {:mmo_reliable, ^who, _,
                    %MmoContracts.Session.ToolState{source_id: 42, target_id: 41, request_id: 45}}

    SceneServer.Movement.Replication.observe(Scene.observe(c.scene).replication_pid)

    refute_received {:mmo_reliable, _, _,
                     %MmoContracts.Session.ToolState{source_id: 42, target_id: 41}}

    send(source_gate, :stop)
    await(fn -> :sys.get_state(source).gate == nil end)
    send(gate, :stop)
    await(fn -> WorldServer.Session.lookup_owners(srv, [41]) == %{} end)
    await(fn -> :sys.get_state(p).gate == nil end)
    {again, fresh, ^p} = connect.(41)
    assert fresh != who
    assert {:ok, current} = Player.hit_context(p, 41)
    assert current.life_generation == r.target_life
    assert current.body.life == r.body.life
    send(again, :stop)
    await(fn -> :sys.get_state(p).gate == nil end)

    assert {:ok, lethal} =
             Player.receive_effect(p, %{
               attack
               | key: {c.actor.identity, 124},
                 actor: c.actor,
                 target: current,
                 impact: %{attack.impact | energy_j: 1.0e7}
             })

    assert lethal.body.life < 10

    # 身体已真实重伤，独立在纯生理接口核对完整抢救窗，不写在线状态。
    body = :sys.get_state(p).body
    dying = SceneServer.Body.progress(body, 129.0)
    assert dying.status == :dying
    assert SceneServer.Body.progress(dying, 1.0).status == :dead
  end

  defp relay(parent) do
    receive do
      :stop ->
        :ok

      msg ->
        send(parent, msg)
        relay(parent)
    end
  end

  test "重连窗口延迟跨过冲量拍仍只命中一次，等待者收到原拍结算", c do
    old = c.actor.identity
    {:ok, target} = Player.hit_context(c.p, 20)
    actor = %{c.actor | cid: 33, identity: identity(333), position: {3.0, 1.5, 2.0}}

    hit = %{
      actor: actor,
      target: target,
      request_id: 11,
      key: {actor.identity, 11},
      part: :torso,
      impact: %{energy_j: 1614.43, impulse_ns: 12.0, contact_kind: :blunt}
    }

    task = Task.async(fn -> Player.receive_effect(c.p, hit) end)
    await(fn -> :sys.get_state(c.p).pending_impulses != [] end)
    [item] = :sys.get_state(c.p).pending_impulses
    assert {:ok, :lingering, _} = Scene.disconnect(c.scene, old)
    fresh = %{old | session_epoch: 99}
    :sys.suspend(c.base.source)

    try do
      assert {:ok, _} = Scene.reattach_linger(c.scene, {20, fresh}, self())
      for _ <- 1..3, do: tick(c)
      assert {:ok, r} = Task.await(task, 1500)
      assert r.apply_tick == item.apply_tick
      assert r.impulse_seq == item.impulse_seq
      assert r.body.life == 80
      assert {:ok, ^r} = Player.receive_effect(c.p, hit)
      assert :sys.get_state(c.p).pending_impulses == []
    after
      :sys.resume(c.base.source)
    end

    await(fn -> Scene.observe(c.scene).queue_length > 0 end)
    tick(c)
    assert_receive {:mmo_reliable, ^fresh, _, %MmoContracts.Session.SessionStart{} = start}

    assert_receive {:mmo_reliable, ^fresh, _,
                    %MmoContracts.Movement.SpeedScale{apply_tick: apply_tick}}

    assert apply_tick > start.server_tick

    assert_receive {:mmo_reliable, ^fresh, _,
                    %MmoContracts.Session.ToolState{
                      source_id: 0,
                      request_id: 0,
                      target_id: 20,
                      life: 80
                    }}
  end

  @tag timeout: 12_000
  test "重接慢于 Player 生命周期调用上限，Scene 保留迟到的新写代次", c do
    {:ok, target} = Player.hit_context(c.p)

    hit = %{
      actor: %{c.actor | cid: 33},
      target: target,
      request_id: 12,
      key: {identity(33), 12},
      part: :torso,
      impact: %{energy_j: 400.0, impulse_ns: 0.0, contact_kind: :blunt}
    }

    assert {:ok, _} = Player.receive_effect(c.p, hit)
    assert {:ok, :lingering, _} = Scene.disconnect(c.scene, c.actor.identity)
    fresh = %{c.actor.identity | session_epoch: 102}
    :sys.suspend(c.p)

    try do
      assert {:error, {:stop_timeout, _}} =
               GenServer.call(c.scene, {:reattach_linger, {20, fresh}, self()}, 6500)

      assert Process.alive?(c.scene)
    after
      :sys.resume(c.p)
    end

    await(fn -> match?(%{identity: ^fresh}, Scene.character_owner(c.scene, 20)) end)
    assert {:ok, %{identity: ^fresh}} = Player.hit_context(c.p)
    assert :sys.get_state(c.p).gate == nil
    assert Process.alive?(c.scene)
  end
end
