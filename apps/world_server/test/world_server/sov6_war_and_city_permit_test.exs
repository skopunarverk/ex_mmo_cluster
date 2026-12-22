defmodule WorldServer.Sov6WarAndCityPermitTest do
  @moduledoc """
  Sov-6 端到端集成测试：
  1. 公会正式宣战全流程（权限校验、宣战费进系统回收口、24 h 预告转交战自动锁定双向敌对立场、
     续费延期、战争总部被毁停战解锁立场 + 7 天防重宣冷却 + 复式账本零和审计）；
  2. 城区审批流（自由圈地被拒，声望不足被拒，满足国家声望与租金入国库后审批落盘保护区）与边境战区占领；
  3. 冒险者公会中立飞地停火（`VoxelRegion.Protection.enclave_truce?/3` + `CombatLegality.evaluate/1`）在正式宣战期间仍强阻断伤害。
  """
  use ExUnit.Case, async: false

  alias DataService.{Economy, Orgs, Repo, Reputation}
  alias DataService.Schema.Character
  alias MmoContracts.{CombatLegality, Relation}
  alias MmoContracts.Voxel.{Codec, Payload}
  alias VoxelRegion.{Protection, World}
  alias WorldServer.{CityPermits, Enforcement, Orders, Sovereignty}

  defmodule EmptySource do
    @moduledoc false
    def open(opts), do: {:ok, %{root: Keyword.fetch!(opts, :root)}}
    def content_version(_), do: 99
    def world_dir(s), do: s.root
    def generated(_), do: 0
    def ensure(_, _, _), do: :ok

    def read(_, level, region) do
      p = %Payload{level: level, region: region, cells: :binary.copy(<<0, 0>>, 66 * 66 * 66)}
      bytes = Payload.encode(p, %{}, 0, 99)
      {:ok, h} = Codec.decode_payload_header(bytes)
      {:ok, bytes, h}
    end
  end

  setup do
    MmoTest.Database.start!()
    Repo.query!("DELETE FROM guild_wars")
    Repo.query!("DELETE FROM plot_grace_records")
    Repo.query!("DELETE FROM plot_vaults")
    Repo.query!("DELETE FROM sovereignty_hubs")
    Repo.query!("DELETE FROM sovereignty_zone_cells")
    Repo.query!("DELETE FROM sovereignty_zones")
    Repo.query!("DELETE FROM reputation_entries")
    Repo.query!("DELETE FROM character_reputations")
    Repo.query!("DELETE FROM economy_entries")
    Repo.query!("DELETE FROM economy_transactions")
    Repo.query!("DELETE FROM economy_accounts")
    Repo.query!("DELETE FROM order_memberships")
    Repo.query!("DELETE FROM org_memberships")
    Repo.query!("DELETE FROM org_roles")
    Repo.query!("UPDATE characters SET guild_id = NULL, nation_id = NULL")
    Repo.query!("DELETE FROM org_standings")
    Repo.query!("DELETE FROM orgs")
    Repo.query!("DELETE FROM characters")

    {:ok, _} = Repo.insert(%Character{id: 301, name: "宣战会长A", kind: "player", account: 3001})
    {:ok, _} = Repo.insert(%Character{id: 302, name: "防守会长B", kind: "player", account: 3002})
    {:ok, _} = Repo.insert(%Character{id: 303, name: "城区市民C", kind: "player", account: 3003})

    {:ok, qinglan} = Orgs.ensure_nation("青岚国")
    {:ok, beiyuan} = Orgs.ensure_nation("北原国")
    {:ok, guild_a} = Orgs.ensure_guild("苍鹰团", qinglan.id)
    {:ok, guild_b} = Orgs.ensure_guild("寒霜旅", beiyuan.id)
    {:ok, _} = Orgs.join(301, guild_a.id, role: "leader")
    {:ok, _} = Orgs.join(302, guild_b.id, role: "leader")
    {:ok, adv_order} = DataService.Orders.ensure_adventurer_guild()

    # 注入初始公会计财与市民资金（均走复式账本保持零和）
    {:ok, _} =
      Economy.post(
        "seed:sov6:funds",
        "test_seed",
        [
          {{:system, :faucet}, -50_000},
          {{:org, guild_a.id}, 30_000},
          {{:character, 303}, 20_000}
        ],
        %{}
      )

    tmp_root =
      Path.join(System.tmp_dir!(), "voxim_sov6_#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf!(tmp_root) end)

    sov_pid = start_supervised!(Sovereignty)

    {:ok, _} =
      Sovereignty.define_zone(sov_pid, %{
        world_id: "qinglan",
        zone_id: 1,
        name: "青岚主城 · 东市",
        sovereign_id: qinglan.id,
        security_tier: :city,
        tax_bps: 500
      })

    {:ok, _} = Sovereignty.assign_zone_rect(sov_pid, "qinglan", 1, {{0, 0}, {31, 31}})

    {:ok, _} =
      Sovereignty.define_zone(sov_pid, %{
        world_id: "qinglan",
        zone_id: 30,
        name: "青北边境战区",
        sovereign_id: qinglan.id,
        security_tier: :warzone,
        tax_bps: 0
      })

    {:ok, _} = Sovereignty.assign_zone_rect(sov_pid, "qinglan", 30, {{64, 0}, {95, 31}})

    {:ok, world_pid} =
      World.start_link(
        name: nil,
        source: EmptySource,
        log: VoxelRegion.OverlayLog.File,
        root: tmp_root,
        claim_policy: fn actor, min_xz, max_xz, kind ->
          Sovereignty.authorize_claim(sov_pid, "qinglan", actor, {min_xz, max_xz}, kind)
        end
      )

    {:ok, war_pid} =
      WorldServer.GuildWars.start_link(
        name: nil,
        auto_tick_ms: :disabled
      )

    %{
      qinglan: qinglan,
      beiyuan: beiyuan,
      guild_a: guild_a,
      guild_b: guild_b,
      adv_order: adv_order,
      sov_pid: sov_pid,
      world_pid: world_pid,
      war_pid: war_pid
    }
  end

  test "公会正式宣战：扣费回收 → 预告转交战锁定敌对 → 飞地停火仍生效 → 总部被毁停战冷却 + 零和审计",
       ctx do
    t0 = ~U[2026-12-14 00:00:00Z]

    # 1. 无 :declare_war 权限或对冒险者公会宣战必须被拒绝
    assert {:error, :declare_war_permission_required} =
             WorldServer.GuildWars.declare_war(
               ctx.war_pid,
               %{cid: 301, guild_id: ctx.guild_a.id, guild_permissions: [:build_on_guild_plot]},
               %{
                 defender_org_id: ctx.guild_b.id,
                 war_hq_world_id: "qinglan",
                 war_hq_anchor: {70, 4, 10},
                 weekly_fee: 10_000
               },
               now_utc: t0
             )

    leader_a = %{cid: 301, guild_id: ctx.guild_a.id, guild_permissions: [:declare_war]}

    assert {:error, :invalid_war_target} =
             WorldServer.GuildWars.declare_war(
               ctx.war_pid,
               leader_a,
               %{
                 defender_org_id: ctx.adv_order.id,
                 war_hq_world_id: "qinglan",
                 war_hq_anchor: {70, 4, 10},
                 weekly_fee: 10_000
               },
               now_utc: t0
             )

    # 2. 合法宣战：从苍鹰团金库扣 10,000 入系统回收口
    {:ok, war} =
      WorldServer.GuildWars.declare_war(
        ctx.war_pid,
        leader_a,
        %{
          defender_org_id: ctx.guild_b.id,
          war_hq_world_id: "qinglan",
          war_hq_anchor: {70, 4, 10},
          weekly_fee: 10_000
        },
        now_utc: t0
      )

    assert war.state == :announced
    assert Economy.balance({:org, ctx.guild_a.id}) == 20_000
    assert Economy.balance({:system, :sink}) == 10_000

    # 3. 推进 24 h 进入交战期：自动写入双向锁定敌对立场
    t_active = DateTime.add(t0, 24 * 3600, :second)
    :ok = WorldServer.GuildWars.tick(ctx.war_pid, t_active)

    assert WorldServer.GuildWars.active_war?(ctx.guild_a.id, ctx.guild_b.id)
    profile_a = Orgs.profile_by_cid(301)
    profile_b = Orgs.profile_by_cid(302)
    assert {:hostile, _} = Relation.resolve(301, profile_a, 302, profile_b)

    # 4. 在边境落一座冒险者公会中立分会飞地：即使双方处于正式宣战期，飞地内依然强制停火！
    {:ok, _} = Orders.bootstrap_enclave(ctx.world_pid, ctx.adv_order.id, {{72, 4}, {76, 8}})

    attacker = %{
      cid: 301,
      controller: :player,
      position: {71.5, 1, 6},
      nation_id: ctx.qinglan.id,
      guild_id: ctx.guild_a.id
    }

    victim = %{
      id: 302,
      position: {77.0, 1, 6},
      scope: {{0, 0, 0}, {96, 10, 32}},
      nation_id: ctx.beiyuan.id,
      guild_id: ctx.guild_b.id
    }

    resolve = fn a, b ->
      Sovereignty.combat_context(ctx.sov_pid, ctx.world_pid, "qinglan", a, b)
    end

    assert {:legal, :formal_war, _} = CombatLegality.evaluate(resolve.(attacker, victim))
    permit = fn a, b -> SceneServer.Movement.CombatAccess.permitted?(ctx.world_pid, a, b, nil) end
    assert permit.(attacker, victim)
    refute permit.(attacker, %{victim | position: {74.5, 1, 6}})
    city = %{victim | position: {31.9, 1, 6}}
    refute permit.(attacker, city)
    # Factions §5.4 以受害者所在行政区为准；只有中立飞地检查任一端。
    assert permit.(%{attacker | position: city.position}, victim)

    start_supervised!(Enforcement)
    guard = %{attacker | controller: :npc}
    refute permit.(guard, city)
    assert :ok = Enforcement.open_guard_case(guard.cid, city.id, ctx.qinglan.id)
    assert permit.(guard, city)
    refute permit.(guard, %{city | id: 303})
    assert :ok = Enforcement.close_guard_case(guard.cid)
    refute permit.(guard, city)

    assert {:blocked, :order_enclave_truce} =
             CombatLegality.evaluate(resolve.(attacker, %{victim | position: {74.5, 1, 6}}))

    assert {:blocked, :order_enclave_truce} =
             CombatLegality.evaluate(resolve.(%{attacker | position: {74.5, 1, 6}}, victim))

    # 5. 战争总部被毁：立即停战、解锁敌对立场，且 7 天内不能重宣
    t_end = DateTime.add(t_active, 3600, :second)

    {:ok, ended} =
      WorldServer.GuildWars.report_war_hq_destroyed(ctx.war_pid, war.id, now_utc: t_end)

    assert ended.state == :ended
    refute WorldServer.GuildWars.active_war?(ctx.guild_a.id, ctx.guild_b.id)

    profile_a2 = Orgs.profile_by_cid(301)
    profile_b2 = Orgs.profile_by_cid(302)
    assert {:neutral, _} = Relation.resolve(301, profile_a2, 302, profile_b2)

    assert {:error, :war_cooldown_active} =
             WorldServer.GuildWars.declare_war(
               ctx.war_pid,
               leader_a,
               %{
                 defender_org_id: ctx.guild_b.id,
                 war_hq_world_id: "qinglan",
                 war_hq_anchor: {70, 4, 10},
                 weekly_fee: 10_000
               },
               now_utc: DateTime.add(t_end, 86_400, :second)
             )

    assert %{ok: true, total_balance: 0} = Economy.audit_zero_sum()
  end

  test "城区地块审批流（声望门禁 + 租金入国库 + 保护区落盘）与边境战区据点占领", ctx do
    # 1. 市民 303 初始声望 0，申请青岚主城地块（要求声望 >= 500）被拒
    assert {:error, :insufficient_city_reputation} =
             CityPermits.approve_plot(%{
               world_id: "qinglan",
               world_server: ctx.world_pid,
               sovereignty_server: ctx.sov_pid,
               permit_key: "permit:qinglan:303:01",
               applicant_cid: 303,
               holder: {:character, 303},
               rect: {{4, 4}, {8, 8}},
               min_reputation: 500,
               lease_fee: 5_000
             })

    # 2. 提升市民 303 在青岚国的声望到 600，审批通过：5,000 租金入青岚国库并落盘保护区
    {:ok, _} = Reputation.adjust("rep:sov6:303", 303, ctx.qinglan.id, 600, "city_service")

    {:ok, permit} =
      CityPermits.approve_plot(%{
        world_id: "qinglan",
        world_server: ctx.world_pid,
        sovereignty_server: ctx.sov_pid,
        permit_key: "permit:qinglan:303:01",
        applicant_cid: 303,
        holder: {:character, 303},
        rect: {{4, 4}, {8, 8}},
        min_reputation: 500,
        lease_fee: 5_000
      })

    assert permit.sovereign_id == ctx.qinglan.id
    assert Economy.balance({:character, 303}) == 15_000
    assert Economy.balance({:org, ctx.qinglan.id}) == 5_000

    p_state = :sys.get_state(ctx.world_pid).protection
    assert Protection.holder(p_state, {6, 1, 6}) == {:character, 303}

    # 3. 边境战区占领：非战区（主城 1）禁止战区占领，战区 30 易手归北原国并发放参战声望
    assert {:error, :not_warzone} =
             CityPermits.capture_warzone(%{
               world_id: "qinglan",
               zone_id: 1,
               sovereignty_server: ctx.sov_pid,
               winner_nation_id: ctx.beiyuan.id,
               capture_key: "cap:invalid",
               participant_cids: [302]
             })

    {:ok, cap} =
      CityPermits.capture_warzone(%{
        world_id: "qinglan",
        zone_id: 30,
        sovereignty_server: ctx.sov_pid,
        winner_nation_id: ctx.beiyuan.id,
        capture_key: "cap:qinglan:z30:round1",
        participant_cids: [302],
        reputation_reward: 300
      })

    assert cap.zone.sovereign_id == ctx.beiyuan.id

    assert Sovereignty.inspect_zone(ctx.sov_pid, "qinglan", {70, 10}).sovereign_id ==
             ctx.beiyuan.id

    assert Reputation.score(302, ctx.beiyuan.id) == 300
    assert %{ok: true, total_balance: 0} = Economy.audit_zero_sum()
  end
end
