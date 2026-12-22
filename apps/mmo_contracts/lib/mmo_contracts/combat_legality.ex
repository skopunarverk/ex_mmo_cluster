defmodule MmoContracts.CombatLegality do
  @moduledoc """
  全局系统功能（Sov-6 / Factions.md §5.4 + D1 中立飞地停火）：战斗与破坏性作用的合法性纯判定。

  严格按十关短路顺序判定（前一关命中即停）：
  0. 中立公共行会飞地（`in_order_enclave?: true`，对应 `VoxelRegion.Protection.enclave_truce?/3`）→ 强制停火（零伤害、零犯罪）；
  1. 城区（`:city`）→ 玩家出手仅播特效不结算伤害（`:city_no_damage`），NPC 卫兵执法放行；
  2. 目标为野兽/动物（`:beast`）→ 合法；
  3. 零安（`:null_sec`）→ 合法；
  4. 目标带有罪犯（`:criminal`）或嫌疑（`:suspect`）标记 → 合法；
  5. 双方所属公会/联盟处于正式交战期（`active_guild_war?: true`）→ 合法（卫兵不介入）；
  6. 双方均为交战国民兵（`both_warring_militia?: true`）→ 合法；
  7. 战区（`:warzone`）且双方为交战国国民（`nations_at_war?: true`）→ 合法；
  8. 分区所属国家按个人声望敌视目标（`MmoContracts.Reputation.standing_tier(zone_reputation) == :hostile`）→ 合法；
  9. 否则 → 犯罪（挂罪犯标记、扣分区归属国声望、通知附近卫兵）。

  其中第 5–7 关合法命中他国国民时，按 `Factions.md §5.4` 仍返回 `victim_nation_rep_delta`（默认 `-200`）。
  """

  alias MmoContracts.Reputation

  @default_crime_flag_s 900
  @default_crime_rep_delta -500
  @default_war_hit_rep_delta -200

  @type verdict ::
          {:blocked, :order_enclave_truce | :city_no_damage}
          | {:legal, atom(), map()}
          | {:crime, map()}

  @doc "按 `Factions.md §5.4` + D1 停火契约纯函数裁决一次攻击/破坏性作用的合法性。"
  @spec evaluate(map()) :: verdict()
  def evaluate(ctx) when is_map(ctx) do
    zone = Map.get(ctx, :zone, %{security_tier: :null_sec, sovereign_id: nil})
    tier = Map.get(zone, :security_tier, :null_sec)
    attacker = Map.get(ctx, :attacker, %{})
    victim = Map.get(ctx, :victim, %{})
    victim_flags = Map.get(victim, :flags, [])
    victim_zone_rep = Map.get(victim, :zone_reputation, 0)

    cond do
      Map.get(ctx, :in_order_enclave?, false) ->
        {:blocked, :order_enclave_truce}

      tier == :city and Map.get(attacker, :kind) == :npc and
          Map.get(ctx, :guard_enforcing?, false) ->
        {:legal, :npc_enforcement, %{reputation_delta: 0, victim_nation_rep_delta: 0}}

      tier == :city ->
        {:blocked, :city_no_damage}

      attacker[:kind] == :world ->
        {:legal, :world, %{reputation_delta: 0, victim_nation_rep_delta: 0}}

      attacker[:kind] == :beast or Map.get(victim, :kind) == :beast ->
        {:legal, :wildlife, %{reputation_delta: 0, victim_nation_rep_delta: 0}}

      tier == :null_sec ->
        {:legal, :null_sec, %{reputation_delta: 0, victim_nation_rep_delta: 0}}

      :criminal in victim_flags or :suspect in victim_flags ->
        {:legal, :flagged_target, %{reputation_delta: 0, victim_nation_rep_delta: 0}}

      Map.get(ctx, :active_guild_war?, false) ->
        {:legal, :formal_war,
         %{reputation_delta: 0, victim_nation_rep_delta: war_hit_rep_delta(attacker, victim)}}

      Map.get(ctx, :both_warring_militia?, false) ->
        {:legal, :militia_war,
         %{reputation_delta: 0, victim_nation_rep_delta: war_hit_rep_delta(attacker, victim)}}

      tier == :warzone and Map.get(ctx, :nations_at_war?, false) ->
        {:legal, :warzone_combat,
         %{reputation_delta: 0, victim_nation_rep_delta: war_hit_rep_delta(attacker, victim)}}

      Reputation.standing_tier(victim_zone_rep) == :hostile ->
        {:legal, :outlaw_in_zone, %{reputation_delta: 0, victim_nation_rep_delta: 0}}

      true ->
        {:crime,
         %{
           flag: :criminal,
           flag_duration_s: @default_crime_flag_s,
           notify_guards: true,
           zone_sovereign_id: Map.get(zone, :sovereign_id),
           reputation_delta: @default_crime_rep_delta
         }}
    end
  end

  defp war_hit_rep_delta(attacker, victim) do
    a_nation = Map.get(attacker, :nation_id)
    v_nation = Map.get(victim, :nation_id)

    if is_integer(v_nation) and v_nation > 0 and a_nation != v_nation,
      do: @default_war_hit_rep_delta,
      else: 0
  end
end
