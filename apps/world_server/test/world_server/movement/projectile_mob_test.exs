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
      epoch: start.entity_epoch,
      p: p
    })
  end

  defp sample(actor) do
    shot = %{
      projectile_source: actor,
      origin: {3.0, 1.5, 2.0},
      velocity: {20.0, 0.0, 0.0},
      t0_us: MmoContracts.ServerTime.server_us({Fixed, 1_000_000}),
      age_s: 0.0,
      massless: true,
      radius_m: 0.1
    }

    [{_, _, result}] = Projectile.poll([{{12, 0}, shot}], {Fixed, 1_200_000})
    result
  end

  defp hit(actor, q) do
    assert {:sample, _, actor, {frac, target}, _, _} = sample(actor)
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
    h = hit(c.actor, 150_000)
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
    assert {:error, :dead} = Projectile.deliver(%{lethal | key: {7, 14, 0}})
    assert {:ok, ^r} = Projectile.deliver(lethal)
    for _ <- 1..6, do: tick(c)
    await(fn -> Scene.observe_mobs(c.scene).server_tick == 54 end)
    assert {:error, :not_found} = Projectile.deliver(lethal)
  end

  test "世界源热和机械作用同键生效，爆发消耗物种质量，均不伪造玩家", c do
    h = hit(@world, 10_000)
    h = Map.put(h, :mechanical, %{energy_j: 60.0, part: :torso, contact_kind: :blunt})
    assert {:ok, r} = Projectile.deliver(h)
    assert {:ok, ^r} = Projectile.deliver(h)
    assert :ok = Projectile.notify(h, 9)
    assert {:ok, %{life: 90, threat_top: [], skin_k: k}} = Scene.observe_mob(c.scene, 1)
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

    assert life ==
             90 - round(100 * d.energy_j / SceneServer.Mob.Species.fetch!(:wolf).toughness_j)
  end

  @tag rear: true
  test "同轮前区缺样不会穿透狼命中后方玩家，独立弹道照常结算", c do
    front =
      start_supervised!(
        {Scene,
         [
           scene_id: 1,
           scene_epoch: 7,
           world_api: Source,
           world_ref: c.base.source,
           clock: {Clock, :atomics.new(1, [])},
           config: c.config,
           mob_env: c.env,
           body_store: {MmoTest.BodyStore, store: c.base.store}
         ]},
        id: :front
      )

    await(fn -> Scene.observe(front).initialized end)
    {:ok, 1} = Scene.spawn_mob(front, :wolf, {5, 1, 2})
    :ok = Scene.taunt_mob(front, 1, {20, c.epoch, c.actor.life_generation}, {8, 1, 2}, 500)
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
      t0_us: MmoContracts.ServerTime.server_us({Fixed, 1_000_000}),
      radius_m: 0.1,
      massless: true
    }

    clock = {Fixed, 1_200_000}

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
    h = hit(@world, 100_000)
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
    assert {:sample, age, _, nil, _, [%{id: 20}]} = sample(@world)
    assert age > 0
  end

  test "同一生命发射后跨区换会话，按实体纪元拉仇恨并通知当前会话", c do
    old = %{c.actor.identity | scene_id: 1, session_epoch: 11}
    h = hit(%{c.actor | identity: old}, 150_000)
    assert {:ok, _} = Projectile.deliver(h)
    assert {:ok, %{threat_top: [{key, _}]}} = Scene.observe_mob(c.scene, 1)
    assert key == {20, c.epoch, c.actor.life_generation}
    assert :ok = Projectile.notify(h, 102)
    assert_receive {:mmo_reliable, who, _, %MmoContracts.Session.ProjectileHit{world_seq: 102}}
    assert who == c.actor.identity

    assert hit(Map.merge(c.actor, %{identity: old, entity_epoch: 99}), 50).actor.entity_epoch ==
             99
  end

  test "未参与步进的休眠野怪不入弹丸或爆发候选", c do
    {:ok, 2} = Scene.spawn_mob(c.scene, :wolf, {95, 1, 2})
    assert [%{id: 20}, %{identity: %{mob_id: 1}}] = Projectile.burst_candidates()
  end

  @tag closed: true
  test "禁伤场域在采样和提交均拒绝", _ do
    assert {:sample, _, _, nil, _, []} = sample(@world)
    target = Enum.find(Projectile.burst_candidates(), &match?(%{identity: %{mob: true}}, &1))

    assert {:error, :combat_not_permitted} =
             Projectile.deliver(%{key: {7, 12, 0}, target: target, actor: @world, q_j: 500.0})
  end
end
