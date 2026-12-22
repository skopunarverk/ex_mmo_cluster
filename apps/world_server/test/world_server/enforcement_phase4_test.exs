defmodule WorldServer.EnforcementPhase4Test do
  use ExUnit.Case, async: true

  alias WorldServer.Enforcement
  alias MmoContracts.CombatLegality

  setup do
    name = :"enforcement_test_#{System.unique_integer([:positive])}"
    {:ok, pid} = Enforcement.start_link(name: name)
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    %{enf: pid}
  end

  test "犯罪挂旗、卫兵真实案件授权城区执法、以及离线严格停计的在线刑期闭环", %{enf: enf} do
    t0 = 1_000_000

    # 1. 犯罪登记：900s 罪犯标记生效，非执法案件卫兵无权在城区出手
    {:ok, crim} =
      Enforcement.record_crime(enf, %{
        source_id: 42,
        zone_sovereign_id: 10,
        flag_duration_s: 900,
        now_ms: t0
      })

    assert crim.crime_count == 1
    assert Enforcement.criminal_flags(enf, 42, t0 + 10_000) == [:criminal]
    refute Enforcement.enforcing?(enf, 9001, 42)

    # 2. 卫兵接警立案：仅本案目标 42 在城区获 guard_enforcing?: true，旁观玩家 43 仍被城区保护
    :ok = Enforcement.open_guard_case(enf, 9001, 42, 10, t0 + 1_000)
    assert Enforcement.enforcing?(enf, 9001, 42)
    refute Enforcement.enforcing?(enf, 9001, 43)

    assert {:legal, :npc_enforcement, _} =
             CombatLegality.evaluate(%{
               zone: %{security_tier: :city, sovereign_id: 10},
               attacker: %{kind: :npc, cid: 9001},
               victim: %{
                 kind: :player,
                 id: 42,
                 flags: Enforcement.criminal_flags(enf, 42, t0 + 2_000)
               },
               guard_enforcing?: Enforcement.enforcing?(enf, 9001, 42)
             })

    assert {:blocked, :city_no_damage} =
             CombatLegality.evaluate(%{
               zone: %{security_tier: :city, sovereign_id: 10},
               attacker: %{kind: :npc, cid: 9001},
               victim: %{kind: :player, id: 43, flags: []},
               guard_enforcing?: Enforcement.enforcing?(enf, 9001, 43)
             })

    # 3. 制服入狱：按犯罪国监狱广场判处 180s 在线刑期，并自动结案清旗
    {:ok, sentence} =
      Enforcement.subdue_criminal(enf, 42, 10,
        now_ms: t0 + 5_000,
        duration_ms: 180_000,
        prison_pos: {12.0, 514.0, -8.0},
        online?: true
      )

    assert sentence.sovereign_id == 10
    assert sentence.prison_pos == {12.0, 514.0, -8.0}
    assert sentence.remaining_ms == 180_000
    refute Enforcement.enforcing?(enf, 9001, 42)
    assert Enforcement.criminal_flags(enf, 42, t0 + 6_000) == []

    # 在线服刑 60s -> 剩 120s
    assert {:imprisoned, %{remaining_ms: 120_000, online?: true}} =
             Enforcement.sentence_status(enf, 42, t0 + 65_000)

    # 离线 10 分钟（600_000ms）：刑期严格停计，仍剩 120s！
    assert {:imprisoned, %{remaining_ms: 120_000, online?: false}} =
             Enforcement.set_online(enf, 42, false, t0 + 65_000)

    assert {:imprisoned, %{remaining_ms: 120_000, online?: false}} =
             Enforcement.sentence_status(enf, 42, t0 + 665_000)

    # 重新上线后继续服刑 120s -> 刑满释放
    assert {:imprisoned, %{remaining_ms: 120_000, online?: true}} =
             Enforcement.set_online(enf, 42, true, t0 + 665_000)

    assert {:imprisoned, %{remaining_ms: 20_000, online?: true}} =
             Enforcement.sentence_status(enf, 42, t0 + 765_000)

    assert :free == Enforcement.sentence_status(enf, 42, t0 + 785_000)
  end
end
