Code.require_file("../../../voxel_region/test/support/world_fixtures.exs", __DIR__)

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

  setup test_opts do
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

    suffix = System.unique_integer([:positive])
    sov_name = :"sov_wire_sov_#{suffix}"
    pp_name = :"sov_wire_pp_#{suffix}"
    hub_name = :"sov_wire_hub_#{suffix}"
    war_name = :"sov_wire_war_#{suffix}"
    sup_name = :"sov_wire_sup_#{suffix}"

    bridge = [sovereignty_hub_name: hub_name, guild_wars_name: war_name]

    catalog =
      Path.expand(
        "../../../voxel_region/test/fixtures/combustion/b1aca50376c972b4d40b75f19bc6fb36a535e897e0ae73223e8b0e52235aa3ec.json",
        __DIR__
      )

    owner = self()

    observer =
      if test_opts[:drop_notice], do: nil, else: Supervisor.voxel_commit_observer_fn(bridge)

    world_pid =
      start_supervised!(
        {World,
         [
           name: nil,
           world_id: "qinglan",
           source: EmptySource,
           log: VoxelRegion.OverlayLog.File,
           root: tmp_root,
           property_catalog_path: catalog,
           voxel_edit_guard_fn: Supervisor.voxel_guard_fn(bridge),
           on_voxels_committed_fn: observer
         ]}
      )

    island =
      if test_opts[:multi] do
        root = Path.join(tmp_root, "other")
        File.mkdir_p!(root)

        start_supervised!(
          {World,
           name: nil,
           world_id: "other",
           source: EmptySource,
           root: root,
           log: VoxelRegion.OverlayLog.File,
           voxel_edit_guard_fn: Supervisor.voxel_guard_fn(bridge),
           on_voxels_committed_fn: observer},
          id: :other
        )
      end

    unavailable = :atomics.new(1, [])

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
             "qinglan" ->
               if test_opts[:pause_placement] && self() == Process.whereis(hub_name) do
                 send(owner, {:pending, self()})

                 receive do
                   :continue -> :ok
                 after
                   5000 -> raise "等待交错写超时"
                 end
               end

               if :atomics.get(unavailable, 1) == 1,
                 do: {:error, :world_unavailable},
                 else: {:ok, world_pid}

             "other" when is_pid(island) ->
               {:ok, island}

             _ ->
               {:error, :world_not_found}
           end,
           auto_tick_ms: :disabled
         ]}
      )

    %{
      sup: sup_name,
      unavailable: unavailable,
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

  test "双 63 字节组织名的主权摘要保留完整码点与省略号，帧 68 可读", ctx do
    alias MmoContracts.Session
    cid = 7722
    Repo.insert!(%Character{id: cid, name: "远山", kind: "player", account: cid})
    opts = [session_server: start_supervised!({WorldServer.Session, []})]

    for {action, char} <- [{1, "雪"}, {2, "星"}] do
      assert {:ok, _} =
               WorldServer.Org.Wire.execute_action(
                 cid,
                 action,
                 %{text_param: String.duplicate(char, 21)},
                 opts
               )
    end

    {:ok, view} = Wire.query_snapshot(cid, "qinglan", hub_server: ctx.hub_name)

    assert view.actor_chain_text ==
             String.duplicate("星", 21) <> " · " <> String.duplicate("雪", 19) <> "…"

    id = %Session.Identity{session_epoch: 1, scene_id: 2, scene_epoch: 3}
    msg = struct!(Session.SovereigntyView, Map.merge(view, %{identity: id, request_id: 3}))
    assert {:ok, <<255, 1::16, 1, 68, _::binary>> = bytes} = Session.Codec.encode(msg)
    assert {:ok, ^msg} = Session.Codec.decode(bytes)
  end

  defp single_zone(ctx) do
    {:ok, _} =
      Sovereignty.seed_zone_with_cells(
        ctx.sov_name,
        %{
          world_id: "qinglan",
          zone_id: 90,
          name: "独立测试区",
          security_tier: :null_sec,
          sovereign_id: nil,
          tax_bps: 0
        },
        [{0, 0}]
      )

    [hub_server: ctx.hub_name, war_server: ctx.war_name, world_id: "qinglan"]
  end

  @tag :pause_placement
  test "落体前旧写与等序号延迟事件不会摧毁刚确认的核心", ctx do
    opts = single_zone(ctx)
    a = {4, 0, 4}
    {:ok, _} = World.apply_edit(ctx.world_pid, a, 12)

    task =
      Task.async(fn ->
        Wire.execute_action(701, 9, %{target_id: 90, param_a: 4, param_b: 4}, opts)
      end)

    assert_receive {:pending, pid}, 3000
    assert [] == WorldServer.Sovereignty.CoreVoxels.hits(pid, "qinglan", [{a, 0}])
    {:ok, old_seq} = World.apply_edit(ctx.world_pid, a, 0)
    send(pid, :continue)
    assert {:ok, %{target_id: id}} = Task.await(task)
    placed = DataService.SovereigntyHubs.get_hub(id).placed_seq
    assert placed == old_seq + 1

    :ok =
      SovereigntyHub.handle_voxels_committed(pid, "qinglan", [{a, 0}], :system, event_seq: placed)

    assert [%{id: ^id}] = SovereigntyHub.list_hubs(pid, "qinglan")
    assert {:ok, _} = World.apply_edit(ctx.world_pid, a, 0)
    assert [] == SovereigntyHub.list_hubs(pid, "qinglan")
  end

  test "宣战拒绝伪造世界，空格写权和占用由 World 串行裁决", ctx do
    opts = single_zone(ctx)
    w = ctx.world_pid
    war = %{target_id: ctx.guild_b.id, amount: 500, param_a: 8, param_b: 8}
    hub = %{target_id: 90, param_a: 8, param_b: 8}

    for field <- [:world_id, :text_param] do
      assert {:error, :world_mismatch} =
               Wire.execute_action(701, 3, Map.put(war, field, "galaxia"), opts)
    end

    {:ok, _} = World.author_regions(w, [%{holder: {:character, 702}, min: {2, 2}, max: {4, 4}}])

    for {code, params} <- [{3, war}, {9, hub}] do
      assert {:error, {:voxel_anchor_failed, :protected_region}} =
               Wire.execute_action(701, code, %{params | param_a: 3, param_b: 3}, opts)
    end

    {:ok, _} =
      World.freeze_protection_regions(w, [{{2, 2}, {4, 4}}],
        grace_expires_at: DateTime.add(DateTime.utc_now(), 3600)
      )

    assert {:error, {:voxel_anchor_failed, :protected_region_frozen}} =
             Wire.execute_action(701, 9, %{hub | param_a: 3, param_b: 3}, opts)

    {:ok, _} = World.apply_edit(w, {8, 0, 8}, 11)
    assert {:error, {:voxel_anchor_failed, :occupied}} = Wire.execute_action(701, 9, hub, opts)
    {:ok, _} = World.apply_edit(w, {8, 0, 8}, 0)
    assert {:ok, _} = Wire.execute_action(701, 9, hub, opts)
    assert {:error, {:voxel_anchor_failed, :occupied}} = Wire.execute_action(701, 3, war, opts)
    assert Economy.balance({:org, ctx.guild_a.id}) == 20000
    assert DataService.GuildWars.list_open_wars() == []
  end

  @tag :multi
  test "同联盟的岛上核心参与全服账单，视图优先保留查询格所在区", ctx do
    opts = single_zone(ctx)
    t = DateTime.utc_now()

    for {world, zone, x} <- [{"qinglan", 90, 0}, {"other", 44, 0}, {"qinglan", 8, 1}] do
      if zone != 90 do
        {:ok, _} =
          Sovereignty.seed_zone_with_cells(
            ctx.sov_name,
            %{
              world_id: world,
              zone_id: zone,
              name: "多域#{zone}",
              security_tier: :null_sec,
              sovereign_id: nil,
              tax_bps: 0
            },
            [{x, 0}]
          )
      end

      assert {:ok, _} =
               Wire.execute_action(
                 701,
                 9,
                 %{target_id: zone, param_a: x * 32 + 1, param_b: 1},
                 Keyword.merge(opts, world_id: world, now_utc: t)
               )
    end

    :ok = SovereigntyHub.tick(ctx.hub_name, DateTime.add(t, 24, :hour))

    assert {:ok,
            %{
              hubs: [
                %{zone_id: 90, alliance_hub_count: 3, effective_hourly_fuel: 37},
                %{zone_id: 8}
              ]
            }} =
             Wire.query_snapshot(701, "qinglan", opts)

    assert {:ok, %{hubs: [%{zone_id: 8} | _]}} =
             Wire.query_snapshot(701, "qinglan", Keyword.put(opts, :zone_x, 1))
  end

  test "匿名服务在 resolver 中通过自身回调读保护表，不会回入自身进程", ctx do
    single_zone(ctx)
    owner = self()

    resolver = fn "qinglan" ->
      assert :ok =
               SovereigntyHub.guard_voxel_edits(self(), "qinglan", [{{1, 0, 1}, 0}], :operator)

      assert :ok =
               SovereigntyHub.handle_voxels_committed(
                 self(),
                 "qinglan",
                 [{{1, 0, 1}, 0}],
                 :system,
                 event_seq: 0
               )

      send(owner, :checked)
      ctx.world_pid
    end

    pid =
      start_supervised!(
        {SovereigntyHub,
         name: nil,
         auto_tick_ms: :disabled,
         sovereignty_server: ctx.sov_name,
         world_resolver: resolver}
      )

    assert {:ok, _} =
             Wire.execute_action(701, 9, %{target_id: 90, param_a: 1, param_b: 1},
               hub_server: pid
             )

    assert_received :checked
    assert [%{state: :anchoring}] = SovereigntyHub.list_hubs(pid, "qinglan")
  end

  @tag :drop_notice
  test "冷启 World 暂不可查时保留争夺与战争，恢复后按实际摧毁结算", ctx do
    opts = single_zone(ctx)
    t = DateTime.new!(Date.add(Date.utc_today(), -12), ~T[12:00:00], "Etc/UTC")
    opts = Keyword.put(opts, :now_utc, t)

    {:ok, %{target_id: id}} =
      Wire.execute_action(701, 9, %{target_id: 90, param_a: 4, param_b: 4}, opts)

    {:ok, %{target_id: wid}} =
      Wire.execute_action(
        701,
        3,
        %{target_id: ctx.guild_b.id, param_a: 5, param_b: 4, amount: 1},
        opts
      )

    active = DateTime.add(t, 24, :hour)
    :ok = SovereigntyHub.tick(ctx.hub_name, active)
    :ok = WorldServer.GuildWars.tick(ctx.war_name, active)
    {:ok, _} = SovereigntyHub.contest_hub(ctx.hub_name, ctx.alliance_b.id, id, now_utc: active)
    {:ok, _} = World.apply_edits(ctx.world_pid, [{{4, 0, 4}, 0}, {{5, 0, 4}, 0}])
    :atomics.put(ctx.unavailable, 1, 1)

    for mod <- [SovereigntyHub, WorldServer.GuildWars] do
      :ok = Elixir.Supervisor.terminate_child(ctx.sup, mod)
      {:ok, _} = Elixir.Supervisor.restart_child(ctx.sup, mod)
    end

    assert DataService.SovereigntyHubs.get_hub(id).state == :contested
    assert DataService.GuildWars.get_war(wid).state == :active
    :atomics.put(ctx.unavailable, 1, 0)
    now = DateTime.utc_now()
    :ok = SovereigntyHub.tick(ctx.hub_name, now)
    :ok = WorldServer.GuildWars.tick(ctx.war_name, now)
    assert DataService.SovereigntyHubs.get_hub(id).state == :expired
    assert Sovereignty.inspect_zone(ctx.sov_name, "qinglan", {4, 4}).sovereign_id == nil

    assert %{end_reason: :war_hq_destroyed, cooldown_until: until} =
             DataService.GuildWars.get_war(wid)

    assert until == DateTime.add(now, 14, :day)
  end

  @tag :drop_notice
  test "缺失摧毁通知时，冷启对账先清核心再推进时间，总部同样停战", ctx do
    opts = single_zone(ctx)

    {:ok, %{target_id: id}} =
      Wire.execute_action(701, 9, %{target_id: 90, param_a: 4, param_b: 4}, opts)

    {:ok, %{target_id: wid}} =
      Wire.execute_action(
        701,
        3,
        %{target_id: ctx.guild_b.id, param_a: 5, param_b: 4, amount: 1},
        opts
      )

    :ok = SovereigntyHub.tick(ctx.hub_name, DateTime.add(DateTime.utc_now(), 25, :hour))

    assert Sovereignty.inspect_zone(ctx.sov_name, "qinglan", {4, 4}).sovereign_id ==
             ctx.alliance_a.id

    {:ok, _} = World.apply_edits(ctx.world_pid, [{{4, 0, 4}, 0}, {{5, 0, 4}, 0}])
    assert DataService.SovereigntyHubs.get_hub(id).state == :low_fuel
    assert DataService.GuildWars.get_war(wid).state == :announced

    for mod <- [SovereigntyHub, WorldServer.GuildWars] do
      :ok = Elixir.Supervisor.terminate_child(ctx.sup, mod)
      {:ok, _} = Elixir.Supervisor.restart_child(ctx.sup, mod)
    end

    assert DataService.SovereigntyHubs.get_hub(id).state == :expired
    assert Sovereignty.inspect_zone(ctx.sov_name, "qinglan", {4, 4}).sovereign_id == nil
    assert DataService.GuildWars.get_war(wid).end_reason == :war_hq_destroyed
  end

  test "失守已落库但 World 未冻结时重占，按原提交序号只冻结旧区域", ctx do
    opts = Keyword.put(single_zone(ctx), :now_utc, DateTime.add(DateTime.utc_now(), -25, :hour))
    w = ctx.world_pid

    {:ok, %{target_id: id}} =
      Wire.execute_action(701, 9, %{target_id: 90, param_a: 4, param_b: 4}, opts)

    :ok = SovereigntyHub.tick(ctx.hub_name, DateTime.utc_now())
    {:ok, _} = World.author_regions(w, [%{holder: {:character, 702}, min: {6, 6}, max: {7, 7}}])

    # 暂停定位器使失守通知能提交撤权，但无法回入 World 冻结。
    :atomics.put(ctx.unavailable, 1, 1)
    {:ok, lost_at} = World.apply_edit(w, {4, 0, 4}, 0)
    assert [] == SovereigntyHub.list_hubs(ctx.hub_name, "qinglan")

    assert [%{id: ^id, freeze_through_seq: ^lost_at}] =
             DataService.SovereigntyHubs.pending_freezes()

    assert [] == DataService.PlotVaults.list_frozen_records("qinglan")

    {:ok, _} =
      Sovereignty.transfer_zone(ctx.sov_name, "qinglan", 90, ctx.alliance_b.id, "hub_anchored")

    {:ok, _} =
      World.author_regions(w, [%{holder: {:character, 703}, min: {10, 10}, max: {11, 11}}])

    new_region = {World.seq(w), 1}
    :atomics.put(ctx.unavailable, 1, 0)
    :ok = SovereigntyHub.tick(ctx.hub_name, DateTime.utc_now())
    assert [%{holder: {:character, 702}}] = DataService.PlotVaults.list_frozen_records("qinglan")
    assert {:error, :region_not_frozen} = World.inspect_frozen_box(w, new_region)
    assert [] == DataService.SovereigntyHubs.pending_freezes()
  end

  @tag :drop_notice
  test "撤权失败回滚失效，冻结后入库前重启补齐同一截止时间", ctx do
    opts = single_zone(ctx)
    w = ctx.world_pid

    {:ok, %{target_id: id}} =
      Wire.execute_action(701, 9, %{target_id: 90, param_a: 4, param_b: 4}, opts)

    :ok = SovereigntyHub.tick(ctx.hub_name, DateTime.add(DateTime.utc_now(), 25, :hour))
    {:ok, _} = World.author_regions(w, [%{holder: {:character, 702}, min: {6, 6}, max: {7, 7}}])
    {:ok, _} = World.apply_edit(w, {4, 0, 4}, 0)
    t = DateTime.utc_now()

    {:ok, expired, _} =
      MmoContracts.SovereigntyHub.destroy_core(DataService.SovereigntyHubs.get_hub(id), nil, t)

    Repo.query!(
      "ALTER TABLE sovereignty_zones ADD CONSTRAINT reject_test_revocation CHECK(zone_id <> 90 OR sovereign_id IS NOT NULL)"
    )

    try do
      assert {:error, _} = Sovereignty.revoke_destroyed_hub(ctx.sov_name, expired)
      assert DataService.SovereigntyHubs.get_hub(id).state == :low_fuel

      assert Sovereignty.inspect_zone(ctx.sov_name, "qinglan", {4, 4}).sovereign_id ==
               ctx.alliance_a.id
    after
      Repo.query!("ALTER TABLE sovereignty_zones DROP CONSTRAINT reject_test_revocation")
    end

    :ok = Sovereignty.revoke_destroyed_hub(ctx.sov_name, expired)
    expires = DateTime.add(t, 72, :hour)

    {:ok, _} =
      World.freeze_protection_regions(w, [{{0, 0}, {31, 31}}],
        grace_expires_at: expires,
        reason: :core_destroyed
      )

    assert [] == DataService.PlotVaults.list_frozen_records("qinglan")

    {:ok, _} =
      Sovereignty.transfer_zone(ctx.sov_name, "qinglan", 90, ctx.alliance_b.id, "hub_anchored")

    {:ok, _} =
      World.author_regions(w, [%{holder: {:character, 703}, min: {10, 10}, max: {11, 11}}])

    seq = World.seq(w)
    :ok = Elixir.Supervisor.terminate_child(ctx.sup, SovereigntyHub)
    {:ok, _} = Elixir.Supervisor.restart_child(ctx.sup, SovereigntyHub)
    assert [%{grace_expires_at: ^expires}] = DataService.PlotVaults.list_frozen_records("qinglan")
    assert [] == DataService.SovereigntyHubs.pending_freezes()
    assert World.seq(w) == seq
  end

  test "动作 9 计费、物理核心保护、争夺摧毁及总部停战", ctx do
    for {id, tier, cells} <- [
          {80, :null_sec, for(x <- 0..13, z <- 0..8, do: {x, z})},
          {81, :null_sec, for(x <- -24..-1, z <- 0..17, do: {x, z})},
          {82, :high_sec, [{0, -1}]}
        ] do
      {:ok, _} =
        Sovereignty.seed_zone_with_cells(
          ctx.sov_name,
          %{
            world_id: "qinglan",
            zone_id: id,
            name: "分区#{id}",
            sovereign_id: nil,
            security_tier: tier,
            tax_bps: 0
          },
          cells
        )
    end

    # 在同批改派和重放后仍按唯一格计费。
    assert {:ok, _} = Sovereignty.assign_zone_cells(ctx.sov_name, "qinglan", 80, [{-1, 0}])
    assert Sovereignty.zone_unit_count(ctx.sov_name, "qinglan", 81) == 431

    assert {:ok, _} =
             Sovereignty.assign_zone_cells(ctx.sov_name, "qinglan", 81, [{-1, 0}, {-1, 0}])

    t0 = ~U[2026-12-12 12:00:00Z]
    opts = [hub_server: ctx.hub_name, war_server: ctx.war_name, now_utc: t0, world_id: "qinglan"]
    p = %{target_id: 80, param_a: 8, param_b: 8, text_param: "9", amount: 200}

    assert {:error, :world_mismatch} =
             Wire.execute_action(701, 9, Map.put(p, :world_id, "other"), opts)

    assert {:error, :invalid_fuel_amount} =
             Wire.execute_action(701, 9, %{p | amount: 2_147_483_648}, opts)

    assert {:error, :invalid_anchor_y} =
             Wire.execute_action(701, 9, %{p | text_param: "5x"}, opts)

    assert {:error, :sov_hub_permission_required} = Wire.execute_action(702, 9, p, opts)

    assert {:error, :not_null_sec_zone} =
             Wire.execute_action(701, 9, %{p | target_id: 82, param_b: -2}, opts)

    assert {:error, :anchor_outside_zone} =
             Wire.execute_action(701, 9, %{p | target_id: 81}, opts)

    treasury = {:org, ctx.alliance_a.id}
    assert {:error, _} = Wire.execute_action(701, 9, p, opts)
    {:ok, _} = Economy.grant("p2:alliance", treasury, 200)

    assert {:error, {:voxel_anchor_failed, :invalid_coordinate}} =
             Wire.execute_action(701, 9, %{p | text_param: "2147483647"}, opts)

    assert Economy.balance(treasury) == 200
    assert {:ok, %{target_id: id}} = Wire.execute_action(701, 9, p, opts)
    assert Economy.balance(treasury) == 0
    assert {:error, :zone_already_has_hub} = Wire.execute_action(701, 9, p, opts)

    assert {:ok, _} =
             Wire.execute_action(701, 9, %{p | target_id: 81, param_a: -8, amount: 0}, opts)

    assert {:ok, %{hubs: hubs}} = Wire.query_snapshot(701, "qinglan", opts)
    assert Enum.sort(Enum.map(hubs, & &1.base_hourly_fuel)) == [40, 78]
    assert %{anchor: {8, 9, 8}, fuel_units: 200} = DataService.SovereigntyHubs.get_hub(id)
    world = ctx.world_pid
    assert material(world, {8, 9, 8}) == MmoContracts.SovereigntyHub.core_voxel_material()
    assert {:ok, _} = World.apply_edit(world, :operator, {-8, 9, 8}, 12)
    assert [%{id: ^id}] = SovereigntyHub.list_hubs(ctx.hub_name, "qinglan")

    {:ok, _} =
      World.author_regions(world, [%{holder: {:character, 701}, min: {2, 2}, max: {4, 4}}])

    t1 = DateTime.add(t0, 86400)
    :ok = SovereigntyHub.tick(ctx.hub_name, t1)
    assert {:error, :hub_invulnerable} = World.apply_edit(world, :operator, {8, 9, 8}, 0)
    assert {:error, :hub_invulnerable} = mine(world, {8, 9, 8})
    assert material(world, {8, 9, 8}) == 11

    assert Sovereignty.inspect_zone(ctx.sov_name, "qinglan", {8, 8}).sovereign_id ==
             ctx.alliance_a.id

    assert {:ok, %{state: :contested}} =
             SovereigntyHub.contest_hub(ctx.hub_name, ctx.alliance_b.id, id, now_utc: t1)

    before_destroy = DateTime.utc_now()
    assert :ok = mine(world, {8, 9, 8})
    assert [] == Enum.filter(SovereigntyHub.list_hubs(ctx.hub_name, "qinglan"), &(&1.id == id))
    assert %{state: :expired} = DataService.SovereigntyHubs.get_hub(id)
    assert Sovereignty.inspect_zone(ctx.sov_name, "qinglan", {8, 8}).sovereign_id == nil

    assert [%{zone_id: 80, region_id: rid, grace_expires_at: expires}] =
             DataService.PlotVaults.list_frozen_records("qinglan")

    assert {:ok, %{region: %{lifecycle: :frozen_grace}}} = World.inspect_frozen_box(world, rid)
    assert DateTime.compare(expires, DateTime.add(before_destroy, 72, :hour)) != :lt
    assert DateTime.compare(expires, DateTime.add(DateTime.utc_now(), 72, :hour)) != :gt

    war = %{target_id: ctx.guild_b.id, param_a: 15, param_b: 16, amount: 500}

    assert {:error, {:voxel_anchor_failed, :invalid_coordinate}} =
             Wire.execute_action(701, 3, %{war | param_a: 2_147_483_647}, opts)

    assert [] == DataService.GuildWars.list_open_wars()
    assert Economy.balance({:org, ctx.guild_a.id}) == 20_000
    assert {:ok, %{target_id: wid}} = Wire.execute_action(701, 3, war, opts)
    assert material(world, {15, 0, 16}) == 11
    :ok = WorldServer.GuildWars.tick(ctx.war_name, t1)
    assert WorldServer.GuildWars.active_war?(ctx.guild_a.id, ctx.guild_b.id)
    assert :ok = mine(world, {15, 0, 16})
    :ok = WorldServer.GuildWars.tick(ctx.war_name, t1)

    assert %{state: :ended, end_reason: :war_hq_destroyed} =
             ended = DataService.GuildWars.get_war(wid)

    assert DateTime.diff(ended.cooldown_until, ended.ended_at) == 14 * 86400

    assert {:ok, %{wars: [%{war_id: ^wid, state: 3, locked_hostile: 0}]}} =
             Wire.query_snapshot(701, "qinglan", Keyword.put(opts, :now_utc, ended.ended_at))

    assert {:error, :war_cooldown_active} =
             Wire.execute_action(
               701,
               3,
               war,
               Keyword.put(opts, :now_utc, DateTime.add(ended.ended_at, 8, :day))
             )
  end

  defp material(world, {x, y, z}) do
    Payload.material(VoxelRegion.TestSupport.payload(world, 0, {0, 0, 0}), {x + 1, y + 1, z + 1})
  end

  defp mine(world, {x, y, z}) do
    actor = %{
      cid: 703,
      gate: self(),
      identity: make_ref(),
      eye: {x + 0.5, y + 2.5, z + 0.5},
      tick_us: 16667,
      refresh: &VoxelRegion.TestSupport.Actor.tool_context/2
    }

    player = start_supervised!({VoxelRegion.TestSupport.Actor, actor}, id: actor.identity)

    Enum.reduce_while(1..10, :not_destroyed, fn i, _ ->
      a = Map.merge(actor, %{player: player, received_us: i * 1_000_000, clock_node: node()})

      q = %{
        request_id: i,
        client_intent_seq: i,
        logical_scene_id: 1,
        action: 0,
        tool_id: 1,
        direction: {0.0, -1.0, 0.0},
        micro: {0, 0, 0},
        granularity: 0,
        incarnation: 0,
        owner: {0, 0},
        material: 0
      }

      {:ok, target} = World.tool_intent(world, a, q)

      request =
        Map.merge(q, Map.take(target, [:micro, :granularity, :incarnation, :owner, :material]))

      case World.tool_intent(world, a, %{request | action: 1}) do
        {:error, _} = error ->
          {:halt, error}

        {:ok, _} ->
          if material(world, {x, y, z}) == 0, do: {:halt, :ok}, else: {:cont, :not_destroyed}
      end
    end)
  end

  test "城区拒绝圈地，高安三格成 L 后仅退指定格", ctx do
    for {id, tier, rect} <- [
          {71, :city, {{0, 0}, {31, 31}}},
          {72, :high_sec, {{32, 0}, {95, 63}}}
        ] do
      {:ok, _} =
        Sovereignty.define_zone(ctx.sov_name, %{
          world_id: "qinglan",
          zone_id: id,
          name: Atom.to_string(tier),
          sovereign_id: nil,
          security_tier: tier
        })

      {:ok, _} = Sovereignty.assign_zone_rect(ctx.sov_name, "qinglan", id, rect)
    end

    opts = [world_ref: ctx.world_pid, sovereignty_server: ctx.sov_name, world_id: "qinglan"]
    unit = fn x, z -> %{target_id: 0, param_a: x, param_b: z} end
    assert {:error, :invalid_holder_kind} = Wire.execute_action(701, 8, %{target_id: 2}, opts)

    assert {:error, :world_mismatch} =
             Wire.execute_action(701, 7, Map.put(unit.(0, 0), :world_id, "other"), opts)

    assert {:error, :claim_policy_denied} = Wire.execute_action(701, 7, unit.(0, 0), opts)

    for {x, z} <- [{1, 0}, {2, 0}, {1, 1}] do
      assert {:ok, %{action: :claim_unit}} = Wire.execute_action(701, 7, unit.(x, z), opts)
    end

    assert {:ok, %{action: :release_unit}} = Wire.execute_action(701, 8, unit.(2, 0), opts)
    assert {:ok, nil} = World.protection_holder(ctx.world_pid, {64, 0, 0})
    assert {:ok, {:character, 701}} = World.protection_holder(ctx.world_pid, {32, 0, 0})
    assert {:ok, {:character, 701}} = World.protection_holder(ctx.world_pid, {32, 0, 32})

    # 与格子起点重合的旧矩形不能整块被单格退地删除。
    {:ok, _} =
      World.author_regions(ctx.world_pid, [
        %{holder: {:character, 701}, min: {96, 0}, max: {159, 31}}
      ])

    assert {:error, :unit_not_owned} = Wire.execute_action(701, 8, unit.(3, 0), opts)
  end

  test "视图从查询中心向外裁剪，保留最近的 1024 格", ctx do
    {:ok, _} =
      Sovereignty.define_zone(ctx.sov_name, %{
        world_id: "qinglan",
        zone_id: 70,
        name: "边境",
        sovereign_id: nil,
        security_tier: :null_sec
      })

    {:ok, _} = Sovereignty.assign_zone_rect(ctx.sov_name, "qinglan", 70, {{0, 0}, {1055, 1055}})

    {:ok, view} =
      Wire.query_snapshot(701, "qinglan", hub_server: ctx.hub_name, zone_x: 32, zone_z: 32)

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

    {:ok, _} =
      World.author_regions(ctx.world_pid, [%{holder: {:character, 701}, min: {2, 2}, max: {4, 4}}])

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
               %{
                 target_id: ctx.guild_b.id,
                 amount: 5_000,
                 text_param: "qinglan",
                 param_a: 10,
                 param_b: 10
               },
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
    assert {:ok, _} =
             SovereigntyHub.report_core_destroyed(ctx.hub_name, hub.id, ctx.alliance_b.id,
               now_utc: t1
             )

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
