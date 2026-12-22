defmodule SceneServer.Mob.FieldTest do
  use ExUnit.Case, async: true
  alias SceneServer.Mob.{Field, Species}
  @a {1, 1, 1}
  @b {2, 1, 1}
  @origin {0, 0, 0}
  @attacks Enum.uniq(for {_, s} <- Species.all(), key <- Map.keys(s.attacks), do: key)

  defp env,
    do: %{
      air_k: 293.15,
      wind_mps: 1.0,
      visibility: 1.0,
      heat_sources: [],
      occluded_fn: fn _, _ -> false end,
      grid_fn: fn {_, y, _} -> if y < 0, do: :solid, else: :open end,
      max_nodes: 512,
      revision: 1
    }

  defp player(pos, key \\ @a),
    do: %{pos: pos, key: key, hostile?: true, noise_level: 0, casting?: false}

  defp field(spawns, opts \\ []) do
    pack_id = Keyword.get(opts, :pack_id, :pack)

    Enum.reduce(spawns, Field.new(), fn {s, pos}, f ->
      {:ok, next, _} =
        Field.spawn(f, s, pos,
          protected_fn: fn _ -> false end,
          pack_id: pack_id,
          yaw: 0.0,
          now_ms: 0
        )

      next
    end)
  end

  defp mob(f, id \\ 1) do
    {:ok, m} = Field.observe_mob(f, id)
    m
  end

  defp hit(f, id, p, j \\ 30, eid \\ 1, now \\ 0) do
    Field.apply_effect(
      f,
      id,
      %{
        kind: :impact,
        part: :torso,
        contact_kind: :blunt,
        impact_j: j,
        source_key: p.key,
        source_pos: p.pos,
        life_generation: 1,
        effect_id: eid
      },
      now
    )
  end

  defp run(f, players, range, environment) do
    Enum.reduce(range, f, fn i, acc ->
      {next, _} = Field.step(acc, players, environment, i * 100, 0.1)
      next
    end)
  end

  test "天气缺样期间玩家离场，目标、威胁与发证游标一并清退" do
    p = player({1, 0, 0})
    {:ok, f, _} = hit(field(wolf: @origin), 1, p)
    {f, _} = Field.step(f, [p], env(), 100, 0.1)
    assert mob(f).current_target == @a
    assert Map.has_key?(f.token_cursors, @a)
    missing = Map.put(env(), :weather_fn, fn _ -> :unavailable end)
    {f, _} = Field.step(f, [], missing, 200, 0.1)
    assert mob(f).current_target == nil
    assert f.engaged == %{} and f.token_cursors == %{}
    assert mob(f).attack_phase == :idle
  end

  test "天气缺样叠加另一玩家遮挡失败，离场首步仍清掉旧身份和令牌" do
    p = player({1, 0, 0})
    {:ok, f, _} = hit(field(wolf: @origin), 1, p)
    {f, _} = Field.step(f, [p], env(), 100, 0.1)
    assert mob(f).current_target == @a and Map.has_key?(f.token_cursors, @a)

    broken =
      Map.merge(env(), %{
        weather_fn: fn _ -> :unavailable end,
        occluded_fn: fn _, _ -> {:unavailable, :sight_failure} end
      })

    Enum.reduce(2..61, f, fn i, f ->
      {next, _} = Field.step(f, [player({2, 0, 0}, @b)], broken, i * 100, 0.1)
      assert mob(next).nav_status == {:unavailable, :sight_failure}
      assert mob(next).current_target == nil and mob(next).threat_top == []
      assert next.engaged == %{} and next.token_cursors == %{}
      next
    end)
  end

  test "连续缺天气时回巢受阻仍按物种时限解除免疫" do
    p = player({50, 0, 0})
    {:ok, f, _} = hit(field(wolf: @origin), 1, p)
    away = run(f, [p], 1..34, env())
    {back, _} = Field.step(away, [], env(), 3500, 0.1)
    assert mob(back).state == :evade
    missing = Map.put(env(), :weather_fn, fn _ -> :unavailable end)
    waiting = run(back, [], 36..89, missing)
    assert {:error, :evading} = hit(waiting, 1, p, 900, 2, 8900)
    {aborted, events} = Field.step(waiting, [], missing, 9000, 0.1)
    assert {:mob_evade_aborted, 1, :weather_unavailable} in events
    assert mob(aborted).state == :idle
    final = run(aborted, [], 91..95, missing)
    {:ok, mid, _} = hit(final, 1, p, 10_000, 2, 9500)
    assert {:ok, _, %{status_after: :dead}} = hit(mid, 1, p, 10_000, 3, 9500)
  end

  test "15 狼围攻 180 步，所有个体均完成前摇且离场后丢弃游标" do
    p = player(@origin)

    spawns =
      for id <- 1..15 do
        a = id * 2 * :math.pi() / 15
        {:wolf, {2 * :math.cos(a), 0, 2 * :math.sin(a)}}
      end

    f =
      Enum.reduce(1..15, field(spawns), fn id, f ->
        {:ok, f, _} = hit(f, id, p)
        f
      end)

    {f, completed} =
      Enum.reduce(1..180, {f, MapSet.new()}, fn i, {f, seen} ->
        {next, events} = Field.step(f, [p], env(), i * 100, 0.1)
        assert Enum.count(1..15, &mob(next, &1).has_attack_token?) <= 2
        released = for {:mob_attack_release, id, _, _, @a, _, _} <- events, into: seen, do: id
        {next, released}
      end)

    assert completed == MapSet.new(1..15)
    assert f.token_cursors[@a] in 1..15
    {empty, _} = Field.step(f, [], env(), 18100, 0.1)
    assert empty.token_cursors == %{}
  end

  test "三狼前摇锁向占证，出手当拍轮转，后摇结束仍受冷却约束" do
    p = player({2, 0, 0})

    f =
      Enum.reduce(
        1..3,
        field([wolf: @origin, wolf: @origin, wolf: @origin], pack_id: nil),
        fn id, f ->
          {:ok, f, _} = hit(f, id, p)
          f
        end
      )

    f = run(f, [p], 1..1, env())

    for i <- 1..2,
        do: assert(%{attack_phase: :windup, action_seq: 1, has_attack_token?: true} = mob(f, i))

    turned = player({0, 0, 2})
    {f, events} = Field.step(f, [turned], env(), 399, 0.1)
    assert Enum.filter(1..3, &mob(f, &1).has_attack_token?) == [1, 2]
    refute Enum.any?(events, &match?({:mob_attack_release, _, _, _, _, _, _}, &1))
    {f, events} = Field.step(f, [p], env(), 400, 0.1)

    assert for(
             {:mob_attack_release, id, 1, %{name: :melee_attack}, @a, @origin, yaw} <- events,
             yaw == 0,
             do: id
           ) == [1, 2]

    assert %{attack_phase: :recovery, has_attack_token?: false, cooldowns: %{melee_attack: 1400}} =
             mob(f)

    assert mob(f, 3).attack_phase == :windup
    assert f.token_cursors[@a] == 3
    {delayed, true} = Field.confirm_hit(f, 1, @a, 400)
    {unchanged, true} = Field.confirm_hit(delayed, 1, @a, 200)
    assert mob(unchanged).last_combat_contact_ms == 400
    assert mob(run(f, [], 5..8, env())).attack_phase == :idle
    assert mob(run(f, [p], 8..8, env())).attack_phase == :idle
    assert mob(run(f, [p], 13..13, env())).action_seq == 1
    assert %{action_seq: 2, attack_phase: :windup} = mob(run(f, [p], 14..14, env()))
  end

  test "秘术师选择后撤时不消耗同目标狼的出手机会" do
    p = player(@origin)
    f = field([arcanist: {2, 0, 0}, wolf: {0, 0, 2}, wolf: {-2, 0, 0}], pack_id: nil)

    f =
      Enum.reduce(1..3, f, fn id, f ->
        {:ok, f, _} = hit(f, id, p)
        f
      end)

    f = run(f, [p], 1..1, env())
    assert mob(f).action == :kite_back
    assert Enum.filter(1..3, &mob(f, &1).has_attack_token?) == [2, 3]
  end

  test "单击硬直、失联和畏热在释放前撤销动作" do
    p = player({2, 0, 0})
    {:ok, f, _} = hit(field(wolf: @origin), 1, p)
    f = run(f, [p], 1..1, env())

    # 灰狼 E50=1200、硬直阈值 0.20：420 J 仅约 0.167 不打断，600 J 约 0.256（乘剩余）> 0.20 触发硬直。
    {:ok, light, _} = hit(f, 1, p, 420, 2, 200)
    assert mob(light).has_attack_token?
    {:ok, staggered, r} = hit(light, 1, p, 600, 3, 300)
    assert r.events == [{:mob_attack_cancelled, 1, 1, :stagger}]
    refute mob(staggered).has_attack_token?
    {_, events} = Field.step(staggered, [p], env(), 400, 0.1)
    refute Enum.any?(events, &match?({:mob_attack_release, _, _, _, _, _, _}, &1))
    fire = %{env() | heat_sources: [%{pos: @origin, temp_k: 500, radius_m: 1}]}

    for {players, e, why} <- [{[], env(), :target_lost}, {[p], fire, :flee}] do
      {next, events} = Field.step(f, players, e, 400, 0.1)
      assert {:mob_attack_cancelled, 1, 1, why} in events
      refute mob(next).has_attack_token?
      refute Enum.any?(events, &match?({:mob_attack_release, _, _, _, _, _, _}, &1))
    end
  end

  test "越过回巢半径后宽限到期优先于出手" do
    p = player({60, 0, 0})
    {:ok, f, _} = hit(field(boar: @origin), 1, p)
    f = run(f, [p], 1..49, env())
    {x, y, z} = mob(f).pos
    assert x > 26
    near = player({x + 1, y, z})
    {f, _} = Field.step(f, [near], env(), 4999, 0.1)
    assert mob(f).attack_phase == :windup
    {back, events} = Field.step(f, [near], env(), 5399, 0.1)
    assert mob(back).state == :evade
    assert {:mob_attack_cancelled, 1, 1, :evade} in events
    refute Enum.any?(events, &match?({:mob_attack_release, _, _, _, _, _, _}, &1))
  end

  test "XYZ 跨两层网格仍激活，LOD 滞回后离场休眠" do
    f = field(wolf: {0, 64, 0})

    {actual, _} =
      Enum.map_reduce(Enum.with_index([31.9, 26, 23, -11, -13], 1), f, fn {y, i}, acc ->
        next = run(acc, [player({0, y, 0})], i..i, env())
        {mob(next).lod, next}
      end)

    assert actual == [:active, :active, :ambient, :ambient, :dormant]
  end

  test "休眠 9.8 秒后首步只感知与移动 100ms" do
    p = player({8, 0, 0})
    slept = run(field(wolf: @origin), [], 1..98, env())
    {woke, _} = Field.step(slept, [p], env(), 9900, 0.1)
    assert mob(woke).max_awareness > 0 and mob(woke).max_awareness < 40
    assert mob(woke).pos == @origin
    {:ok, hurt, _} = hit(slept, 1, player({18, 0, 0}), 30, 1, 9800)
    {awake, _} = Field.step(hurt, [player({18, 0, 0})], env(), 9900, 0.1)
    assert elem(mob(awake).pos, 0) > 0 and elem(mob(awake).pos, 0) <= 0.63
  end

  test "80m 外受击保持活跃，治疗只分给交战者，零治疗拒绝" do
    p = player({90, 0, 0})
    {:ok, f, _} = hit(field(wolf: @origin, wolf: {0, 0, 5}, wolf: {-40, 0, 0}), 1, p)
    f = run(f, [p], 1..2, env())
    assert %{lod: :active, state: :combat, current_target: @a} = mob(f)
    assert {:error, :invalid_amount} = Field.apply_heal_event(f, @b, @a, 0, @origin, 200)
    healed = Field.apply_heal_event(f, @b, @a, 40, @origin, 200)
    for id <- [1, 2], do: assert({@b, 10.0} in mob(healed, id).threat_top)
    assert mob(healed, 3).threat_top == []
  end

  test "首帧近远程同享两张令牌，轮攻且候选集排除所有无证攻击" do
    p = %{player(@origin) | casting?: true}
    f = field(wolf: {2, 0, 0}, boar: {-2, 0, 0}, arcanist: {0, 0, 8})

    f =
      Enum.reduce(1..3, f, fn id, acc ->
        {:ok, next, _} = hit(acc, id, p)
        next
      end)

    {issued, _} =
      Enum.map_reduce(1..3, f, fn i, acc ->
        next = run(acc, [p], i..i, env())
        mobs = Enum.map(1..3, &mob(next, &1))
        assert Enum.all?(mobs, &(&1.current_target == @a))
        tokens = for m <- mobs, m.has_attack_token?, do: m.id
        assert length(tokens) == 2

        for m <- mobs, not m.has_attack_token? do
          refute m.action in @attacks
          assert Map.take(m.utility_scores, @attacks) == %{}
        end

        assert Enum.count(mobs, &(&1.action in @attacks)) == 2
        {tokens, next}
      end)

    assert issued == [[1, 2], [1, 2], [1, 2]]
  end

  test "高台不可达不浮空，追 A 4.4 秒后嘲讽切 B 重新计时，回巢免疫" do
    a = player({3, 8, 0})
    b = player({4, 8, 0}, @b)
    blocked = %{env() | grid_fn: fn _ -> nil end}
    {:ok, f, _} = hit(field(boar: @origin), 1, a)
    f = run(f, [a], 1..44, blocked)
    assert mob(f).pos == @origin
    assert mob(f).unreachable_ms == 4400

    {:ok, f, [{:mob_target_changed, 1, @a, @b, :taunt}]} =
      Field.taunt(f, 1, @b, b.pos, 5000, 4400)

    assert mob(f).unreachable_ms == 0
    f = run(f, [a, b], 45..45, blocked)
    assert %{current_target: @b, state: :combat} = mob(f)
    assert mob(f).unreachable_ms == 100
    f = run(f, [a, b], 46..89, blocked)
    assert %{state: :evade, threat_top: [], has_attack_token?: false} = mob(f)
    assert {:error, :evading} = hit(f, 1, a, 900, 2, 8900)
    assert {:error, :evading} = Field.taunt(f, 1, @a, a.pos, 500, 8900)
    {home, events} = Field.step(f, [a, b], blocked, 9000, 0.1)
    assert mob(home).state == :idle
    refute Enum.any?(events, &match?({:call_for_help_accepted, _, _, _}, &1))
    assert {:ok, _, _} = hit(home, 1, a, 30, 3, 9000)
  end

  test "鹿首次警戒沿玩家反方向逃离" do
    p = player({2, 0, 0})
    f = run(field(deer: @origin), [p], 1..4, env())
    assert mob(f).action == :flee_threat
    assert elem(mob(f).pos, 0) < 0
  end

  test "650K 篝火旁连续 20 步后撤到边界并守住，不反复冲回" do
    p = player(@origin)
    fire = %{env() | heat_sources: [%{pos: @origin, temp_k: 650, radius_m: 6}]}
    {:ok, f, _} = hit(field(wolf: {2, 0, 0}), 1, p)

    {views, _} =
      Enum.map_reduce(1..20, f, fn i, acc ->
        next = run(acc, [p], i..i, fire)
        {mob(next), next}
      end)

    xs = Enum.map(views, &elem(&1.pos, 0))
    assert hd(views).action == :flee_heat
    assert List.last(xs) > 4.6
    assert xs == Enum.sort(xs)
    assert List.last(views).action == :hold_position
  end

  test "自主警戒和受击只各发一跳，受援不再转发" do
    p = player({2, 0, 0})
    f = field(wolf: @origin, wolf: {15, 0, 0}, wolf: {30, 0, 0})
    {:ok, hurt, _} = hit(f, 1, p)

    for start <- [f, hurt] do
      {events, final} =
        Enum.map_reduce(1..14, start, fn i, acc ->
          {next, events} = Field.step(acc, [p], env(), i * 100, 0.1)
          {events, next}
        end)

      assert for(
               {:call_for_help_accepted, caller, id, key} <- List.flatten(events),
               do: {caller, id, key}
             ) == [{1, 2, @a}]

      assert mob(final, 2).current_target == @a
      assert mob(final, 3).current_target == nil
    end
  end

  test "同伴按受击先后接援" do
    a = player({1, 0, 0})
    b = player({31, 0, 0}, @b)
    f = field(wolf: @origin, wolf: {15, 0, 0}, wolf: {30, 0, 0})
    {:ok, f, _} = hit(f, 3, b)
    {:ok, f, _} = hit(f, 1, a)
    {next, _} = Field.step(f, [a, b], env(), 100, 0.1)
    assert mob(next, 2).current_target == @b
  end

  test "直接击杀与热致死均立即清空战斗资源且只发一次死亡" do
    p = player({2, 0, 0})
    {:ok, f, _} = hit(field(wolf: @origin), 1, p)
    fighting = run(f, [p], 1..1, env())
    assert mob(fighting).has_attack_token?
    {:ok, mid, _} = hit(fighting, 1, p, 10_000, 2, 100)
    {:ok, dead, receipt} = hit(mid, 1, p, 10_000, 20, 100)
    assert receipt.events == [{:mob_died, 1, 1, :impact}]

    {:ok, hot, _} =
      Field.apply_effect(
        fighting,
        1,
        %{kind: :heat, heat_j: 900_000, life_generation: 1, effect_id: 3},
        100
      )

    {burned, events} = Field.step(hot, [p], env(), 200, 0.1)
    assert events == [{:mob_attack_cancelled, 1, 1, :dead}, {:mob_died, 1, 1, :thermal}]

    for final <- [dead, burned] do
      assert %{
               state: :dead,
               body_status: :dead,
               action: :dead,
               slot_index: nil,
               has_attack_token?: false,
               threat_top: []
             } = mob(final)

      assert final.mobs[1].routes == %{}
      assert Field.apply_heal_event(final, @b, @a, 10, @origin, 300) == final
      assert {:error, :dead} = hit(final, 1, p, 1, 4, 300)
      assert {_, []} = Field.step(final, [p], env(), 300, 0.1)
    end
  end

  test "环境热击在无玩家的区域持续积分至死亡" do
    f = field(wolf: @origin)
    effect = %{kind: :heat, heat_j: 900_000, life_generation: 1, effect_id: 1}
    {:ok, hot, receipt} = Field.apply_effect(f, 1, effect, 0)
    assert receipt.events == []
    assert {:duplicate, ^hot, ^receipt} = Field.apply_effect(hot, 1, effect, 0)
    assert {_, [{:mob_died, 1, 1, :thermal}]} = Field.step(hot, [], env(), 100, 0.1)
  end

  test "归巢途中不接受同伴呼救，归位后再受击才重新呼救" do
    p = player({50, 0, 0})
    {:ok, f, _} = hit(field(boar: @origin), 1, p)
    away = run(f, [p], 1..24, env())
    assert elem(mob(away).pos, 0) > 11
    {back, _} = Field.step(away, [], env(), 2500, 0.1)
    assert mob(back).state == :evade

    {:ok, back, 2} =
      Field.spawn(back, :boar, mob(back).pos,
        protected_fn: fn _ -> false end,
        yaw: 0,
        now_ms: 2500
      )

    {:ok, called, _} = hit(back, 2, p, 30, 1, 2500)
    {immune, events} = Field.step(called, [p], env(), 2600, 0.1)
    refute Enum.any?(events, &match?({:call_for_help_accepted, 2, 1, _}, &1))
    assert mob(immune).threat_top == []
    assert elem(mob(immune).pos, 0) < elem(mob(back).pos, 0)
    assert {:error, :evading} = hit(immune, 1, p, 900, 2, 2600)
    home = run(immune, [], 27..50, env())
    assert mob(home).state == :dormant

    {:ok, home, 3} =
      Field.spawn(home, :boar, @origin, protected_fn: fn _ -> false end, yaw: 0, now_ms: 5000)

    {:ok, hit, _} = hit(home, 1, p, 30, 3, 5000)
    {_, events} = Field.step(hit, [p], env(), 5100, 0.1)
    assert {:call_for_help_accepted, 1, 3, @a} in events
  end

  test "保护区、缺少来源坐标、非法时间和缺失环境显式拒绝" do
    assert {:error, :protected_area} =
             Field.spawn(Field.new(), :wolf, @origin,
               protected_fn: fn _ -> true end,
               yaw: 0,
               now_ms: 0
             )

    f = field(wolf: @origin)
    assert {:error, :invalid_spawn} = Field.spawn(f, :wolf, @origin, yaw: 0, now_ms: 0)

    assert {:error, :invalid_context} =
             Field.step(f, [Map.delete(player(@origin), :hostile?)], env(), 0, 0.1)

    assert {:error, :invalid_context} =
             Field.step(f, [], Map.delete(env(), :grid_fn), 0, 0.1)

    assert {:error, :invalid_source} =
             Field.apply_effect(
               f,
               1,
               %{
                 kind: :impact,
                 part: :torso,
                 contact_kind: :blunt,
                 impact_j: 20,
                 source_key: @a,
                 life_generation: 1,
                 effect_id: 1
               },
               0
             )

    assert {:error, :invalid_dt} = Field.step(f, [], env(), 0, 0)
    assert {:error, :invalid_context} = Field.step(f, [], Map.delete(env(), :occluded_fn), 0, 0.1)
  end

  test "封路或巢点起火均只免疫到连续阻断超时，解除时不穿墙或瞬移" do
    p = player({50, 0, 0})
    {:ok, f, _} = hit(field(boar: @origin), 1, p)
    away = run(f, [p], 1..24, env())
    origin = mob(away).pos
    assert elem(origin, 0) > 12

    wall = %{env() | grid_fn: fn _ -> nil end}
    fire = %{env() | heat_sources: [%{pos: @origin, temp_k: 650, radius_m: 5}]}

    for {block, reason} <- [{wall, :unreachable}, {fire, :fire_boundary}] do
      waiting = run(away, [], 25..68, block)
      assert mob(waiting).state == :evade
      assert {:error, :evading} = hit(waiting, 1, p, 900, 2, 6800)
      {aborted, events} = Field.step(waiting, [], block, 6900, 0.1)
      assert {:mob_evade_aborted, 1, reason} in events
      assert mob(aborted).state == :idle
      assert mob(aborted).pos == origin
      {:ok, mid, _} = hit(aborted, 1, p, 10_000, 2, 6900)
      {:ok, _, receipt} = hit(mid, 1, p, 10_000, 3, 6900)
      assert receipt.events == [{:mob_died, 1, 1, :impact}]
    end
  end

  test "狭道侧槽封闭时沿可达的近身方向前进，近身点也封闭时按追逐目标超时" do
    p = player({20, 0, 0})
    {:ok, f, _} = hit(field(wolf: @origin), 1, p)
    # 只允许通向玩家与近身点的直线，封住 2 米环形槽。
    narrow = %{
      env()
      | grid_fn: fn _, {x, _, z} ->
          if x < 18 or (x == 20 and z == 0), do: env().grid_fn, else: fn _ -> nil end
        end
    }

    {near, _} = Field.step(f, [p], narrow, 100, 0.1)
    assert mob(near).action == :approach
    assert elem(mob(near).pos, 0) > 0

    blocked = %{
      env()
      | grid_fn: fn _, goal -> if goal == p.pos, do: env().grid_fn, else: fn _ -> nil end end
    }

    stuck = run(f, [p], 1..54, blocked)
    assert mob(stuck).pos == @origin
    assert mob(stuck).unreachable_ms == 5400
    {abandoned, events} = Field.step(stuck, [p], blocked, 5500, 0.1)
    assert mob(abandoned).state == :evade
    assert {:mob_target_changed, 1, @a, nil, :evade} in events
  end

  test "7 只狼轮转占用 6 个封闭侧槽时，无槽轮休不清空受阻计时且最终全部脱战回巢" do
    p = player({20, 0, 0})

    f =
      Enum.reduce(1..7, field(for(z <- -3..3, do: {:wolf, {0, 0, z}})), fn id, acc ->
        {:ok, next, _} = hit(acc, id, p, 60, id, 0)
        next
      end)

    blocked = %{
      env()
      | grid_fn: fn _, goal -> if goal == p.pos, do: env().grid_fn, else: fn _ -> nil end end
    }

    {after_steps, evaded_ids} =
      Enum.reduce(1..65, {f, MapSet.new()}, fn i, {acc, seen} ->
        # 每次轮换都给新槽位一次真实查询机会，跳过的拍不补计阻断时间。
        {next, events} = Field.step(acc, [p], blocked, i * 500, 0.1)

        newly_evaded =
          for {:mob_state_changed, id, :combat, :evade, :unreachable} <- events,
              into: seen,
              do: id

        {next, newly_evaded}
      end)

    assert MapSet.size(evaded_ids) == 7

    for id <- 1..7 do
      assert mob(after_steps, id).pos == {0.0, 0.0, (id - 4) * 1.0}
    end
  end

  test "50m 受击者失联超时后，鹿继续沿记忆中的受击源反方向逃跑" do
    p = player({50, 0, 0})
    {:ok, f, _} = hit(field(deer: @origin), 1, p)
    {first, _} = Field.step(f, [p], env(), 100, 0.1)
    {lost, _} = Field.step(first, [p], env(), 13_000, 0.1)
    assert mob(lost).current_target == nil
    assert_in_delta mob(lost).max_awareness, 97.2, 0.001
    assert elem(mob(lost).pos, 0) < elem(mob(first).pos, 0)
  end

  test "双方制造噪声，负侧离场后鹿只远离仍在场但已静音的正侧" do
    east = %{player({2, 0, 0}) | noise_level: 2}
    west = %{player({-2, 0, 0}, @b) | noise_level: 2}
    fog = %{env() | occluded_fn: fn _, _ -> true end}
    aware = run(field(deer: @origin), [east, west], 1..4, fog)
    quiet = [%{east | noise_level: 0}]
    {held, _} = Field.step(aware, quiet, fog, 500, 0.1)
    assert mob(held).nav_status == {:unavailable, :throttled}
    {next, _} = Field.step(held, quiet, fog, 900, 0.1)
    assert mob(next).action == :flee_threat
    assert elem(mob(next).pos, 0) < elem(mob(aware).pos, 0)
  end

  test "回巢期间原受击可重投且返回原回执，新作用仍免疫" do
    p = player({50, 0, 0})
    {:ok, f, receipt} = hit(field(boar: @origin), 1, p)
    back = f |> run([p], 1..24, env()) |> run([], 25..25, env())
    assert mob(back).state == :evade
    assert {:duplicate, ^back, ^receipt} = hit(back, 1, p, 30, 1, 2500)
    assert {:error, :evading} = hit(back, 1, p, 30, 2, 2500)
  end

  test "嘲讽即时切目标并撤销上个目标的动作与许可" do
    p = player({2, 0, 0})
    {:ok, f, _} = hit(field(wolf: @origin), 1, p)
    {active, events} = Field.step(f, [p], env(), 100, 0.1)
    assert mob(active).action == :melee_attack
    assert {:mob_target_changed, 1, nil, @a, :threat} in events

    assert {:ok, changed,
            [{:mob_attack_cancelled, 1, 1, :taunt}, {:mob_target_changed, 1, @a, @b, :taunt}]} =
             Field.taunt(active, 1, @b, {9, 0, 0}, 500, 100)

    view = mob(changed)
    assert view.current_target == @b
    assert view.action == :hold_position
    assert view.utility_scores == %{}
    assert view.slot_index == nil
    refute view.has_attack_token?
  end

  test "本步感知与战术共用一次目标遮挡查询" do
    p = player({2, 0, 0})
    {:ok, f, _} = hit(field(wolf: @origin), 1, p)

    trace = %{
      env()
      | occluded_fn: fn from, to ->
          send(self(), {:ray, from, to})
          false
        end
    }

    {_, _} = Field.step(f, [p], trace, 100, 0.1)
    assert_received {:ray, @origin, {2, 0, 0}}
    refute_received {:ray, _, _}
  end

  test "记忆目标在 2500 米外仅老化，不触发射线" do
    p = player({2, 0, 0})
    {:ok, f, _} = hit(field(wolf: @origin), 1, p)
    far = player({2500, 0, 0})

    env = %{
      env()
      | occluded_fn: fn _, _ ->
          send(self(), :ray)
          false
        end
    }

    remembered = run(f, [far], 1..120, env)
    assert [{@a, score}] = mob(remembered).threat_top
    assert score > 0 and score < 5
    lost = run(remembered, [far], 121..121, env)
    refute_received :ray
    assert mob(lost).threat_top == []
  end

  test "预算耗尽与读取失败持续六秒不触发回巢" do
    p = player({15, 0, 0})
    {:ok, f, _} = hit(field(wolf: @origin), 1, p)

    for {grid, reason} <- [
          {fn {_, y, _} -> if y < 0, do: :solid, else: :open end, :search_limit},
          {fn _, _ -> {:error, :page_load_failed} end, {:world_error, :page_load_failed}}
        ] do
      e = Map.merge(env(), %{grid_fn: grid, max_nodes: 1, revision: 1})
      next = run(f, [p], 1..60, e)

      assert %{
               state: :combat,
               current_target: @a,
               pos: @origin,
               unreachable_ms: 0,
               nav_status: {:unavailable, ^reason}
             } = mob(next)
    end
  end

  test "离巢后被两格高墙封巢或网格读取失败，连续无进展 55 步解除免疫" do
    p = player({50, 0, 0})
    {:ok, f, _} = hit(field(wolf: @origin), 1, p)
    away = run(f, [p], 1..34, env())
    assert elem(mob(away).pos, 0) > 20

    wall = fn {x, y, z} ->
      if y < 0 or (max(abs(x), abs(z)) == 1 and y in 0..1), do: :solid, else: :open
    end

    for {grid, reason} <- [
          {wall, :search_limit},
          {fn _, _ -> {:error, :page_load_failed} end, {:world_error, :page_load_failed}}
        ] do
      e = %{env() | grid_fn: grid, revision: 2}
      waiting = run(away, [], 35..88, e)

      assert %{state: :evade, nav_status: {:unavailable, ^reason}, unreachable_ms: 5400.0} =
               mob(waiting)

      assert {:error, :evading} = hit(waiting, 1, p, 900, 2, 8800)
      {aborted, events} = Field.step(waiting, [], e, 8900, 0.1)
      assert {:mob_evade_aborted, 1, reason} in events
      assert %{state: :idle, unreachable_ms: 0} = mob(aborted)
      {:ok, mid, _} = hit(aborted, 1, p, 10_000, 2, 8900)
      assert {:ok, dead, _} = hit(mid, 1, p, 10_000, 3, 8900)
      assert mob(dead).state == :dead
    end
  end
end
