defmodule WorldServer.Sovereignty.Wire do
  @moduledoc """
  全局系统功能（Sov-Wire）：国家主权、主权核心（SovHub）、公会正式宣战与心血保护的在线协议编排门面。

  架构边界（系统正交 + 信任边界校验一次）：
  - 所有操作者身份（`nation_id` / `guild_id` / 原子权限集合）均由服务端按 `cid` 从 `DataService.Orgs.inspect_member/1`
    实时构造，绝不信任客户端自报组织或权限；
  - `query_snapshot/3` 聚合并投影 32 m 行政分区、零安主权核心、进行中宣战、冻结宽限地块与安全寄存库摘要；
  - `execute_action/4` 将线协议动作码（`1..9`）转发给对应权威 GenServer（`SovereigntyHub` / `GuildWars` / `PlotProtection`），
    并回传最新余额与显式错误原因。
  """

  import Ecto.Query, only: [from: 2]

  alias DataService.{Economy, GuildWars, Orgs, PlotVaults, Repo}
  alias DataService.Schema.Org
  alias DataService.Sovereignty, as: SovStore
  alias MmoContracts.{OrgPermissions, SovereigntyHub}
  alias VoxelRegion.World
  alias WorldServer.{GuildWars, PlotProtection, Sovereignty}
  alias WorldServer.SovereigntyHub, as: HubServer

  @action_map %{
    1 => :refuel_hub,
    2 => :contest_hub,
    3 => :declare_war,
    4 => :renew_war,
    5 => :evacuate_plot,
    6 => :restore_vault,
    7 => :claim_unit,
    8 => :release_unit,
    9 => :anchor_hub
  }

  @action_codes Map.new(@action_map, fn {code, action} -> {action, code} end)

  @max_zone_cells_in_view MmoContracts.Session.Codec.max_sovereignty_zones()
  @max_hubs_in_view 32
  @max_wars_in_view 32
  @max_plots_in_view 32
  @max_vaults_in_view 32

  @doc "将动作原子或协议 u8 编码归一化为标准动作原子。"
  @spec normalize_action(term()) :: {:ok, atom()} | {:error, :invalid_sovereignty_action}
  def normalize_action(action) when is_map_key(@action_codes, action), do: {:ok, action}

  def normalize_action(action) do
    case Map.fetch(@action_map, action) do
      {:ok, norm} -> {:ok, norm}
      :error -> {:error, :invalid_sovereignty_action}
    end
  end

  @doc "返回动作原子对应的线协议 u8 编码。"
  @spec action_code(atom()) :: 1..9
  def action_code(action), do: Map.fetch!(@action_codes, action)

  @doc "返回主权核心状态对应的线协议 u8 编码（1..5）。"
  @spec hub_state_code(atom()) :: 1..5
  def hub_state_code(:anchoring), do: 1
  def hub_state_code(:active), do: 2
  def hub_state_code(:low_fuel), do: 3
  def hub_state_code(:contested), do: 4
  def hub_state_code(_), do: 5

  @doc "返回正式宣战状态对应的线协议 u8 编码（1..4）。"
  @spec war_state_code(atom()) :: 1..4
  def war_state_code(:announced), do: 1
  def war_state_code(:active), do: 2
  def war_state_code(:cooldown), do: 3
  def war_state_code(_), do: 4

  @doc "返回安全区等级对应的线协议 u8 编码（1..5）。"
  @spec security_tier_code(atom()) :: 1..5
  def security_tier_code(:city), do: 1
  def security_tier_code(:high_sec), do: 2
  def security_tier_code(:low_sec), do: 3
  def security_tier_code(:warzone), do: 4
  def security_tier_code(_), do: 5

  @doc """
  聚合指定世界与角色的权威主权快照，供控制流 `SovereigntyView`（kind 58）直接下推或 CLI 观测。
  """
  @spec query_snapshot(pos_integer(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def query_snapshot(cid, world_id, opts \\ [])
      when is_integer(cid) and cid > 0 and is_binary(world_id) and byte_size(world_id) > 0 do
    now_utc = Keyword.get(opts, :now_utc, DateTime.utc_now())
    hub_server = Keyword.get(opts, :hub_server, HubServer)
    center_zx = Keyword.get(opts, :zone_x, 0)
    center_zz = Keyword.get(opts, :zone_z, 0)
    radius_units = Keyword.get(opts, :radius_units, 0)

    actor = load_actor(cid)
    %{zones: zones_map, cells: cells_map} = SovStore.load_world(world_id)

    {hubs, active_hub_counts} = HubServer.view_hubs(hub_server, world_id)
    current_zone = Map.get(cells_map, {center_zx, center_zz})

    wars = DataService.GuildWars.list_visible_wars(now_utc)
    frozen = filter_actor_frozen(PlotVaults.list_frozen_records(world_id), actor)
    vaults = load_actor_vaults(actor, world_id)

    org_ids =
      ([
         actor.nation_id,
         actor.guild_id
       ] ++
         Enum.map(Map.values(zones_map), & &1.sovereign_id) ++
         Enum.map(hubs, & &1.alliance_id) ++
         Enum.flat_map(wars, &[&1.attacker_org_id, &1.defender_org_id]))
      |> Enum.filter(&(is_integer(&1) and &1 > 0))
      |> Enum.uniq()

    org_names = load_org_names(org_ids)

    zone_entries =
      cells_map
      |> filter_cells(center_zx, center_zz, radius_units)
      |> Enum.map(fn {{zx, zz}, zone_id} ->
        z =
          Map.get(zones_map, zone_id, %{
            name: "无主荒原",
            sovereign_id: nil,
            security_tier: :null_sec,
            tax_bps: 0
          })

        sovereign_name = Map.get(org_names, z.sovereign_id, "")

        %{
          zx: zx,
          zz: zz,
          zone_id: zone_id,
          security_tier: security_tier_code(z.security_tier),
          sovereign_id: z.sovereign_id || 0,
          tax_bps: z.tax_bps,
          name: z.name,
          sovereign_name: sovereign_name
        }
      end)

    hub_entries =
      hubs
      |> focus_hub(current_zone, opts[:focus_hub_id])
      |> Enum.take(@max_hubs_in_view)
      |> Enum.map(fn h ->
        zone = Map.get(zones_map, h.zone_id)
        zone_name = if zone, do: zone.name, else: "分区 ##{h.zone_id}"
        alliance_count = Map.get(active_hub_counts, h.alliance_id, 1)
        eff_hourly = SovereigntyHub.hourly_fuel_cost(alliance_count, h.base_hourly_fuel)
        {ax, _ay, az} = h.anchor
        win = h.vulnerability_window || SovereigntyHub.default_window()
        start_h = Map.get(win, :start_hour_utc, 12)
        end_h = rem(start_h + Map.get(win, :duration_hours, 2), 24)

        can_manage =
          actor.nation_id == h.alliance_id and
            OrgPermissions.has?(actor.permissions, :manage_sov_hub)

        can_contest =
          actor.nation_id != nil and actor.nation_id != h.alliance_id and
            h.state in [:active, :low_fuel] and
            SovereigntyHub.in_vulnerability_window?(win, now_utc)

        %{
          hub_id: h.id,
          zone_id: h.zone_id,
          zone_name: zone_name,
          alliance_id: h.alliance_id,
          alliance_name: Map.get(org_names, h.alliance_id, "联盟 ##{h.alliance_id}"),
          state: hub_state_code(h.state),
          fuel_units: h.fuel_units,
          base_hourly_fuel: h.base_hourly_fuel,
          effective_hourly_fuel: eff_hourly,
          alliance_hub_count: alliance_count,
          vuln_start_utc: start_h,
          vuln_end_utc: end_h,
          anchor_x: ax,
          anchor_z: az,
          can_manage: if(can_manage, do: 1, else: 0),
          can_contest: if(can_contest, do: 1, else: 0),
          next_transition_text: format_transition(h.next_transition_at, now_utc)
        }
      end)

    war_entries =
      wars
      |> Enum.take(@max_wars_in_view)
      |> Enum.map(fn w ->
        can_renew =
          w.state == :active and
            actor.guild_id == w.attacker_org_id and
            OrgPermissions.has?(actor.permissions, :declare_war)

        %{
          war_id: w.id,
          attacker_org_id: w.attacker_org_id,
          defender_org_id: w.defender_org_id,
          attacker_name: Map.get(org_names, w.attacker_org_id, "组织 ##{w.attacker_org_id}"),
          defender_name: Map.get(org_names, w.defender_org_id, "组织 ##{w.defender_org_id}"),
          state: war_state_code(w.state),
          weekly_fee: w.weekly_fee,
          locked_hostile: if(w.state == :active, do: 1, else: 0),
          can_renew: if(can_renew, do: 1, else: 0),
          phase_timer_text: format_war_timer(w, now_utc)
        }
      end)

    frozen_entries =
      frozen
      |> Enum.take(@max_plots_in_view)
      |> Enum.map(fn rec ->
        zone = Map.get(zones_map, rec.zone_id)
        zone_name = if zone, do: zone.name, else: "分区 ##{rec.zone_id || 0}"
        {min_x, min_z} = rec.min
        {max_x, max_z} = rec.max
        rem_sec = max(DateTime.diff(rec.grace_expires_at, now_utc, :second), 0)

        %{
          grace_id: rec.id,
          zone_name: zone_name,
          holder_label: format_holder(rec.holder, org_names),
          bounds_text: "[#{min_x}..#{max_x}, #{min_z}..#{max_z}]",
          grace_remaining_hours: Float.round(rem_sec / 3600.0, 1),
          can_evacuate: 1
        }
      end)

    vault_entries =
      vaults
      |> Enum.take(@max_vaults_in_view)
      |> Enum.map(fn v ->
        zone = Map.get(zones_map, v.zone_id)
        zone_name = if zone, do: zone.name, else: "分区 ##{v.zone_id || 0}"
        {{x0, y0, z0}, {x1, y1, z1}} = v.box
        blocks = max((x1 - x0) * (y1 - y0) * (z1 - z0), 0)

        %{
          vault_id: v.id,
          zone_name: zone_name,
          label: "地块包 #{v.region_key}",
          block_count: blocks,
          payload_bytes: v.byte_size,
          reason_text: to_string(v.reason)
        }
      end)

    {:ok,
     %{
       world_id: world_id,
       actor_chain_text: format_actor_chain(actor, org_names),
       can_declare_war: if(OrgPermissions.has?(actor.permissions, :declare_war), do: 1, else: 0),
       current_utc_hour: now_utc.hour,
       zones: zone_entries,
       hubs: hub_entries,
       wars: war_entries,
       frozen_plots: frozen_entries,
       vaults: vault_entries
     }}
  end

  @doc """
  执行一次主权线协议操作（`1=refuel_hub`, `2=contest_hub`, `3=declare_war`, `4=renew_war`, `5=evacuate_plot`, `6=restore_vault`, `7=claim_unit`, `8=release_unit`, `9=anchor_hub`）。
  """
  @spec execute_action(pos_integer(), atom() | 1..9, map(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def execute_action(cid, action, params \\ %{}, opts \\ [])
      when is_integer(cid) and cid > 0 and is_map(params) do
    hub_server = Keyword.get(opts, :hub_server, HubServer)
    war_server = Keyword.get(opts, :war_server, GuildWars)
    pp_server = Keyword.get(opts, :plot_protection_server, PlotProtection)
    now_utc = Keyword.get(opts, :now_utc, DateTime.utc_now())

    with {:ok, norm} <- normalize_action(action) do
      actor = load_actor(cid)

      result =
        case norm do
          :anchor_hub ->
            world_id = Keyword.get(opts, :world_id, "qinglan")
            zone_id = Map.get(params, :target_id)
            {x, z} = coordinates(params)

            with true <-
                   Map.get(params, :world_id, world_id) == world_id || {:error, :world_mismatch},
                 true <- zone_id in 1..65_535 || {:error, :invalid_zone_id},
                 {:ok, y} <- anchor_y(Map.get(params, :text_param, "")),
                 {:ok, hub} <-
                   HubServer.anchor_hub(
                     hub_server,
                     actor,
                     %{
                       world_id: world_id,
                       zone_id: zone_id,
                       anchor: {x, y, z},
                       initial_fuel: Map.get(params, :amount, 0)
                     },
                     now_utc: now_utc,
                     charge_initial_fuel: true,
                     require_world: true
                   ) do
              {:ok,
               %{action: norm, target_id: hub.id, balance: Economy.balance({:character, cid})}}
            end

          :refuel_hub ->
            hub_id = Map.get(params, :target_id, 0)
            amount = Map.get(params, :amount, 0)

            if hub_id > 0 and amount > 0 do
              with {:ok, hub} <-
                     HubServer.refuel_hub(hub_server, actor, hub_id, amount, now_utc: now_utc) do
                {:ok,
                 %{action: norm, target_id: hub.id, balance: Economy.balance({:character, cid})}}
              end
            else
              {:error, :invalid_refuel_params}
            end

          :contest_hub ->
            hub_id = Map.get(params, :target_id, 0)

            cond do
              hub_id <= 0 ->
                {:error, :invalid_hub_id}

              is_nil(actor.nation_id) ->
                {:error, :no_alliance}

              true ->
                with {:ok, hub} <-
                       HubServer.contest_hub(hub_server, actor.nation_id, hub_id,
                         now_utc: now_utc
                       ) do
                  {:ok,
                   %{action: norm, target_id: hub.id, balance: Economy.balance({:character, cid})}}
                end
            end

          :declare_war ->
            defender_org_id = Map.get(params, :target_id, 0)
            weekly_fee = Map.get(params, :amount, 5_000)
            world_id = Keyword.get(opts, :world_id, "qinglan")
            hx = Map.get(params, :param_a, 0)
            hz = Map.get(params, :param_b, 0)

            with true <-
                   Map.get(params, :world_id, world_id) == world_id || {:error, :world_mismatch},
                 true <-
                   Map.get(params, :text_param, "") in ["", world_id] || {:error, :world_mismatch},
                 true <- defender_org_id > 0 || {:error, :invalid_defender_org} do
              war_params = %{
                attacker_org_id: actor.guild_id,
                defender_org_id: defender_org_id,
                weekly_fee: weekly_fee,
                war_hq_world_id: world_id,
                war_hq_anchor: {hx, 0, hz}
              }

              with {:ok, war} <-
                     GuildWars.declare_war(war_server, actor, war_params, now_utc: now_utc) do
                {:ok,
                 %{action: norm, target_id: war.id, balance: Economy.balance({:character, cid})}}
              end
            end

          :renew_war ->
            war_id = Map.get(params, :target_id, 0)

            if war_id > 0 do
              with {:ok, war} <- GuildWars.renew_war(war_server, actor, war_id, now_utc: now_utc) do
                {:ok,
                 %{action: norm, target_id: war.id, balance: Economy.balance({:character, cid})}}
              end
            else
              {:error, :invalid_war_id}
            end

          action when action in [:restore_vault, :claim_unit, :release_unit] ->
            world_id = Keyword.get(opts, :world_id, Map.get(params, :world_id, "qinglan"))
            target = Map.get(params, :target_id, 0)
            opts = Keyword.merge(opts, world_id: world_id, plot_protection_server: pp_server)

            with true <-
                   Map.get(params, :world_id, world_id) == world_id || {:error, :world_mismatch},
                 {:ok, _} <- plot_action(action, actor, target, params, opts) do
              {:ok,
               %{action: action, target_id: target, balance: Economy.balance({:character, cid})}}
            end

          :evacuate_plot ->
            grace_id = Map.get(params, :target_id, 0)

            if grace_id > 0 do
              with {:ok, vault} <- PlotProtection.evacuate_plot(pp_server, grace_id, actor) do
                {:ok,
                 %{
                   action: norm,
                   target_id: vault.vault_id,
                   balance: Economy.balance({:character, cid})
                 }}
              end
            else
              {:error, :invalid_grace_id}
            end
        end

      result
    end
  end

  defp plot_action(:restore_vault, actor, id, params, opts) do
    {x, z} = coordinates(params)

    with {:ok, y} <- target_y(Map.get(params, :text_param, "")) do
      PlotProtection.restore_vault(opts[:plot_protection_server], id, actor, {x, y, z}, opts)
    end
  end

  defp plot_action(action, actor, target, params, opts) do
    unit = coordinates(params)
    world_id = opts[:world_id]

    with {:ok, kind} <- holder_kind(target),
         {:ok, world} <- resolve_world(opts[:world_ref], opts[:plot_protection_server], world_id) do
      case action do
        :claim_unit ->
          sov = Keyword.get(opts, :sovereignty_server, Sovereignty)

          authorizer = fn claimant, min, max, holder ->
            Sovereignty.authorize_claim(sov, world_id, claimant, {min, max}, holder)
          end

          World.claim_units(world, actor, kind, [unit], authorizer: authorizer)

        :release_unit ->
          World.release_units(world, actor, kind, [unit])
      end
    end
  end

  defp coordinates(params), do: {Map.get(params, :param_a, 0), Map.get(params, :param_b, 0)}

  defp resolve_world(nil, server, id), do: PlotProtection.resolve_world(server, id)
  defp resolve_world(world, _, _), do: {:ok, world}

  defp holder_kind(0), do: {:ok, :character}
  defp holder_kind(1), do: {:ok, :guild}
  defp holder_kind(_), do: {:error, :invalid_holder_kind}

  defp anchor_y(text) do
    case target_y(text) do
      {:ok, nil} -> {:ok, 0}
      {:ok, y} when y in -2_147_483_648..2_147_483_647 -> {:ok, y}
      _ -> {:error, :invalid_anchor_y}
    end
  end

  defp target_y(""), do: {:ok, nil}

  defp target_y(text) when is_binary(text) do
    case Integer.parse(text) do
      {y, ""} -> {:ok, y}
      _ -> {:error, :invalid_target_y}
    end
  end

  defp target_y(_), do: {:error, :invalid_target_y}

  defp load_actor(cid) do
    case Orgs.inspect_member(cid) do
      nil ->
        %{
          cid: cid,
          name: "旅人 #{cid}",
          nation_id: nil,
          guild_id: nil,
          guild_permissions: [],
          permissions: []
        }

      info ->
        perms = Map.get(info, :permissions, [])

        %{
          cid: cid,
          name: Map.get(info, :name, "旅人 #{cid}"),
          nation_id: get_in(info, [:nation, :id]),
          guild_id: get_in(info, [:guild, :id]),
          role_name: get_in(info, [:role, :name]),
          guild_permissions: perms,
          permissions: perms
        }
    end
  end

  defp load_org_names([]), do: %{}

  defp load_org_names(ids) do
    from(o in Org, where: o.id in ^ids, select: {o.id, o.name})
    |> Repo.all()
    |> Map.new()
  end

  # 视图最多容纳 32 座，动作成功回推时优先包含刚落地的核心。
  defp focus_hub(hubs, zone, id) do
    Enum.sort_by(hubs, fn h -> {h.id != id, h.zone_id != zone, h.zone_id} end)
  end

  defp filter_cells(cells, cx, cz, radius) do
    for {{x, z}, _} = cell <- cells,
        distance = max(abs(x - cx), abs(z - cz)),
        radius <= 0 or distance <= radius do
      {distance, cell}
    end
    |> Enum.sort()
    |> Enum.take(@max_zone_cells_in_view)
    |> Enum.map(&elem(&1, 1))
  end

  defp filter_actor_frozen(records, actor) do
    Enum.filter(records, fn rec ->
      case rec.holder do
        {:character, cid} -> cid == actor.cid
        {:guild, gid} -> actor.guild_id != nil and gid == actor.guild_id
        _ -> false
      end
    end)
  end

  defp load_actor_vaults(actor, world_id) do
    char_vaults = PlotVaults.list_vaults({:character, actor.cid})

    guild_vaults =
      if is_integer(actor.guild_id) and actor.guild_id > 0 do
        PlotVaults.list_vaults({:guild, actor.guild_id})
      else
        []
      end

    (char_vaults ++ guild_vaults)
    |> Enum.filter(&(&1.world_id == world_id))
  end

  defp format_actor_chain(actor, org_names) do
    nation = if actor.nation_id, do: Map.get(org_names, actor.nation_id), else: nil
    guild = if actor.guild_id, do: Map.get(org_names, actor.guild_id), else: nil

    text = [nation, guild] |> Enum.reject(&is_nil/1) |> Enum.join(" · ")
    limit = MmoContracts.Session.Codec.max_actor_chain_bytes()

    if byte_size(text) > limit,
      do: String.byte_slice(text, 0, limit - byte_size("…")) <> "…",
      else: text
  end

  defp format_holder({:character, cid}, _org_names), do: "个人角色 ##{cid}"
  defp format_holder({:guild, gid}, org_names), do: Map.get(org_names, gid, "公会 ##{gid}")
  defp format_holder(other, _org_names), do: inspect(other)

  defp format_transition(nil, _now), do: "持续运行中"

  defp format_transition(%DateTime{} = dt, %DateTime{} = now) do
    sec = max(DateTime.diff(dt, now, :second), 0)
    hours = div(sec, 3600)
    mins = div(rem(sec, 3600), 60)
    "距下次状态跃迁 #{hours}h #{mins}m"
  end

  defp format_war_timer(%{state: :announced, starts_at: %DateTime{} = dt}, now) do
    sec = max(DateTime.diff(dt, now, :second), 0)
    "24h 预告期倒计时 #{div(sec, 3600)}h #{div(rem(sec, 3600), 60)}m"
  end

  defp format_war_timer(%{state: :active, expires_at: %DateTime{} = dt}, now) do
    sec = max(DateTime.diff(dt, now, :second), 0)
    days = div(sec, 86_400)
    hours = div(rem(sec, 86_400), 3600)
    "本周期剩余 #{days}天 #{hours}h"
  end

  defp format_war_timer(%{state: :cooldown, cooldown_until: dt}, now) do
    hours = div(DateTime.diff(dt, now, :second), 3600)
    "停战冷却剩余 #{div(hours, 24)}天 #{rem(hours, 24)}h"
  end

  defp format_war_timer(_, _), do: "已停战"
end
