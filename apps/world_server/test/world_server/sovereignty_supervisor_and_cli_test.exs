defmodule WorldServer.SovereigntySupervisorAndCliTest do
  @moduledoc """
  Sov-Ops 集成测试（改前红 → 改后绿）：
  - `WorldServer.Sovereignty.Supervisor` 一次性托管 `Sovereignty` / `PlotProtection` / `SovereigntyHub` / `GuildWars`
    并自动把 `SovereigntyHub` 失守事件桥接到 `PlotProtection`；
  - `WorldServer.Sovereignty.CLI` 统一暴露设计稿 §7 规定的只读运维诊断接口
    （`inspect_zone/3`、`list_hubs/2`、`inspect_member/1`、`list_frozen_plots/1`、`list_vaults/1`、`list_wars/0`、`explain_combat_legality/1`）。
  """
  use ExUnit.Case, async: false

  alias DataService.{Economy, Orgs, Repo}
  alias DataService.Schema.Character
  alias MmoContracts.Voxel.{Codec, Payload}
  alias VoxelRegion.World
  alias WorldServer.{Sovereignty, SovereigntyHub}
  alias WorldServer.Sovereignty.{CLI, Supervisor}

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

    # 组织编号可被其他场景复用，重建组织前一并隔离账本及其幂等记录。
    Repo.query!("TRUNCATE economy_entries, economy_transactions, economy_accounts")
    Repo.query!("DELETE FROM guild_wars")
    Repo.query!("DELETE FROM plot_grace_records")
    Repo.query!("DELETE FROM plot_vaults")
    Repo.query!("DELETE FROM sovereignty_hubs")
    Repo.query!("DELETE FROM sovereignty_zone_cells")
    Repo.query!("DELETE FROM sovereignty_zones")
    Repo.query!("DELETE FROM order_memberships")
    Repo.query!("DELETE FROM org_memberships")
    Repo.query!("DELETE FROM org_roles")
    Repo.query!("UPDATE characters SET guild_id = NULL, nation_id = NULL")
    Repo.query!("DELETE FROM org_standings")
    Repo.query!("DELETE FROM orgs")
    Repo.query!("DELETE FROM characters")

    {:ok, _} = Repo.insert(%Character{id: 501, name: "观测测试员", kind: "player", account: 5001})
    {:ok, alliance} = Orgs.ensure_alliance("星海联邦")
    {:ok, guild} = Orgs.ensure_guild("星海哨站", alliance.id)
    {:ok, _} = Orgs.join(501, guild.id, role: "leader")

    tmp_root =
      Path.join(System.tmp_dir!(), "voxim_sov_ops_#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf!(tmp_root) end)

    {:ok, world_pid} =
      World.start_link(
        name: nil,
        source: EmptySource,
        log: VoxelRegion.OverlayLog.File,
        root: tmp_root
      )

    suffix = System.unique_integer([:positive])
    sov_name = :"sov_ops_sov_#{suffix}"
    pp_name = :"sov_ops_pp_#{suffix}"
    hub_name = :"sov_ops_hub_#{suffix}"
    war_name = :"sov_ops_war_#{suffix}"
    sup_name = :"sov_ops_sup_#{suffix}"

    _sup_pid =
      start_supervised!(
        {Supervisor,
         [
           name: sup_name,
           sovereignty_name: sov_name,
           plot_protection_name: pp_name,
           sovereignty_hub_name: hub_name,
           guild_wars_name: war_name,
           world_resolver: fn
             "qinglan" -> {:ok, world_pid}
             _ -> {:error, :world_not_found}
           end,
           auto_tick_ms: :disabled
         ]}
      )

    %{
      alliance: alliance,
      guild: guild,
      world_pid: world_pid,
      sov_name: sov_name,
      hub_name: hub_name,
      pp_name: pp_name,
      war_name: war_name
    }
  end

  test "监督树自动串联 SovHub → PlotProtection，且 CLI 诊断面完整返回分区/核心/成员/冻结/合法性读数",
       ctx do
    t0 = ~U[2026-12-14 00:00:00Z]

    {:ok, _} =
      Sovereignty.define_zone(ctx.sov_name, %{
        world_id: "qinglan",
        zone_id: 50,
        name: "苍原零安 50 区",
        sovereign_id: nil,
        security_tier: :null_sec,
        tax_bps: 250
      })

    {:ok, _} = Sovereignty.assign_zone_rect(ctx.sov_name, "qinglan", 50, {{0, 0}, {31, 31}})

    {:ok, _} =
      World.author_regions(ctx.world_pid, [%{holder: {:character, 501}, min: {4, 4}, max: {6, 6}}])

    actor = %{
      cid: 501,
      guild_id: ctx.guild.id,
      nation_id: ctx.alliance.id,
      guild_permissions: [:manage_sov_hub]
    }

    {:ok, hub} =
      SovereigntyHub.anchor_hub(
        ctx.hub_name,
        actor,
        %{
          world_id: "qinglan",
          zone_id: 50,
          anchor: {10, 4, 10},
          # 固定一小时耗尽的测试前提，面积账单另由 Wire 场景验证。
          base_hourly_fuel: 100,
          initial_fuel: 99,
          vulnerability_window: %{start_hour_utc: 20, duration_hours: 2}
        },
        now_utc: t0
      )

    treasury = {:org, ctx.alliance.id}
    assert {:ok, _} = Economy.grant("cli-seed-#{hub.id}", treasury, 1)
    assert {:ok, _} = SovereigntyHub.refuel_hub(ctx.hub_name, actor, hub.id, 1, now_utc: t0)
    assert Economy.balance(treasury) == 0
    assert %{ok: true, total_balance: 0} = Economy.audit_zero_sum()

    # 推进 24 h 生效
    t_active = DateTime.add(t0, 24 * 3600, :second)
    :ok = SovereigntyHub.tick(ctx.hub_name, t_active)

    cli_opts = [sovereignty_server: ctx.sov_name, hub_server: ctx.hub_name]

    # CLI.inspect_zone 联合输出分区主权与绑定的 SovHub 实时状态
    z = CLI.inspect_zone("qinglan", {10, 10}, cli_opts)
    assert z.zone_id == 50
    assert %{unit_count: 1, scale_tier: :outpost} = z
    assert z.sovereign_id == ctx.alliance.id
    assert z.hub.state == :active
    assert z.hub.fuel_units == 100

    assert length(CLI.list_hubs("qinglan", cli_opts)) == 1
    assert CLI.inspect_member(501).guild.name == "星海哨站"

    # 燃料耗尽并超过 72 h 宽限期 → 监督树自动桥接 PlotProtection 冻结区内个人地块
    t_low = DateTime.add(t_active, 3600, :second)
    :ok = SovereigntyHub.tick(ctx.hub_name, t_low)
    :ok = SovereigntyHub.tick(ctx.hub_name, DateTime.add(t_low, 72 * 3600, :second))

    assert length(CLI.list_frozen_plots("qinglan")) == 1
    assert CLI.list_wars() == []

    assert {:blocked, :order_enclave_truce} =
             CLI.explain_combat_legality(%{
               in_order_enclave?: true,
               zone: %{security_tier: :warzone, sovereign_id: 1}
             })
  end
end
