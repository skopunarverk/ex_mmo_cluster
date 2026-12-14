defmodule MmoContracts.SovereigntyHubTest do
  @moduledoc """
  只测试（Sov-4 纯状态机）：零安实体主权核心（SovHub）的边际递增燃料公式、
  固定易伤窗口（含跨午夜）、确定性时间推演（锚定→活跃→断供预警→失效）与核心摧毁跃迁。
  """
  use ExUnit.Case, async: true
  @moduletag :t0

  alias MmoContracts.SovereigntyHub

  test "边际递增燃料公式随联盟核心数量单调递增，避免无成本寡头圈地" do
    assert SovereigntyHub.hourly_fuel_cost(1, 100) == 100
    assert SovereigntyHub.hourly_fuel_cost(2, 100) == 125
    assert SovereigntyHub.hourly_fuel_cost(5, 100) == 200
    assert SovereigntyHub.hourly_fuel_cost(9, 100) == 300
  end

  test "固定攻防易伤窗口精确处理正常时段与跨午夜时段" do
    w1 = %{start_hour_utc: 12, duration_hours: 2}
    assert SovereigntyHub.in_vulnerability_window?(w1, ~U[2026-12-14 12:00:00Z])
    assert SovereigntyHub.in_vulnerability_window?(w1, ~U[2026-12-14 13:59:59Z])
    refute SovereigntyHub.in_vulnerability_window?(w1, ~U[2026-12-14 14:00:00Z])
    refute SovereigntyHub.in_vulnerability_window?(w1, ~U[2026-12-14 11:59:59Z])

    # 跨午夜：23:00 UTC 起持续 2 小时 → 覆盖 23:00..23:59 与 00:00..00:59
    w2 = %{start_hour_utc: 23, duration_hours: 2}
    assert SovereigntyHub.in_vulnerability_window?(w2, ~U[2026-12-14 23:30:00Z])
    assert SovereigntyHub.in_vulnerability_window?(w2, ~U[2026-12-15 00:45:00Z])
    refute SovereigntyHub.in_vulnerability_window?(w2, ~U[2026-12-15 01:00:00Z])
  end

  test "完整确定性时间推演：锚定公示(24h) → 活跃扣燃料 → 断供预警(72h) → 失效，以及中途补料恢复" do
    t0 = ~U[2026-12-14 00:00:00Z]

    hub =
      SovereigntyHub.new(%{
        world_id: "qinglan",
        zone_id: 10,
        alliance_id: 50,
        anchor: {1000, 10, 1000},
        fuel_units: 200,
        base_hourly_fuel: 100,
        now_utc: t0
      })

    assert hub.state == :anchoring
    assert hub.next_transition_at == ~U[2026-12-15 00:00:00Z]

    # 12 小时仍在锚定中
    {h12, []} = SovereigntyHub.advance(hub, ~U[2026-12-14 12:00:00Z], 1)
    assert h12.state == :anchoring

    # 24 小时整：锚定完成 → active，触发 {:activate_sovereignty, 50}
    {h24, events24} = SovereigntyHub.advance(h12, ~U[2026-12-15 00:00:00Z], 1)
    assert h24.state == :active
    assert h24.fuel_units == 200
    assert {:activate_sovereignty, 50} in events24

    # 活跃运行 1 小时（1 座核心耗 100 燃料）→ 剩余 100
    {h25, []} = SovereigntyHub.advance(h24, ~U[2026-12-15 01:00:00Z], 1)
    assert h25.state == :active
    assert h25.fuel_units == 100

    # 再过 1 小时耗尽 → 自动进入 low_fuel 并设置 72h 断供截止
    {h26, events26} = SovereigntyHub.advance(h25, ~U[2026-12-15 02:00:00Z], 1)
    assert h26.state == :low_fuel
    assert h26.fuel_units == 0
    assert h26.next_transition_at == ~U[2026-12-18 02:00:00Z]
    assert :entered_low_fuel in events26

    # 断供宽限期内补料 → 立刻恢复 active
    {:ok, refueled} = SovereigntyHub.refuel(h26, 300, ~U[2026-12-16 00:00:00Z])
    assert refueled.state == :active
    assert refueled.fuel_units == 300
    assert refueled.next_transition_at == nil

    # 一次性跨越极长停服窗口（直接快进 10 天）→ 自动历经耗尽 → 72h 断供 → expired 并吊销主权
    {expired, events_exp} = SovereigntyHub.advance(refueled, ~U[2026-12-26 00:00:00Z], 1)
    assert expired.state == :expired
    assert expired.fuel_units == 0
    assert {:revoke_sovereignty, 50, :fuel_exhausted} in events_exp
  end

  test "攻防争夺严格受易伤窗口约束；核心摧毁立即剥夺主权" do
    t0 = ~U[2026-12-15 00:00:00Z]

    active_hub =
      SovereigntyHub.new(%{
        world_id: "qinglan",
        zone_id: 10,
        alliance_id: 50,
        anchor: {1000, 10, 1000},
        fuel_units: 500,
        vulnerability_window: %{start_hour_utc: 12, duration_hours: 2},
        now_utc: ~U[2026-12-14 00:00:00Z]
      })
      |> SovereigntyHub.advance(t0, 1)
      |> elem(0)

    # 非易伤时段不可宣起攻防
    assert {:error, :outside_vulnerability_window} =
             SovereigntyHub.start_contest(active_hub, 60, ~U[2026-12-15 08:00:00Z])

    # 自己不能攻自己
    assert {:error, :cannot_contest_own_hub} =
             SovereigntyHub.start_contest(active_hub, 50, ~U[2026-12-15 12:30:00Z])

    # 易伤时段内敌对联盟发起攻防 → contested；若窗口结束未被毁则守方胜出回 active
    {:ok, contested} = SovereigntyHub.start_contest(active_hub, 60, ~U[2026-12-15 12:30:00Z])
    assert contested.state == :contested
    assert contested.contest_attacker_id == 60

    {defended, events_def} = SovereigntyHub.advance(contested, ~U[2026-12-15 15:00:00Z], 1)
    assert defended.state == :active
    assert :contest_defended in events_def

    # 攻防期间核心被毁 → 立即吊销旧联盟主权
    {:ok, destroyed, events_dest} =
      SovereigntyHub.destroy_core(contested, 60, ~U[2026-12-15 13:00:00Z])

    assert destroyed.state == :expired
    assert {:revoke_sovereignty, 50, :core_destroyed} in events_dest
  end
end
