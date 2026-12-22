defmodule MmoContracts.HarmLegalityTest do
  use ExUnit.Case, async: true
  alias MmoContracts.Harm

  @scope {{0, 0, 0}, {3, 3, 3}}
  @a {0, 0, 0}
  @b {2, 1, 1}
  @war %{zone: %{security_tier: :high_sec}, active_guild_war?: true}

  test "范围优先，空上下文保持旧许可" do
    for ctx <- [nil, %{}] do
      assert Harm.permitted?(@scope, @a, @b, ctx)
      refute Harm.permitted?(nil, @a, @b, ctx)
    end

    assert {:error, :outside_scope} = Harm.evaluate_harm(@scope, @a, {3, 1, 1}, @war)
  end

  test "正式交战允许，飞地覆盖交战，城区拒绝玩家且保留卫兵执法" do
    assert {:ok, %{reason: :formal_war, damage_allowed?: true}} =
             Harm.evaluate_harm(@scope, @a, @b, @war)

    assert {:ok, %{reason: :crime, damage_allowed?: true, effects: %{flag: :criminal}}} =
             Harm.evaluate_harm(@scope, @a, @b, %{@war | active_guild_war?: false})

    enclave = Map.put(@war, :in_order_enclave?, true)
    refute Harm.permitted?(@scope, @a, @b, enclave)
    assert {:error, :order_enclave_truce} = Harm.evaluate_harm(@scope, @a, @b, enclave)
    city = %{@war | zone: %{security_tier: :city}}
    assert {:error, :city_no_damage} = Harm.evaluate_harm(@scope, @a, @b, city)

    # Phase 4：城区不再放行所有非玩家（野兽与非执法 NPC 一律禁伤），仅持真实执法案件的卫兵 NPC 获放行。
    assert {:error, :city_no_damage} =
             Harm.evaluate_harm(@scope, @a, @b, Map.put(city, :attacker, %{kind: :beast}))

    assert {:error, :city_no_damage} =
             Harm.evaluate_harm(@scope, @a, @b, Map.put(city, :attacker, %{kind: :npc}))

    assert Harm.permitted?(
             @scope,
             @a,
             @b,
             city |> Map.put(:attacker, %{kind: :npc}) |> Map.put(:guard_enforcing?, true)
           )
  end
end
