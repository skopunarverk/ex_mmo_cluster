defmodule WorldServer.SovereigntyWireTest do
  @moduledoc """
  Sov-Wire 集成测试：验证 `WorldServer.Sovereignty.Wire` 的权威快照聚合与信任边界动作分发
  （`refuel_hub` / `contest_hub` / `declare_war` / `renew_war` / `evacuate_plot`），
  包含越权拒绝与全服账本零和校验。
  """
  use ExUnit.Case, async: false

  alias DataService.{Economy, Orgs, Repo}
  alias DataService.Schema.Character
  alias MmoContracts.Voxel.{Codec, Payload}
  alias VoxelRegion.World
  alias WorldServer.{Sovereignty, SovereigntyHub}
  alias WorldServer.Sovereignty.{Supervisor, Wire}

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
    Repo.query!("DELETE FROM economy_entries")
    Repo.query!("DELETE FROM economy_transactions")
    Repo.query!("DELETE FROM economy_accounts")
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

    {:ok, _} = Repo.insert(%Character{id: 701, name: "星海执政官", kind: "player", account: 7001})
    {:ok, _} = Repo.insert(%Character{id: 702, name: "无权普通兵", kind: "player", account: 7002})
    {:ok, _} = Repo.insert(%Character{id: 703, name: "赤焰团长", kind: "player", account: 7003})

    {:ok, alliance_a} = Orgs.ensure_alliance("星海联邦")
    {:ok, guild_a} = Orgs.ensure_guild("苍鹰团", alliance_a.id)
    {:ok, alliance_b} = Orgs.ensure_alliance("赤焰同盟")
    {:ok, guild_b} = Orgs.ensure_guild("铁砧矿业", alliance_b.id)

    {:ok, _} = Orgs.join(701, guild_a.id, role: "leader")
    {:ok, _} = Orgs.join(702, guild_a.id, role: "member")
    {:ok, _} = Orgs.join(703, guild_b.id, role: "leader")

    {:ok, _} =
      Economy.post(
        "sov_wire:seed:guild_a",
        "test_seed",
        [{{:system, :faucet}, -20_000}, {{:org, guild_a.id}, 20_000}],
        %{}
      )

    tmp_root =
      Path.join(System.tmp_dir!(), "voxim_sov_wire_#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf!(tmp_root) end)

    {:ok, world_pid} =
      World.start_link(
        name: nil,
        source: EmptySource,
        log: VoxelRegion.OverlayLog.File,
        root: tmp_root
      )

    suffix = System.unique_integer([:positive])
    sov_name = :"sov_wire_sov_#{suffix}"
    pp_name = :"sov_wire_pp_#{suffix}"
    hub_name = :"sov_wire_hub_#{suffix}"
    war_name = :"sov_wire_war_#{suffix}"
    sup_name = :"sov_wire_sup_#{suffix}"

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
      alliance_a: alliance_a,
      guild_a: guild_a,
      alliance_b: alliance_b,
      guild_b: guild_b,
      world_pid: world_pid,
      sov_name: sov_name,
      hub_name: hub_name,
      pp_name: pp_name,
      war_name: war_name
    }
  end

  test "视图从查询中心向外裁剪，保留最近的 1024 格", ctx do
    {:ok, _} = Sovereignty.define_zone(ctx.sov_name, %{
      world_id: "qinglan", zone_id: 70, name: "边境", sovereign_id: nil, security_tier: :null_sec
    })

    {:ok, _} = Sovereignty.assign_zone_rect(ctx.sov_name, "qinglan", 70, {{0, 0}, {1055, 1055}})
    {:ok, view} = Wire.query_snapshot(701, "qinglan", hub_server: ctx.hub_name, zone_x: 32, zone_z: 32)
    assert length(view.zones) == 1024
    assert %{zx: 32, zz: 32} = hd(view.zones)
    assert Enum.all?(view.zones, &(&1.zx >= 1 and &1.zz >= 1))
  end

  test "query_snapshot 聚合 32m 分区/核心/宣战/冻结与寄存库，execute_action 校验权限并完整闭环", ctx do
    t0 = ~U[2026-12-14 00:00:00Z]

    {:ok, _} =
      Sovereignty.define_zone(ctx.sov_name, %{
        world_id: "qinglan",
        zone_id: 60,
        name: "暮光裂隙 60 区",
        sovereign_id: nil,
        security_tier: :null_sec,
        tax_bps: 300
      })

    {:ok, _} = Sovereignty.assign_zone_rect(ctx.sov_name, "qinglan", 60, {{0, 0}, {31, 31}})
    {:ok, _} = World.author_regions(ctx.world_pid, [%{holder: {:character, 701}, min: {2, 2}, max: {4, 4}}])

    leader_actor = %{
      cid: 701,
      nation_id: ctx.alliance_a.id,
      guild_id: ctx.guild_a.id,
      guild_permissions: [:manage_sov_hub, :declare_war]
    }

    {:ok, hub} =
      SovereigntyHub.anchor_hub(
        ctx.hub_name,
        leader_actor,
        %{
          world_id: "qinglan",
          zone_id: 60,
          anchor: {8, 16, 8},
          initial_fuel: 200,
          base_hourly_fuel: 100,
          vulnerability_window: %{start_hour_utc: 22, duration_hours: 4}
        },
        now_utc: t0
      )

    # 24 小时后主权激活
    t1 = DateTime.add(t0, 24 * 3_600, :second)
    :ok = SovereigntyHub.tick(ctx.hub_name, t1)

    wire_opts = [
      hub_server: ctx.hub_name,
      war_server: ctx.war_name,
      plot_protection_server: ctx.pp_name,
      now_utc: t1
    ]

    # 1. 普通无权成员补给燃料必须显式被拒绝
    assert {:error, :sov_hub_permission_required} =
             Wire.execute_action(702, :refuel_hub, %{target_id: hub.id, amount: 500}, wire_opts)

    treasury = {:org, ctx.alliance_a.id}
    assert {:ok, _} = Economy.grant("sov_wire:seed:alliance", treasury, 500)

    # 2. 执政官补给燃料成功
    assert {:ok, %{action: :refuel_hub, target_id: hub_id}} =
             Wire.execute_action(701, 1, %{target_id: hub.id, amount: 500}, wire_opts)

    assert hub_id == hub.id
    assert Economy.balance(treasury) == 0
    assert Economy.balance({:system, :sink}) == 500

    # 3. 执政官向敌对公会宣战 + 续费成功，账本严格零和
    assert {:ok, %{action: :declare_war, target_id: war_id}} =
             Wire.execute_action(
               701,
               3,
               %{target_id: ctx.guild_b.id, amount: 5_000, text_param: "qinglan", param_a: 10, param_b: 10},
               wire_opts
             )

    assert war_id > 0

    # 预告期内尚不可续费；推进 24h 进入正式交战期后即可续费
    assert {:error, :war_not_active} =
             Wire.execute_action(701, 4, %{target_id: war_id}, wire_opts)

    t2 = DateTime.add(t1, 24 * 3_600 + 1, :second)
    :ok = WorldServer.GuildWars.tick(ctx.war_name, t2)
    wire_opts_t2 = Keyword.put(wire_opts, :now_utc, t2)

    assert {:ok, %{action: :renew_war, target_id: ^war_id}} =
             Wire.execute_action(701, 4, %{target_id: war_id}, wire_opts_t2)

    assert %{ok: true, total_balance: 0} = Economy.audit_zero_sum()

    # 4. 敌对核心被摧毁 → 触发 PlotProtection 自动冻结，再用 Wire.execute_action 一键撤离入库
    assert {:ok, _} = SovereigntyHub.report_core_destroyed(ctx.hub_name, hub.id, ctx.alliance_b.id, now_utc: t1)

    {:ok, snap_before} = Wire.query_snapshot(701, "qinglan", wire_opts)
    assert length(snap_before.zones) == 1
    assert length(snap_before.wars) == 1
    assert length(snap_before.frozen_plots) == 1
    assert snap_before.vaults == []
    assert snap_before.can_declare_war == 1
    assert String.contains?(snap_before.actor_chain_text, "星海联邦")

    [frozen] = snap_before.frozen_plots

    assert {:ok, %{action: :evacuate_plot, target_id: vault_id}} =
             Wire.execute_action(701, 5, %{target_id: frozen.grace_id}, wire_opts)

    assert vault_id > 0

    {:ok, snap_after} = Wire.query_snapshot(701, "qinglan", wire_opts)
    assert snap_after.frozen_plots == []
    assert length(snap_after.vaults) == 1
    assert hd(snap_after.vaults).vault_id == vault_id

    # 5. 非法动作码显式拒绝
    assert {:error, :invalid_sovereignty_action} = Wire.execute_action(701, 99, %{}, wire_opts)
  end
end
