defmodule WorldServer.SovereigntyHubTest do
  @moduledoc """
  只测试（Sov-4 集成）：
  - `WorldServer.SovereigntyHub` 锚定权限（`:manage_sov_hub`）与零安准入门禁；
  - 定时推进（锚定完成自动将 `ZoneGrid` 主权赋予联盟，停服跨越到期时间戳冷重启后自动推进并剥夺主权）；
  - 核心体素被摧毁立即触发主权剥夺回调与 `sovereignty_hub_transition` 结构化日志。
  """
  use ExUnit.Case, async: false

  alias DataService.{Economy, Orgs, Repo, SovereigntyHubs}
  alias DataService.Schema.{Character, Org, OrgMembership, OrgRole, OrgStanding}
  alias WorldServer.{Sovereignty, SovereigntyHub}

  setup_all do
    MmoTest.Database.start!()
    :ok
  end

  setup do
    Ecto.Adapters.SQL.query!(Repo, "DELETE FROM sovereignty_hubs", [])
    Ecto.Adapters.SQL.query!(Repo, "DELETE FROM sovereignty_zone_cells", [])
    Ecto.Adapters.SQL.query!(Repo, "DELETE FROM sovereignty_zones", [])
    Repo.delete_all(OrgMembership)
    Repo.delete_all(OrgRole)
    Repo.update_all(Character, set: [guild_id: nil, nation_id: nil])
    Repo.delete_all(OrgStanding)
    Repo.update_all(Org, set: [executor_guild_id: nil, nation_id: nil])
    Repo.delete_all(Org)
    Repo.delete_all(Character)
    :ok
  end

  defp billing_pair(first, second, offset) do
    {:ok, alliance} = Orgs.ensure_alliance("计费联盟")
    sov = start_supervised!({Sovereignty, name: nil})

    hub =
      start_supervised!(
        {SovereigntyHub, name: nil, sovereignty_server: sov, auto_tick_ms: :disabled}
      )

    actor = %{nation_id: alliance.id, guild_permissions: [:manage_sov_hub]}
    t = ~U[2026-12-01 00:00:00.000000Z]

    ids =
      for {zone, fuel, delay} <- [{1, first, 0}, {2, second, offset}] do
        {:ok, _} =
          Sovereignty.seed_zone_with_cells(
            sov,
            %{
              world_id: "qinglan",
              zone_id: zone,
              name: "计费#{zone}",
              security_tier: :null_sec,
              sovereign_id: nil,
              tax_bps: 0
            },
            [{zone, 0}]
          )

        {:ok, saved} =
          SovereigntyHub.anchor_hub(
            hub,
            actor,
            %{
              world_id: "qinglan",
              zone_id: zone,
              anchor: {zone * 32, 1, 1},
              initial_fuel: fuel,
              base_hourly_fuel: 78
            },
            now_utc: DateTime.add(t, delay)
          )

        saved.id
      end

    {hub, sov, ids, t}
  end

  for mode <- [:direct, :split] do
    test "两座同时激活，90 燃料按 97 每小时在同一秒断供 #{mode}" do
      {hub, _, ids, t} = billing_pair(90, 90, 0)
      if unquote(mode == :split), do: SovereigntyHub.tick(hub, DateTime.add(t, 24, :hour))
      :ok = SovereigntyHub.tick(hub, DateTime.add(t, 25, :hour))

      for id <- ids do
        saved = SovereigntyHubs.get_hub(id)
        assert saved.state == :low_fuel
        assert saved.fuel_updated_at == DateTime.add(t, 86400 + 3341)
        assert saved.fuel_units == 0 and saved.fuel_remainder == 0
      end
    end
  end

  test "前一座宽限到期后降低费率，冷启沿用已付半单位" do
    {hub, sov, [first, second], t} = billing_pair(0, 85, 72 * 3600 - 1800)
    cutoff = DateTime.add(t, 96, :hour)
    :ok = SovereigntyHub.tick(hub, cutoff)
    assert SovereigntyHubs.get_hub(first).state == :expired
    assert %{fuel_units: 37, fuel_remainder: 1800} = SovereigntyHubs.get_hub(second)
    stop_supervised!(SovereigntyHub)

    start_supervised!(
      {SovereigntyHub,
       name: nil,
       sovereignty_server: sov,
       auto_tick_ms: :disabled,
       initial_tick_now_utc: DateTime.add(cutoff, 1800)}
    )

    assert %{state: :low_fuel, fuel_units: 0, fuel_remainder: 0} =
             saved = SovereigntyHubs.get_hub(second)

    assert saved.fuel_updated_at == DateTime.add(cutoff, 1685)
  end

  test "零安主权核心全生命周期：权限校验、锚定自动赋权、停服冷重启断供自动失权与核心被毁触发剥夺回调" do
    {:ok, qinglan} = Orgs.ensure_nation("青岚国")
    {:ok, guild_a} = Orgs.ensure_guild("星火公会", nil)
    {:ok, alliance} = Orgs.create_alliance("苍穹联盟", guild_a.id)

    {:ok, sov} = Sovereignty.start_link(name: nil, worlds: ["qinglan"])

    # 定义高安区 zone 1 与无主零安区 zone 10 / zone 11
    {:ok, _} =
      Sovereignty.define_zone(sov, %{
        world_id: "qinglan",
        zone_id: 1,
        name: "青岚高安",
        sovereign_id: qinglan.id,
        security_tier: :high_sec
      })

    {:ok, _} = Sovereignty.assign_zone_rect(sov, "qinglan", 1, {{0, 0}, {31, 31}})

    for zid <- [10, 11] do
      {:ok, _} =
        Sovereignty.define_zone(sov, %{
          world_id: "qinglan",
          zone_id: zid,
          name: "苍原零安#{zid}",
          sovereign_id: nil,
          security_tier: :null_sec
        })

      x0 = zid * 32
      {:ok, _} = Sovereignty.assign_zone_rect(sov, "qinglan", zid, {{x0, 0}, {x0 + 31, 31}})
    end

    parent = self()

    {:ok, hub_srv} =
      SovereigntyHub.start_link(
        name: nil,
        sovereignty_server: sov,
        auto_tick_ms: :disabled,
        on_sovereignty_lost_fn: fn world_id, zone_id, prev_sov, reason ->
          send(parent, {:sov_lost, world_id, zone_id, prev_sov, reason})
        end
      )

    t0 = ~U[2026-12-14 00:00:00Z]

    leader = %{
      cid: 1,
      guild_id: guild_a.id,
      nation_id: alliance.id,
      guild_permissions: [:manage_sov_hub]
    }

    builder = %{
      cid: 2,
      guild_id: guild_a.id,
      nation_id: alliance.id,
      guild_permissions: [:build_on_guild_plot]
    }

    # 1. 无 manage_sov_hub 权限拒绝；非零安区拒绝
    assert {:error, :sov_hub_permission_required} =
             SovereigntyHub.anchor_hub(
               hub_srv,
               builder,
               %{world_id: "qinglan", zone_id: 10, anchor: {325, 10, 5}, initial_fuel: 200},
               now_utc: t0
             )

    assert {:error, :not_null_sec_zone} =
             SovereigntyHub.anchor_hub(
               hub_srv,
               leader,
               %{world_id: "qinglan", zone_id: 1, anchor: {5, 10, 5}, initial_fuel: 200},
               now_utc: t0
             )

    # 2. 合法在零安 zone 10 锚定核心，同区重复锚定被拒
    {:ok, hub10} =
      SovereigntyHub.anchor_hub(
        hub_srv,
        leader,
        %{world_id: "qinglan", zone_id: 10, anchor: {325, 10, 5}, initial_fuel: 200},
        now_utc: t0
      )

    assert hub10.state == :anchoring

    assert {:error, :zone_already_has_hub} =
             SovereigntyHub.anchor_hub(
               hub_srv,
               leader,
               %{world_id: "qinglan", zone_id: 10, anchor: {330, 10, 5}, initial_fuel: 200},
               now_utc: t0
             )

    # 3. 推进 24h：锚定完成，zone 10 主权自动切给苍穹联盟
    :ok = SovereigntyHub.tick(hub_srv, ~U[2026-12-15 00:00:00Z])
    assert %{sovereign_id: a_id} = Sovereignty.inspect_zone(sov, "qinglan", {325, 5})
    assert a_id == alliance.id

    treasury = {:org, alliance.id}
    before = SovereigntyHubs.get_hub(hub10.id).fuel_units
    opts = [fuel_unit_price: 3, idempotency_key: "refuel-#{hub10.id}"]

    assert {:error, :insufficient_funds} =
             SovereigntyHub.refuel_hub(hub_srv, leader, hub10.id, 2, opts)

    assert SovereigntyHubs.get_hub(hub10.id).fuel_units == before
    assert {:ok, _} = Economy.grant("seed-#{hub10.id}", treasury, 6)
    sink = Economy.balance({:system, :sink})

    assert {:error, :invalid_fuel_unit_price} =
             SovereigntyHub.refuel_hub(hub_srv, leader, hub10.id, 2, fuel_unit_price: -1)

    for _ <- 1..2 do
      assert {:ok, saved} = SovereigntyHub.refuel_hub(hub_srv, leader, hub10.id, 2, opts)
      assert saved.fuel_units == before + 2
    end

    assert Economy.balance(treasury) == 0
    assert Economy.balance({:system, :sink}) == sink + 6
    assert %{ok: true, total_balance: 0} = Economy.audit_zero_sum()

    # 4. 模拟停服冷重启并跨过 10 天（燃料耗尽 + 72h 断供宽限期满）→ 启动自推进自动吊销主权，零幽灵主权
    GenServer.stop(hub_srv)

    {:ok, hub_srv2} =
      SovereigntyHub.start_link(
        name: nil,
        sovereignty_server: sov,
        auto_tick_ms: :disabled,
        initial_tick_now_utc: ~U[2026-12-25 00:00:00Z],
        on_sovereignty_lost_fn: fn world_id, zone_id, prev_sov, reason ->
          send(parent, {:sov_lost, world_id, zone_id, prev_sov, reason})
        end
      )

    assert %{sovereign_id: nil} = Sovereignty.inspect_zone(sov, "qinglan", {325, 5})
    assert_received {:sov_lost, "qinglan", 10, ^a_id, :fuel_exhausted}

    # 5. 在 zone 11 锚定并激活后，模拟实体核心体素被摧毁 → 立即剥夺主权并回调
    {:ok, hub11} =
      SovereigntyHub.anchor_hub(
        hub_srv2,
        leader,
        %{world_id: "qinglan", zone_id: 11, anchor: {357, 10, 5}, initial_fuel: 500},
        now_utc: ~U[2026-12-25 00:00:00Z]
      )

    :ok = SovereigntyHub.tick(hub_srv2, ~U[2026-12-26 00:00:00Z])
    assert %{sovereign_id: ^a_id} = Sovereignty.inspect_zone(sov, "qinglan", {357, 5})

    {:ok, destroyed} =
      SovereigntyHub.report_core_destroyed(hub_srv2, hub11.id, nil,
        now_utc: ~U[2026-12-26 01:00:00Z]
      )

    assert destroyed.state == :expired
    assert %{sovereign_id: nil} = Sovereignty.inspect_zone(sov, "qinglan", {357, 5})
    assert_received {:sov_lost, "qinglan", 11, ^a_id, :core_destroyed}

    GenServer.stop(hub_srv2)
    GenServer.stop(sov)
  end
end
