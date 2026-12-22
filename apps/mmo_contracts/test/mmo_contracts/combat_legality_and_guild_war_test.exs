defmodule MmoContracts.CombatLegalityAndGuildWarTest do
  @moduledoc """
  Sov-6 纯契约测试（改前红 → 改后绿）：
  - `MmoContracts.CombatLegality` 严格按 `Factions.md §5.4` + D1 中立飞地停火的 10 步判定顺序裁决；
  - `MmoContracts.GuildWar` 严格遵守宣战预告期（24 h）、交战续费、总部被毁/投降提前结束与 7 天冷却防重宣。
  """
  use ExUnit.Case, async: true

  alias MmoContracts.{CombatLegality, GuildWar}

  describe "CombatLegality.evaluate/1 (Factions.md §5.4 + D1)" do
    test "中立冒险者分会飞地停火优先级高于正式宣战与国战" do
      res =
        CombatLegality.evaluate(%{
          zone: %{security_tier: :warzone, sovereign_id: 10},
          in_order_enclave?: true,
          attacker: %{kind: :player, nation_id: 10, guild_id: 101},
          victim: %{kind: :player, nation_id: 20, guild_id: 201},
          active_guild_war?: true,
          nations_at_war?: true
        })

      assert res == {:blocked, :order_enclave_truce}
    end

    test "城区阻止玩家伤害但放行 NPC 卫兵执法；零安/野兽/罪犯/宣战/民兵/战区/敌视声望/犯罪按严格顺序判定" do
      # 1. 城区玩家出手只有特效不结算伤害；NPC 卫兵执法放行
      assert {:blocked, :city_no_damage} =
               CombatLegality.evaluate(%{
                 zone: %{security_tier: :city, sovereign_id: 10},
                 attacker: %{kind: :player, nation_id: 10},
                 victim: %{kind: :player, nation_id: 20}
               })

      assert {:blocked, :city_no_damage} =
               CombatLegality.evaluate(%{
                 zone: %{security_tier: :city, sovereign_id: 10},
                 attacker: %{kind: :beast},
                 victim: %{kind: :player, nation_id: 20}
               })

      assert {:blocked, :city_no_damage} =
               CombatLegality.evaluate(%{
                 zone: %{security_tier: :city, sovereign_id: 10},
                 attacker: %{kind: :npc, nation_id: 10},
                 victim: %{kind: :player, nation_id: 20, flags: [:criminal]}
               })

      assert {:legal, :npc_enforcement, _} =
               CombatLegality.evaluate(%{
                 zone: %{security_tier: :city, sovereign_id: 10},
                 attacker: %{kind: :npc, nation_id: 10},
                 victim: %{kind: :player, nation_id: 20, flags: [:criminal]},
                 guard_enforcing?: true
               })

      # 2. 野兽合法
      assert {:legal, :wildlife, %{reputation_delta: 0}} =
               CombatLegality.evaluate(%{
                 zone: %{security_tier: :high_sec, sovereign_id: 10},
                 attacker: %{kind: :player, nation_id: 10},
                 victim: %{kind: :beast}
               })

      # 3. 零安无法律合法
      assert {:legal, :null_sec, %{reputation_delta: 0}} =
               CombatLegality.evaluate(%{
                 zone: %{security_tier: :null_sec, sovereign_id: nil},
                 attacker: %{kind: :player, nation_id: 10},
                 victim: %{kind: :player, nation_id: 10}
               })

      # 4. 目标带罪犯标记合法
      assert {:legal, :flagged_target, %{reputation_delta: 0}} =
               CombatLegality.evaluate(%{
                 zone: %{security_tier: :high_sec, sovereign_id: 10},
                 attacker: %{kind: :player, nation_id: 10},
                 victim: %{kind: :player, nation_id: 10, flags: [:criminal]}
               })

      # 5. 高安无宣战打路过的敌国平民是犯罪（Factions.md §5.3 不看国籍）
      assert {:crime, crime} =
               CombatLegality.evaluate(%{
                 zone: %{security_tier: :high_sec, sovereign_id: 10},
                 attacker: %{kind: :player, nation_id: 10},
                 victim: %{kind: :player, nation_id: 20, zone_reputation: 0},
                 nations_at_war?: true
               })

      assert crime.flag == :criminal
      assert crime.notify_guards == true
      assert crime.zone_sovereign_id == 10
      assert crime.reputation_delta < 0

      # 6. 战区打交战国国民合法，但仍扣对方国家声望
      assert {:legal, :warzone_combat, %{victim_nation_rep_delta: -200}} =
               CombatLegality.evaluate(%{
                 zone: %{security_tier: :warzone, sovereign_id: 10},
                 attacker: %{kind: :player, nation_id: 10},
                 victim: %{kind: :player, nation_id: 20},
                 nations_at_war?: true
               })

      # 7. 高安正式公会宣战合法，卫兵不介入
      assert {:legal, :formal_war, _} =
               CombatLegality.evaluate(%{
                 zone: %{security_tier: :high_sec, sovereign_id: 10},
                 attacker: %{kind: :player, nation_id: 10, guild_id: 101},
                 victim: %{kind: :player, nation_id: 20, guild_id: 201},
                 active_guild_war?: true
               })

      # 8. 目标被分区所属国声望敌视（<= -2000）失去保护
      assert {:legal, :outlaw_in_zone, %{reputation_delta: 0}} =
               CombatLegality.evaluate(%{
                 zone: %{security_tier: :high_sec, sovereign_id: 10},
                 attacker: %{kind: :player, nation_id: 10},
                 victim: %{kind: :player, nation_id: 20, zone_reputation: -2_500}
               })
    end
  end

  describe "GuildWar 状态机（Factions.md §7.2）" do
    test "宣战 24 h 预告 → 交战锁定敌对 → 续费延期 → 战争总部被毁结束并挂 7 天冷却" do
      t0 = ~U[2026-12-14 00:00:00Z]

      {:ok, war} =
        GuildWar.declare(
          %{
            attacker_org_id: 101,
            defender_org_id: 201,
            war_hq_world_id: "qinglan",
            war_hq_anchor: {50, 4, 50},
            weekly_fee: 10_000
          },
          t0
        )

      assert war.state == :announced
      assert war.starts_at == ~U[2026-12-15 00:00:00Z]

      # 预告期满自动进入交战并产出锁定敌对事件
      {active_war, events} = GuildWar.advance(war, ~U[2026-12-15 00:00:00Z])
      assert active_war.state == :active
      assert {:lock_hostile_standings, 101, 201} in events
      assert active_war.expires_at == ~U[2026-12-22 00:00:00Z]

      # 续费延长 7 天
      {:ok, renewed} = GuildWar.renew(active_war, ~U[2026-12-20 00:00:00Z])
      assert renewed.expires_at == ~U[2026-12-29 00:00:00Z]

      # 战争总部被毁立即停战并开启 7 天冷却
      t_boom = ~U[2026-12-21 12:00:00Z]
      {:ok, ended, end_events} = GuildWar.end_war(renewed, :war_hq_destroyed, t_boom)
      assert ended.state == :ended
      assert ended.end_reason == :war_hq_destroyed
      assert ended.cooldown_until == ~U[2026-12-28 12:00:00Z]
      assert {:unlock_hostile_standings, 101, 201} in end_events

      # 冷却期内禁止对同一对象再次宣战，期满后允许
      assert GuildWar.in_cooldown?(ended, ~U[2026-12-28 11:59:59Z])
      refute GuildWar.in_cooldown?(ended, ~U[2026-12-28 12:00:00Z])
    end

    test "到期未续费自动停战并解锁立场" do
      t0 = ~U[2026-12-14 00:00:00Z]

      {:ok, war} =
        GuildWar.declare(
          %{
            attacker_org_id: 101,
            defender_org_id: 201,
            war_hq_world_id: "qinglan",
            war_hq_anchor: {50, 4, 50},
            weekly_fee: 10_000
          },
          t0
        )

      {active, _} = GuildWar.advance(war, DateTime.add(t0, 24 * 3600, :second))
      {expired, events} = GuildWar.advance(active, active.expires_at)

      assert expired.state == :ended
      assert expired.end_reason == :upkeep_expired
      assert {:unlock_hostile_standings, 101, 201} in events
    end
  end

  test "野兽和世界源受城区、飞地保护限制且不记玩家犯罪" do
    for tier <- [:high_sec, :warzone], kind <- [:beast, :world] do
      ctx = %{
        zone: %{security_tier: tier},
        attacker: %{kind: kind, cid: 0},
        victim: %{kind: :player}
      }

      assert {:legal, _, %{reputation_delta: 0}} = MmoContracts.CombatLegality.evaluate(ctx)

      assert {:blocked, :order_enclave_truce} =
               MmoContracts.CombatLegality.evaluate(Map.put(ctx, :in_order_enclave?, true))

      assert {:blocked, :city_no_damage} =
               MmoContracts.CombatLegality.evaluate(put_in(ctx.zone.security_tier, :city))
    end
  end
end
