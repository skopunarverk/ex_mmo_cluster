defmodule WorldServer.Org.Wire do
  @moduledoc "组织治理的会话边界。只接受会话角色编号，按事务内的组织与职位裁决，提交后刷新在线档案。"
  require Logger
  alias DataService.{Economy, Orgs, Repo}
  alias DataService.Schema.{Character, Org}
  alias MmoContracts.{OrgPermissions, Session}

  @actions ~w(create_guild create_alliance join_alliance leave_alliance invite_member kick_member leave_guild assign_role update_role_permissions set_standing set_tax_bps)a
  @codes Map.new(Enum.with_index(@actions, 1), fn {action, i} -> {i, action} end)
  @kinds %{"nation" => 1, "alliance" => 2, "guild" => 3}
  @relations %{1 => "allied", 2 => "friendly", 3 => "neutral", 4 => "hostile"}
  @required %{
    invite_member: :invite_member,
    kick_member: :kick_member,
    assign_role: :manage_roles,
    update_role_permissions: :manage_roles,
    set_standing: :set_diplomacy,
    set_tax_bps: :set_tax
  }

  @doc "读取同一快照中的身份、权限、金库与外交；会话标识由 Gate 添加。"
  def query_snapshot(cid, _opts \\ []) do
    result =
      transaction("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY", fn ->
        actor = actor(cid)
        g = actor.guild
        a = actor.alliance
        r = actor.role

        %{
          guild_id: actor.gid || 0,
          guild_name: (g && g.name) || "",
          guild_tax_bps: (g && g.tax_bps) || 0,
          guild_treasury: balance(g),
          alliance_id: (a && a.id) || 0,
          alliance_name: (a && a.name) || "",
          alliance_kind: (a && @kinds[a.kind]) || 0,
          alliance_treasury: balance(a),
          is_alliance_executor: flag(executor?(actor)),
          my_role_id: (r && r.id) || 0,
          my_role_name: (r && r.name) || "",
          my_permissions_mask: OrgPermissions.to_mask(actor.permissions),
          members: if(g, do: members(g.id), else: []),
          roles: if(g, do: roles(g.id), else: []),
          standings: standings(actor.gid, a && a.id),
          known_orgs:
            for(
              o <- Orgs.directory(),
              do: %Session.OrgDirectoryEntry{
                org_id: o.id,
                name: o.name,
                kind: @kinds[o.kind],
                sovereign_id: o.nation_id || 0
              }
            )
        }
      end)

    if match?({:error, _}, result),
      do: Logger.warning("org_query_failed cid=#{cid} reason=#{inspect(result)}")

    result
  end

  defp members(gid) do
    for {cid, name, r} <- Orgs.list_members_with_roles(gid) do
      %Session.OrgMemberEntry{
        cid: cid,
        name: name,
        role_id: r.id,
        role_name: r.name,
        priority: r.priority,
        is_leader: flag(r.system_key == "leader")
      }
    end
  end

  defp roles(gid) do
    for r <- Enum.take(Orgs.list_roles(gid), 16) do
      %Session.OrgRoleEntry{
        role_id: r.id,
        system_key: r.system_key || "",
        name: r.name,
        priority: r.priority,
        is_default: flag(r.is_default),
        permissions_mask: OrgPermissions.to_mask(r.permissions)
      }
    end
  end

  defp standings(gid, aid) do
    for {s, o} <- Orgs.list_standings(gid, aid) do
      %Session.OrgStandingEntry{
        target_org_id: o.id,
        target_name: o.name,
        target_kind: @kinds[o.kind],
        relation: Enum.find_value(@relations, fn {k, v} -> if v == s.relation, do: k end),
        locked: flag(s.locked)
      }
    end
  end

  defp flag(true), do: 1
  defp flag(false), do: 0
  defp balance(nil), do: 0
  defp balance(org), do: Economy.balance({:org, org.id})

  @doc "执行冻结动作码或对应原子。返回目标编号与操作后所在公会金库余额。"
  def execute_action(cid, code, params, opts \\ []) do
    action = Map.get(@codes, code, code)

    result =
      transaction("SET TRANSACTION ISOLATION LEVEL SERIALIZABLE", fn ->
        check(action in @actions, :invalid_action)
        p = Map.merge(%{target_id: 0, secondary_id: 0, text_param: "", value: 0}, params)

        check(
          p.target_id in 0..0x7FFFFFFFFFFFFFFF and p.secondary_id in 0..0x7FFFFFFFFFFFFFFF,
          :invalid_target
        )

        check(
          is_binary(p.text_param) and byte_size(p.text_param) <= 64 and
            String.valid?(p.text_param) and not String.contains?(p.text_param, <<0>>),
          :invalid_text
        )

        actor = actor(cid)
        if action != :create_guild, do: check(actor.role != nil, :not_guild_member)
        if perm = @required[action], do: check(perm in actor.permissions, :permission_denied)
        {target, affected} = apply_action(action, actor, p)

        guild =
          case action do
            :create_guild -> %{id: target}
            :leave_guild -> nil
            _ -> actor.guild
          end

        {%{target_id: target, balance: balance(guild)}, affected}
      end)

    case result do
      {:ok, {receipt, cids}} ->
        Logger.info(
          "org_action_committed cid=#{cid} action=#{action} target_id=#{receipt.target_id}"
        )

        refresh(cids, Keyword.put(opts, :initiator_cid, cid))
        {:ok, receipt}

      {:error, reason} ->
        Logger.warning(
          "org_action_rejected cid=#{cid} action=#{inspect(action)} reason=#{inspect(reason)}"
        )

        {:error, reason}
    end
  end

  # 已提交的动作不能因推送失败被客户端当作未执行而重放。
  defp refresh(cids, opts) do
    sync = WorldServer.Orgs.sync_online_members(cids, opts)
    if sync.failed != [], do: Logger.error("org_refresh_failed failures=#{inspect(sync.failed)}")
  rescue
    e in [Postgrex.Error, DBConnection.ConnectionError] ->
      Logger.error("org_refresh_failed cids=#{inspect(cids)} reason=#{Exception.message(e)}")
  catch
    :exit, reason ->
      Logger.error("org_refresh_failed cids=#{inspect(cids)} reason=#{inspect(reason)}")
  end

  defp transaction(isolation, fun) do
    Repo.transaction(fn ->
      Repo.query!(isolation)
      fun.()
    end)
    |> case do
      {:error, %{errors: errors}} ->
        if match?({_, [constraint: :unique, constraint_name: _]}, errors[:name]),
          do: {:error, :org_name_taken},
          else: {:error, :invalid_org}

      result ->
        result
    end
  rescue
    e in [Postgrex.Error, DBConnection.ConnectionError] ->
      Logger.error("org_transaction_failed reason=#{Exception.message(e)}")

      case e do
        %{postgres: %{code: :serialization_failure}} -> {:error, :concurrent_org_change}
        _ -> {:error, :org_storage_error}
      end
  end

  defp actor(cid) do
    c = Repo.get(Character, cid)
    check(match?(%Character{kind: "player"}, c), :character_not_found)
    g = c.guild_id && Repo.get!(Org, c.guild_id)
    r = g && Orgs.member_role(g.id, cid)

    %{
      cid: cid,
      gid: c.guild_id,
      guild: g,
      alliance: c.nation_id && Repo.get!(Org, c.nation_id),
      role: r,
      leader: r != nil and r.system_key == "leader",
      permissions: (r && r.permissions) || []
    }
  end

  defp executor?(%{gid: gid, alliance: %{kind: "alliance", executor_guild_id: gid}})
       when is_integer(gid), do: true

  defp executor?(_), do: false

  defp apply_action(:create_guild, a, p) do
    check(is_nil(a.guild), :already_in_guild)
    guild = saved(Orgs.create_guild_for_character(a.cid, name(p)))
    {guild.id, [a.cid]}
  end

  defp apply_action(:create_alliance, a, p) do
    check(a.leader or :manage_sov_hub in a.permissions, :leader_required)
    check(is_nil(a.guild.nation_id), :already_in_alliance)
    alliance = saved(Orgs.create_alliance(name(p), a.gid))
    {alliance.id, Orgs.member_cids(a.gid)}
  end

  defp apply_action(:join_alliance, a, p) do
    check(a.leader, :leader_required)
    check(is_nil(a.guild.nation_id), :already_in_alliance)
    check(p.target_id > 0, :sovereign_not_found)
    saved(Orgs.set_guild_sovereign(a.gid, p.target_id))
    {p.target_id, Orgs.member_cids(a.gid)}
  end

  defp apply_action(:leave_alliance, a, _) do
    check(a.leader, :leader_required)
    aid = a.guild.nation_id
    check(not is_nil(aid), :not_in_alliance)
    saved(Orgs.set_guild_sovereign(a.gid, nil))
    {aid, Orgs.member_cids(a.gid)}
  end

  defp apply_action(:invite_member, a, p) do
    c =
      if p.target_id == 0,
        do: Repo.get_by(Character, name: p.text_param),
        else: Repo.get(Character, p.target_id)

    check(match?(%Character{kind: "player"}, c), :character_not_found)
    check(is_nil(c.guild_id), :already_in_guild)
    check(Orgs.member_count(a.gid) < Session.Codec.max_org_members(), :guild_member_limit_reached)
    saved(Orgs.join(c.id, a.gid, role: "member"))
    {c.id, [c.id]}
  end

  defp apply_action(:kick_member, a, p) do
    check(a.cid != p.target_id, :cannot_kick_self)
    r = target_role(a, p.target_id)
    check(r.system_key != "leader" and r.priority > a.role.priority, :insufficient_role_rank)
    saved(Orgs.leave_guild(p.target_id))
    {p.target_id, [p.target_id]}
  end

  defp apply_action(:leave_guild, a, _) do
    if a.leader do
      {others, leaders} = Orgs.other_members(a.gid, a.cid)
      check(others == 0 or leaders > 0, :leader_must_transfer_before_leaving)
    end

    saved(Orgs.leave_guild(a.cid))
    {a.gid, [a.cid]}
  end

  defp apply_action(:assign_role, a, p) do
    old = target_role(a, p.target_id)
    new = guild_role(a, p.secondary_id)

    if a.leader do
      if a.cid == p.target_id and new.system_key != "leader" do
        {_, leaders} = Orgs.other_members(a.gid, a.cid)
        check(leaders > 0, :leader_must_transfer_before_leaving)
      end
    else
      check(
        old.priority > a.role.priority and new.priority > a.role.priority,
        :insufficient_role_rank
      )
    end

    saved(Orgs.assign_role(a.gid, p.target_id, new.id))
    {p.target_id, [p.target_id]}
  end

  defp apply_action(:update_role_permissions, a, p) do
    r = guild_role(a, p.target_id)
    check(r.system_key != "leader", :cannot_modify_leader_role)
    perms = saved(OrgPermissions.from_mask(p.value))

    unless a.leader do
      check(r.priority > a.role.priority, :insufficient_role_rank)
      check(perms -- a.permissions == [], :cannot_grant_unheld_permission)
    end

    saved(Orgs.update_role_permissions(r.id, perms))
    {r.id, Orgs.role_member_cids(r.id)}
  end

  defp apply_action(:set_standing, a, p) do
    source =
      cond do
        p.secondary_id in [0, a.gid] -> a.gid
        executor?(a) and p.secondary_id == a.alliance.id -> a.alliance.id
        true -> Repo.rollback(:not_alliance_executor)
      end

    check(source != p.target_id, :cannot_set_self_standing)
    relation = @relations[p.value] || Repo.rollback(:invalid_relation)
    org = Repo.get(Org, p.target_id)
    check(org != nil and is_map_key(@kinds, org.kind), :org_not_found)
    saved(Orgs.set_diplomacy(source, org.id, relation))
    {org.id, Orgs.member_cids(source)}
  end

  defp apply_action(:set_tax_bps, a, p) do
    saved(Orgs.set_tax_bps(a.gid, p.value))

    # 税率变更同步推送给全公会在线成员，确保保持面板开启的成员立即刷新税率展示。
    {a.gid, Orgs.member_cids(a.gid)}
  end

  defp guild_role(a, id),
    do: Enum.find(Orgs.list_roles(a.gid), &(&1.id == id)) || Repo.rollback(:role_not_found)

  defp target_role(a, cid), do: Orgs.member_role(a.gid, cid) || Repo.rollback(:not_guild_member)

  defp name(p) do
    text = String.trim(p.text_param)
    check(String.length(text) in 1..48, :invalid_org_name)
    text
  end

  defp check(true, _), do: :ok
  defp check(false, reason), do: Repo.rollback(reason)
  defp saved({:ok, value}), do: value
  defp saved({:error, reason}), do: Repo.rollback(reason)
end
