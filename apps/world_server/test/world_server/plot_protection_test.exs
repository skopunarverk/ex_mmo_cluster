defmodule WorldServer.PlotProtectionTest do
  @moduledoc """
  Sov-5 端到端集成测试：主权易手/核心失效 → 冻结宽限期 → 只读防护与中立飞地豁免 →
  原主 Parcel（VXPL）打包撤离 / 新主权方续租解冻 / 宽限期满跨冷重启自动封存释放。
  """
  use ExUnit.Case, async: false

  alias WorldServer.Sovereignty.Wire
  alias DataService.{Orgs, PlotVaults, Repo}
  alias DataService.Schema.Character
  alias MmoContracts.Voxel.{Codec, Payload}
  alias VoxelRegion.{Access, ParcelCodec, Protection, World}
  alias WorldServer.{Orders, PlotProtection, Sovereignty, SovereigntyHub}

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

  setup context do
    MmoTest.Database.start!()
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

    {:ok, _} = Repo.insert(%Character{id: 101, name: "建房玩家A", kind: "player", account: 1001})
    {:ok, _} = Repo.insert(%Character{id: 102, name: "公会工匠B", kind: "player", account: 1002})
    {:ok, _} = Repo.insert(%Character{id: 103, name: "离线玩家C", kind: "player", account: 1003})
    {:ok, _} = Repo.insert(%Character{id: 202, name: "敌盟入侵者", kind: "player", account: 1004})

    {:ok, alliance_a} = Orgs.ensure_alliance("星海联邦")
    {:ok, guild_1} = Orgs.ensure_guild("星海工坊", alliance_a.id)
    {:ok, _} = Orgs.join(102, guild_1.id, role_key: "builder")
    {:ok, adv_order} = DataService.Orders.ensure_adventurer_guild()

    tmp_root =
      Path.join(System.tmp_dir!(), "voxim_sov5_#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf!(tmp_root) end)

    {:ok, sov_pid} = Sovereignty.start_link(name: nil)

    {:ok, _} =
      Sovereignty.define_zone(sov_pid, %{
        world_id: "qinglan",
        zone_id: 40,
        name: "苍原零安 40 区",
        sovereign_id: nil,
        security_tier: :null_sec,
        tax_bps: 300
      })

    {:ok, _} = Sovereignty.assign_zone_rect(sov_pid, "qinglan", 40, {{0, 0}, {31, 31}})

    catalog =
      if context[:restore] do
        Path.expand(
          "../../../voxel_region/test/fixtures/combustion/b1aca50376c972b4d40b75f19bc6fb36a535e897e0ae73223e8b0e52235aa3ec.json",
          __DIR__
        )
      end

    {:ok, world_pid} =
      World.start_link(
        name: nil,
        source: EmptySource,
        property_catalog_path: catalog,
        log: VoxelRegion.OverlayLog.File,
        root: tmp_root
      )

    world_resolver = fn
      "qinglan" -> {:ok, world_pid}
      _ -> {:error, :world_not_found}
    end

    {:ok, pp_pid} =
      PlotProtection.start_link(
        name: nil,
        sovereignty_server: sov_pid,
        world_resolver: world_resolver,
        tick_interval_ms: :disabled,
        grace_period_seconds: 7 * 86_400
      )

    {:ok, hub_pid} =
      SovereigntyHub.start_link(
        name: nil,
        sovereignty_server: sov_pid,
        auto_tick_ms: :disabled,
        on_sovereignty_lost_fn: fn world_id, zone_id, prev_alliance_id, reason ->
          PlotProtection.handle_sovereignty_lost(
            pp_pid,
            world_id,
            zone_id,
            prev_alliance_id,
            reason
          )
        end
      )

    %{
      sov_pid: sov_pid,
      world_pid: world_pid,
      pp_pid: pp_pid,
      hub_pid: hub_pid,
      world_resolver: world_resolver,
      alliance_a: alliance_a,
      guild_1: guild_1,
      adv_order: adv_order
    }
  end

  @tag :restore
  test "整格撤离后只能在本人完整持有的目标范围重摆一次", ctx do
    opts = [
      plot_protection_server: ctx.pp_pid,
      hub_server: ctx.hub_pid,
      sovereignty_server: ctx.sov_pid,
      world_id: "qinglan",
      world_ref: ctx.world_pid
    ]

    unit = %{target_id: 0, param_a: 0, param_b: 0}
    assert {:ok, _} = Wire.execute_action(101, 7, unit, opts)
    assert {:ok, _} = World.apply_edit(ctx.world_pid, {0, 2, 0}, 1)
    assert {:ok, _} = World.apply_edit(ctx.world_pid, {31, 3, 31}, 2)

    assert {:ok, [record]} =
             PlotProtection.handle_sovereignty_lost(ctx.pp_pid, "qinglan", 40, nil, :expired)

    assert {:ok, %{target_id: id}} = Wire.execute_action(101, 5, %{target_id: record.id}, opts)
    assert {:ok, %{vaults: [%{vault_id: ^id}]}} = Wire.query_snapshot(101, "qinglan", opts)

    assert {:ok, _} = Wire.execute_action(101, 7, %{unit | param_a: -1}, opts)
    target = %{target_id: id, param_a: -32, param_b: 0, text_param: "-5"}

    assert {:error, :invalid_target_y} =
             Wire.execute_action(101, 6, %{target | text_param: "5x"}, opts)

    assert {:error, :not_plot_owner} = Wire.execute_action(202, 6, target, opts)
    assert {:error, :unit_not_owned} = Wire.execute_action(101, 6, %{target | param_a: -31}, opts)

    assert {:ok, _} =
             Sovereignty.define_zone(ctx.sov_pid, %{
               world_id: "qinglan",
               zone_id: 41,
               name: "新区",
               security_tier: :city,
               sovereign_id: nil
             })

    assert {:ok, _} =
             Sovereignty.assign_zone_rect(ctx.sov_pid, "qinglan", 41, {{-32, 0}, {-1, 31}})

    assert {:error, :claim_policy_denied} = Wire.execute_action(101, 6, target, opts)

    assert {:ok, _} =
             Sovereignty.assign_zone_rect(ctx.sov_pid, "qinglan", 40, {{-32, 0}, {-1, 31}})

    assert PlotVaults.get_vault(id).status == :stored

    assert {:ok, %{action: :restore_vault, target_id: ^id}} =
             Wire.execute_action(101, 6, target, opts)

    assert {:ok, parcel} = World.parcel_export(ctx.world_pid, {{-32, -5, 0}, {0, -3, 32}})

    assert for({pos, {m, _}} <- parcel.cells, m != 0, into: %{}, do: {pos, m}) ==
             %{{-32, -5, 0} => 1, {-1, -4, 31} => 2}

    assert {:ok, %{vaults: []}} = Wire.query_snapshot(101, "qinglan", opts)
    assert %{status: :restored, restored_at: %DateTime{}} = PlotVaults.get_vault(id)
    assert {:error, :vault_already_restored} = Wire.execute_action(101, 6, target, opts)
    assert {:error, :vault_already_restored} = PlotVaults.mark_vault_restored(id)
    assert {:error, :vault_not_found} = PlotVaults.mark_vault_restored(id + 1)
  end

  @tag :restore
  test "公会工匠可沿原高度重摆，无权替公会圈地", ctx do
    {:ok, _} = Orgs.join(103, ctx.guild_1.id, role: "leader")
    {:ok, _} = Orgs.assign_role(ctx.guild_1.id, 102, "builder")
    opts = [plot_protection_server: ctx.pp_pid, sovereignty_server: ctx.sov_pid]
    unit = %{target_id: 1, param_a: 0, param_b: 0}
    assert {:error, :guild_claim_permission_required} = Wire.execute_action(102, 7, unit, opts)
    assert {:ok, _} = Wire.execute_action(103, 7, unit, opts)
    assert {:ok, _} = World.apply_edit(ctx.world_pid, {3, 7, 1}, 1)

    assert {:ok, [record]} =
             PlotProtection.handle_sovereignty_lost(ctx.pp_pid, "qinglan", 40, nil, :expired)

    assert {:ok, %{target_id: id}} = Wire.execute_action(102, 5, %{target_id: record.id}, opts)
    assert {:ok, _} = Wire.execute_action(103, 7, %{unit | param_b: 1}, opts)
    target = %{target_id: id, param_a: 0, param_b: 32, text_param: ""}
    assert {:ok, _} = Wire.execute_action(102, 6, target, opts)
    assert {:ok, parcel} = World.parcel_export(ctx.world_pid, {{3, 7, 33}, {4, 8, 34}})
    assert {1, _} = Map.fetch!(parcel.cells, {3, 7, 33})
  end

  test "主权核心断供失效自动冻结区内玩家/公会地块，中立冒险者飞地不受影响，且支持原主 Parcel 撤离、新主权续租与到期跨重启自动封存",
       ctx do
    t0 = ~U[2026-12-14 00:00:00Z]

    leader_actor = %{
      cid: 102,
      guild_id: ctx.guild_1.id,
      nation_id: ctx.alliance_a.id,
      guild_permissions: [:manage_sov_hub, :claim_guild_plot, :build_on_guild_plot]
    }

    # 1. 联盟 A 在零安 40 区锚定主权核心并生效（24 h 后 active，带 100 燃料 = 1 小时维护）
    {:ok, hub} =
      SovereigntyHub.anchor_hub(
        ctx.hub_pid,
        leader_actor,
        %{
          world_id: "qinglan",
          zone_id: 40,
          anchor: {16, 4, 16},
          fuel_units: 100,
          vulnerability_window: %{start_hour_utc: 20, duration_hours: 2}
        },
        now_utc: t0
      )

    t_active = DateTime.add(t0, 24 * 3600, :second)
    :ok = SovereigntyHub.tick(ctx.hub_pid, t_active)

    assert Sovereignty.inspect_zone(ctx.sov_pid, "qinglan", {16, 16}).sovereign_id ==
             ctx.alliance_a.id

    # 2. 区内落三块保护区：个人地块、公会地块、冒险者公会中立飞地；并在个人地块与离线玩家地块放上实体建筑格
    {:ok, _} =
      World.author_regions(ctx.world_pid, [
        %{holder: {:character, 101}, min: {2, 2}, max: {5, 5}},
        %{holder: {:guild, ctx.guild_1.id}, min: {8, 2}, max: {11, 5}},
        %{holder: {:character, 103}, min: {20, 2}, max: {23, 5}}
      ])

    {:ok, _} = Orders.bootstrap_enclave(ctx.world_pid, ctx.adv_order.id, {{14, 2}, {17, 5}})

    # 在个人地块(101)与离线玩家地块(103)内写入实材质建筑块（材质 1）
    assert {:ok, _} = World.apply_edit(ctx.world_pid, {3, 1, 3}, 1)
    assert {:ok, _} = World.apply_edit(ctx.world_pid, {4, 2, 4}, 2)
    assert {:ok, _} = World.apply_edit(ctx.world_pid, {21, 1, 3}, 3)

    # 3. 推进到燃料耗尽并超过 72 h 宽限期 → 主权核心失效 → 自动触发 Sov-5 冻结宽限期
    t_low = DateTime.add(t_active, 3600, :second)
    :ok = SovereigntyHub.tick(ctx.hub_pid, t_low)
    t_expired = DateTime.add(t_low, 72 * 3600, :second)
    :ok = SovereigntyHub.tick(ctx.hub_pid, t_expired)

    assert DataService.SovereigntyHubs.get_hub(hub.id).state == :expired
    assert Sovereignty.inspect_zone(ctx.sov_pid, "qinglan", {16, 16}).sovereign_id == nil

    # 验证保护区状态：101 / guild_1 / 103 进入 :frozen_grace；中立冒险者飞地保持 :active！
    p_state = :sys.get_state(ctx.world_pid).protection
    assert Protection.frozen?(p_state, {3, 1, 3})
    assert Protection.frozen?(p_state, {9, 1, 3})
    assert Protection.frozen?(p_state, {21, 1, 3})
    refute Protection.frozen?(p_state, {15, 1, 3})
    assert Protection.order_enclave?(p_state, {15, 1, 3})

    # 冻结期内无论原主还是敌方均不可写入，显式返回 :protected_region_frozen
    assert {:error, :protected_region_frozen} =
             Access.authorize_cells(
               Access.character_principal(%{cid: 101}),
               p_state,
               [{3, 1, 3}],
               :character_intent
             )

    assert {:error, :protected_region_frozen} =
             Access.authorize_cells(
               Access.character_principal(%{cid: 202}),
               p_state,
               [{3, 1, 3}],
               :character_intent
             )

    frozen_records = PlotVaults.list_frozen_records("qinglan")
    assert length(frozen_records) == 3

    rec_101 = Enum.find(frozen_records, &(&1.holder == {:character, 101}))
    rec_guild = Enum.find(frozen_records, &(&1.holder == {:guild, ctx.guild_1.id}))
    rec_103 = Enum.find(frozen_records, &(&1.holder == {:character, 103}))
    assert rec_101 != nil and rec_guild != nil and rec_103 != nil

    # 4. 非持有者（敌盟 202）尝试打包撤离 101 的地块必须被拒绝
    assert {:error, :not_plot_owner} =
             PlotProtection.evacuate_plot(ctx.pp_pid, rec_101.id, %{cid: 202})

    # 5. 原主 101 主动触发 Parcel（VXPL）打包撤离：入安全库 → 还原基线 → 释放保护区
    {:ok, evac_result} =
      PlotProtection.evacuate_plot(ctx.pp_pid, rec_101.id, %{cid: 101})

    vault_101 = PlotVaults.get_vault(evac_result.vault_id)
    assert vault_101 != nil
    assert vault_101.holder == {:character, 101}
    assert vault_101.status == :stored
    assert <<"VXPL", _::binary>> = vault_101.vxpl_bytes

    # 验证安全库 VXPL 二进制可无损解码且完好保留原主所建材质
    {:ok, decoded_parcel} = ParcelCodec.decode(vault_101.vxpl_bytes)
    assert elem(Map.fetch!(decoded_parcel.cells, {3, 1, 3}), 0) == 1
    assert elem(Map.fetch!(decoded_parcel.cells, {4, 2, 4}), 0) == 2

    # 验证世界中原地块已还原自然基线（0）且保护区已释放
    world_after_evac = :sys.get_state(ctx.world_pid)
    assert Protection.region_at(world_after_evac.protection, {3, 1, 3}) == nil

    assert {:ok, {0, _}, _} =
             VoxelRegion.World.Canonical.cell_value(world_after_evac, 0, {3, 1, 3})

    assert {:ok, {0, _}, _} =
             VoxelRegion.World.Canonical.cell_value(world_after_evac, 0, {4, 2, 4})

    # 6. 新主权方为公会地块续租解冻 → 恢复活跃、工匠 B 重新可写
    {:ok, _} = PlotProtection.renew_lease(ctx.pp_pid, rec_guild.id)
    p_after_renew = :sys.get_state(ctx.world_pid).protection
    refute Protection.frozen?(p_after_renew, {9, 1, 3})

    assert :ok =
             Access.authorize_cells(
               Access.character_principal(%{
                 cid: 102,
                 guild_id: ctx.guild_1.id,
                 guild_permissions: [:build_on_guild_plot]
               }),
               p_after_renew,
               [{9, 1, 3}],
               :character_intent
             )

    # 7. 冷重启 PlotProtection 后推进时间超过 7 天宽限期 → 离线玩家 103 的地块自动 VXPL 封存并释放土地
    GenServer.stop(ctx.pp_pid)

    {:ok, pp_restarted} =
      PlotProtection.start_link(
        name: nil,
        sovereignty_server: ctx.sov_pid,
        world_resolver: ctx.world_resolver,
        tick_interval_ms: :disabled
      )

    after_grace = DateTime.add(rec_103.grace_expires_at, 60, :second)
    :ok = PlotProtection.tick(pp_restarted, after_grace)

    vaults_103 = PlotVaults.list_vaults({:character, 103})
    assert [vault_103] = vaults_103
    assert vault_103.reason == "grace_expired"
    {:ok, decoded_103} = ParcelCodec.decode(vault_103.vxpl_bytes)
    assert elem(Map.fetch!(decoded_103.cells, {21, 1, 3}), 0) == 3

    world_final = :sys.get_state(ctx.world_pid)
    assert Protection.region_at(world_final.protection, {21, 1, 3}) == nil
    assert {:ok, {0, _}, _} = VoxelRegion.World.Canonical.cell_value(world_final, 0, {21, 1, 3})
    assert PlotVaults.list_frozen_records("qinglan") == []
  end
end
