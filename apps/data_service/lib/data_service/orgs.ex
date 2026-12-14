defmodule DataService.Orgs do
  @moduledoc """
  全局系统功能：组织、成员与立场的持久真值（Voxim Docs/Factions.md §2、§3）。

  `profile/1` 在登录时把角色的主链与所属组织的立场组装成 `MmoContracts.Relation` 档案，随实体值传播；
  立场在会话期间不刷新（P1 只有登录前写入的作者数据，运行时变更与补发见 Factions §10）。
  其余函数是写入入口：P1 由 Test-only 作者脚本调用，P4 的玩家公会操作复用同一组函数。
  """

  import Ecto.Query, only: [from: 2]
  require Logger

  alias DataService.Repo
  alias DataService.Schema.{Character, Org, OrgMembership, OrgRole, OrgStanding}
  alias MmoContracts.OrgPermissions

  @doc "按名字取或建国家。"
  def ensure_nation(name), do: ensure(%{kind: "nation", name: name})

  @doc "按名字取或建玩家联盟（可选指定 `executor_guild_id`）。"
  def ensure_alliance(name, opts \\ []) do
    attrs =
      %{kind: "alliance", name: name}
      |> then(fn m ->
        case Keyword.get(opts, :executor_guild_id) do
          gid when is_integer(gid) and gid > 0 -> Map.put(m, :executor_guild_id, gid)
          _ -> m
        end
      end)

    ensure(attrs)
  end

  @doc """
  由指定玩家公会牵头创建玩家联盟（玩家国家），并在同一事务内：
  1. 新建 `kind = "alliance"` 且 `executor_guild_id = executor_guild_id`；
  2. 将执政公会的顶层归属 `nation_id` 设为该联盟，并同步更新其全部成员的 `characters.nation_id`。
  """
  @spec create_alliance(String.t(), pos_integer()) :: {:ok, Org.t()} | {:error, term()}
  def create_alliance(name, executor_guild_id)
      when is_binary(name) and is_integer(executor_guild_id) and executor_guild_id > 0 do
    Repo.transaction(fn ->
      case Repo.get(Org, executor_guild_id) do
        %Org{kind: "guild"} = guild ->
          case %Org{}
               |> Org.changeset(%{
                 kind: "alliance",
                 name: name,
                 executor_guild_id: guild.id
               })
               |> Repo.insert() do
            {:ok, alliance} ->
              {:ok, _} =
                guild
                |> Org.changeset(%{nation_id: alliance.id})
                |> Repo.update()

              Repo.update_all(
                from(c in Character, where: c.guild_id == ^guild.id),
                set: [nation_id: alliance.id]
              )

              Logger.info(
                "org_alliance_created alliance_id=#{alliance.id} name=#{alliance.name} executor_guild_id=#{guild.id}"
              )

              alliance

            {:error, changeset} ->
              Repo.rollback(changeset)
          end

        _ ->
          Repo.rollback(:executor_guild_not_found)
      end
    end)
  end

  @doc """
  设置玩家公会的顶层政体归属（`nil` = 自由中立；`nation` = 效忠系统国家；`alliance` = 加入玩家联盟）。
  在同一事务内同步更新该公会全部成员的 `characters.nation_id`，维护三层政治主链强一致。
  """
  @spec set_guild_sovereign(pos_integer(), pos_integer() | nil) ::
          {:ok, Org.t()} | {:error, term()}
  def set_guild_sovereign(guild_id, sovereign_id)
      when is_integer(guild_id) and guild_id > 0 and
             (is_nil(sovereign_id) or (is_integer(sovereign_id) and sovereign_id > 0)) do
    Repo.transaction(fn ->
      guild =
        case Repo.get(Org, guild_id) do
          %Org{kind: "guild"} = g -> g
          _ -> Repo.rollback(:guild_not_found)
        end

      if sovereign_id != nil do
        case Repo.get(Org, sovereign_id) do
          %Org{kind: kind} when kind in ["nation", "alliance"] -> :ok
          _ -> Repo.rollback(:sovereign_not_found)
        end
      end

      {:ok, updated} = guild |> Org.changeset(%{nation_id: sovereign_id}) |> Repo.update()

      Repo.update_all(
        from(c in Character, where: c.guild_id == ^guild_id),
        set: [nation_id: sovereign_id]
      )

      Logger.info(
        "org_guild_sovereign_changed guild_id=#{guild_id} prev_sovereign=#{inspect(guild.nation_id)} new_sovereign=#{inspect(sovereign_id)}"
      )

      updated
    end)
  end

  @doc "更换玩家联盟的执政公会；目标公会必须属于该联盟。"
  @spec set_alliance_executor(pos_integer(), pos_integer()) :: {:ok, Org.t()} | {:error, term()}
  def set_alliance_executor(alliance_id, guild_id)
      when is_integer(alliance_id) and alliance_id > 0 and is_integer(guild_id) and guild_id > 0 do
    case {Repo.get(Org, alliance_id), Repo.get(Org, guild_id)} do
      {%Org{kind: "alliance"} = alliance, %Org{kind: "guild", nation_id: ^alliance_id}} ->
        alliance |> Org.changeset(%{executor_guild_id: guild_id}) |> Repo.update()

      {%Org{kind: "alliance"}, _} ->
        {:error, :guild_not_in_alliance}

      _ ->
        {:error, :alliance_not_found}
    end
  end

  @doc "按名字取或建公会；`nation_id` 为 nil 表示不属于任何国家或联盟。自动幂等初始化 4 个预设职位。"
  def ensure_guild(name, nation_id) do
    with {:ok, org} <- ensure(%{kind: "guild", name: name, nation_id: nation_id}),
         :ok <- ensure_default_roles(org.id) do
      {:ok, org}
    end
  end

  @doc "为指定公会幂等补齐 4 个预设职位（`leader` / `officer` / `builder` / `member`）。"
  @spec ensure_default_roles(pos_integer()) :: :ok | {:error, term()}
  def ensure_default_roles(org_id) when is_integer(org_id) and org_id > 0 do
    existing =
      Repo.all(
        from(r in OrgRole,
          where: r.org_id == ^org_id and not is_nil(r.system_key),
          select: r.system_key
        )
      )
      |> MapSet.new()

    Repo.transaction(fn ->
      for preset <- OrgPermissions.preset_roles(), not MapSet.member?(existing, preset.system_key) do
        %OrgRole{}
        |> OrgRole.changeset(%{
          org_id: org_id,
          name: preset.name,
          system_key: preset.system_key,
          priority: preset.priority,
          is_default: preset.is_default,
          permissions: preset.permissions
        })
        |> Repo.insert!(on_conflict: :nothing)
      end

      :ok
    end)
    |> case do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "按优先级升序列出公会全部职位（包含规范化后的原子权限列表）。"
  @spec list_roles(pos_integer()) :: [map()]
  def list_roles(org_id) when is_integer(org_id) and org_id > 0 do
    Repo.all(from(r in OrgRole, where: r.org_id == ^org_id, order_by: [asc: r.priority, asc: r.id]))
    |> Enum.map(&role_summary/1)
  end

  @doc "在公会内新建自定义职位；`permissions` 按 `MmoContracts.OrgPermissions` 校验。"
  @spec create_role(pos_integer(), String.t(), [OrgPermissions.permission() | String.t()], keyword()) ::
          {:ok, map()} | {:error, term()}
  def create_role(org_id, name, permissions, opts \\ [])
      when is_integer(org_id) and org_id > 0 and is_binary(name) and is_list(permissions) do
    with %Org{kind: "guild"} <- Repo.get(Org, org_id) || {:error, :guild_not_found},
         {:ok, normalized} <- OrgPermissions.normalize(permissions) do
      attrs = %{
        org_id: org_id,
        name: name,
        priority: Keyword.get(opts, :priority, 50),
        is_default: Keyword.get(opts, :is_default, false),
        permissions: normalized
      }

      case %OrgRole{} |> OrgRole.changeset(attrs) |> Repo.insert() do
        {:ok, role} -> {:ok, role_summary(role)}
        {:error, changeset} -> {:error, changeset}
      end
    end
  end

  @doc "更新指定职位的原子权限集合；`leader` 系统职位不允许剥夺权限。"
  @spec update_role_permissions(pos_integer(), [OrgPermissions.permission() | String.t()]) ::
          {:ok, map()} | {:error, term()}
  def update_role_permissions(role_id, permissions)
      when is_integer(role_id) and role_id > 0 and is_list(permissions) do
    with %OrgRole{} = role <- Repo.get(OrgRole, role_id) || {:error, :role_not_found},
         :ok <- if(role.system_key == "leader", do: {:error, :leader_role_immutable}, else: :ok),
         {:ok, normalized} <- OrgPermissions.normalize(permissions),
         {:ok, updated} <-
           role |> OrgRole.changeset(%{permissions: normalized}) |> Repo.update() do
      summary = role_summary(updated)

      Logger.info(
        "org_role_permissions_updated org_id=#{updated.org_id} role_id=#{updated.id} name=#{updated.name} perms=#{inspect(summary.permissions)}"
      )

      {:ok, summary}
    end
  end

  @doc "授予公会成员新职位（支持按 `role_id`、职位 `system_key` 或职位 `name` 指定）。"
  @spec assign_role(pos_integer(), pos_integer(), pos_integer() | String.t()) ::
          {:ok, map()} | {:error, term()}
  def assign_role(org_id, cid, role_ref)
      when is_integer(org_id) and org_id > 0 and is_integer(cid) and cid > 0 do
    with %Character{guild_id: ^org_id} <- Repo.get(Character, cid) || {:error, :not_guild_member},
         :ok <- ensure_default_roles(org_id),
         {:ok, %OrgRole{} = role} <- resolve_role(org_id, role_ref),
         {:ok, _membership} <- upsert_membership(cid, org_id, role.id) do
      summary = role_summary(role)

      Logger.info(
        "org_membership_changed cid=#{cid} org_id=#{org_id} kind=guild action=role_change role=#{role.name} perms=#{inspect(summary.permissions)}"
      )

      {:ok, %{cid: cid, org_id: org_id, role: summary, permissions: summary.permissions}}
    end
  end

  @doc "查询角色在指定公会当前持有的原子权限列表；非该公会成员返回 `[]`。"
  @spec member_permissions(pos_integer(), pos_integer() | nil) :: [OrgPermissions.permission()]
  def member_permissions(cid, org_id)
      when is_integer(cid) and cid > 0 and is_integer(org_id) and org_id > 0 do
    case Repo.one(
           from(m in OrgMembership,
             join: r in OrgRole,
             on: r.id == m.role_id,
             where: m.character_id == ^cid and m.org_id == ^org_id,
             select: r.permissions
           )
         ) do
      nil -> []
      perms -> decode_permissions(perms)
    end
  end

  def member_permissions(_cid, _org_id), do: []

  @doc "查询持有指定职位的全部成员角色 ID（供在线权限热同步定位受影响会话）。"
  @spec role_member_cids(pos_integer()) :: [pos_integer()]
  def role_member_cids(role_id) when is_integer(role_id) and role_id > 0 do
    Repo.all(from(m in OrgMembership, where: m.role_id == ^role_id, select: m.character_id))
  end

  @doc "查询组织全部在线/离线成员角色 ID（按 `characters.guild_id` 或 `nation_id`）。"
  @spec member_cids(pos_integer()) :: [pos_integer()]
  def member_cids(org_id) when is_integer(org_id) and org_id > 0 do
    Repo.all(
      from(c in Character,
        where: c.guild_id == ^org_id or c.nation_id == ^org_id,
        select: c.id
      )
    )
  end

  @doc "CLI / RPC 只读诊断入口：返回角色政治主链、公会职位与原子权限。"
  @spec inspect_member(pos_integer()) :: map() | nil
  def inspect_member(cid) when is_integer(cid) and cid > 0 do
    case Repo.get(Character, cid) do
      nil ->
        nil

      %Character{} = character ->
        prof = profile(character)

        role =
          if is_integer(character.guild_id) do
            Repo.one(
              from(m in OrgMembership,
                join: r in OrgRole,
                on: r.id == m.role_id,
                where: m.character_id == ^cid and m.org_id == ^character.guild_id,
                select: r
              )
            )
            |> case do
              nil -> nil
              %OrgRole{} = r -> role_summary(r)
            end
          else
            nil
          end

        %{
          cid: cid,
          name: character.name,
          guild: prof.guild,
          nation: prof.nation,
          role: role,
          permissions: prof.guild_permissions,
          orders: DataService.Orders.list_memberships(cid)
        }
    end
  end

  @doc "按唯一名字只读查询组织；不存在返回 `nil`。"
  @spec get_by_name(String.t()) :: Org.t() | nil
  def get_by_name(name) when is_binary(name), do: Repo.get_by(Org, name: name)

  @doc "按唯一名字查找组织 ID；供创世配置、市场枢纽与浮空岛领地解耦硬编码 `org_id`。"
  @spec find_id_by_name(String.t()) :: {:ok, pos_integer()} | :error
  def find_id_by_name(name) when is_binary(name) do
    case Repo.one(from(o in Org, where: o.name == ^name, select: o.id)) do
      id when is_integer(id) and id > 0 -> {:ok, id}
      _ -> :error
    end
  end

  @doc "列出当前全部已注册组织（按 id 升序，供创世审计与 CLI 诊断使用）。"
  @spec list_all() :: [Org.t()]
  def list_all do
    Repo.all(from(o in Org, order_by: [asc: o.id]))
  end

  defp ensure(attrs) do
    case Repo.get_by(Org, name: attrs.name) do
      nil -> %Org{} |> Org.changeset(attrs) |> Repo.insert()
      org -> {:ok, org}
    end
  end

  @doc "写入（覆盖）`from` 对 `to` 的立场。"
  def put_standing(from_id, to_id, relation, locked, source) do
    %OrgStanding{}
    |> OrgStanding.changeset(%{
      from_org_id: from_id,
      to_org_id: to_id,
      relation: Atom.to_string(relation),
      locked: locked,
      source: source
    })
    |> Repo.insert(
      on_conflict: {:replace, [:relation, :locked, :source, :updated_at]},
      conflict_target: [:from_org_id, :to_org_id]
    )
  end

  @doc "按来源删除指定定向立场（如战争结束后仅清除来源为 `\"guild_war\"` 的锁定敌对立场）。"
  def delete_standing(from_id, to_id, source)
      when is_integer(from_id) and is_integer(to_id) and is_binary(source) do
    Repo.delete_all(
      from(s in OrgStanding,
        where: s.from_org_id == ^from_id and s.to_org_id == ^to_id and s.source == ^source
      )
    )

    :ok
  end

  @doc """
  把角色放进组织。加入公会时国家随公会（无国家的公会则清空国家），并在同一事务内写入 `org_memberships`
  （默认分配公会默认职位 `member`，可通过 `role: role_id | system_key | name` 指定）；直接入籍国家时，
  若原公会不属于该国则离开公会并清除旧职位记录。主链每层最多一个（Factions §2.1）。
  """
  def join(cid, org_id, opts \\ []) do
    org = Repo.get!(Org, org_id)
    character = Repo.get!(Character, cid)

    Repo.transaction(fn ->
      case org.kind do
        "guild" ->
          :ok = ensure_default_roles(org.id)
          role_ref = Keyword.get(opts, :role, :default)

          {:ok, role} =
            case resolve_role(org.id, role_ref) do
              {:ok, r} -> {:ok, r}
              {:error, reason} -> Repo.rollback(reason)
            end

          {:ok, updated} =
            character
            |> Ecto.Changeset.change(%{guild_id: org.id, nation_id: org.nation_id})
            |> Repo.update()

          {:ok, _} = upsert_membership(cid, org.id, role.id)

          Logger.info(
            "org_membership_changed cid=#{cid} org_id=#{org.id} kind=guild action=join role=#{role.name} perms=#{inspect(decode_permissions(role.permissions))}"
          )

          updated

        kind when kind in ["nation", "alliance"] ->
          guild = character.guild_id && Repo.get!(Org, character.guild_id)
          keep = guild != nil and guild.nation_id == org.id

          unless keep do
            Repo.delete_all(from(m in OrgMembership, where: m.character_id == ^cid))
          end

          {:ok, updated} =
            character
            |> Ecto.Changeset.change(%{guild_id: if(keep, do: guild.id), nation_id: org.id})
            |> Repo.update()

          Logger.info(
            "org_membership_changed cid=#{cid} org_id=#{org.id} kind=#{kind} action=join kept_guild=#{keep}"
          )

          updated

        "order" ->
          Repo.rollback(:use_orders_register)
      end
    end)
  end

  @doc "离开公会（同步清除 `org_memberships`）；国籍保留。"
  def leave_guild(cid) do
    Repo.transaction(fn ->
      character = Repo.get!(Character, cid)
      prev_guild = character.guild_id
      Repo.delete_all(from(m in OrgMembership, where: m.character_id == ^cid))
      {:ok, updated} = character |> Ecto.Changeset.change(guild_id: nil) |> Repo.update()

      Logger.info(
        "org_membership_changed cid=#{cid} org_id=#{inspect(prev_guild)} kind=guild action=leave"
      )

      updated
    end)
  end

  @doc "设置组织交易税率（0..2000 bps）；成员成交净收入按该比例划入 `{:org, org_id}` 金库。"
  @spec set_tax_bps(pos_integer(), non_neg_integer()) :: {:ok, Org.t()} | {:error, term()}
  def set_tax_bps(org_id, tax_bps)
      when is_integer(org_id) and org_id > 0 and is_integer(tax_bps) and tax_bps >= 0 and
             tax_bps <= 2_000 do
    case Repo.get(Org, org_id) do
      nil -> {:error, :org_not_found}
      org -> org |> Org.changeset(%{tax_bps: tax_bps}) |> Repo.update()
    end
  end

  def set_tax_bps(_org_id, _tax_bps), do: {:error, :invalid_bps}

  @doc "从组织金库 `{:org, org_id}` 幂等划拨资金给指定角色（复用复式记账零和转账）。"
  @spec withdraw_org_funds(String.t(), pos_integer(), pos_integer(), pos_integer(), map()) ::
          {:ok, map()} | {:error, term()}
  def withdraw_org_funds(idempotency_key, org_id, to_cid, amount, meta \\ %{})
      when is_binary(idempotency_key) and is_integer(org_id) and org_id > 0 and
             is_integer(to_cid) and to_cid > 0 and is_integer(amount) and amount > 0 do
    case Repo.get(Org, org_id) do
      nil ->
        {:error, :org_not_found}

      _org ->
        DataService.Economy.transfer(
          idempotency_key,
          {:org, org_id},
          {:character, to_cid},
          amount,
          "org_withdraw",
          Map.put(meta, :org_id, org_id)
        )
    end
  end

  @doc """
  一次性查询角色与指定枢纽组织的阵营上下文：
  - `org_relation`：`hub_org_id` 视角下的组织关系（`:own | :friendly | :neutral | :hostile`）；
  - `guild_id` / `guild_tax_bps`：角色所属公会及其当前交易税率；
  - `nation_id`：角色所属国家。
  角色不存在或未加入组织时安全返回默认中立与 0 公会税。
  """
  @spec character_hub_context(pos_integer(), pos_integer() | nil) :: %{
          org_relation: :own | :friendly | :neutral | :hostile,
          guild_id: pos_integer() | nil,
          guild_tax_bps: non_neg_integer(),
          nation_id: pos_integer() | nil
        }
  def character_hub_context(cid, hub_org_id) when is_integer(cid) and cid > 0 do
    case Ecto.Adapters.SQL.query!(
           Repo,
           """
           SELECT c.guild_id, c.nation_id, COALESCE(g.tax_bps, 0)
           FROM characters c
           LEFT JOIN orgs g ON g.id = c.guild_id
           WHERE c.id = $1
           """,
           [cid]
         ).rows do
      [[guild_id, nation_id, guild_tax_bps]] ->
        org_relation = resolve_org_relation(hub_org_id, guild_id, nation_id)

        %{
          org_relation: org_relation,
          guild_id: guild_id,
          guild_tax_bps: guild_tax_bps,
          nation_id: nation_id
        }

      [] ->
        %{org_relation: :neutral, guild_id: nil, guild_tax_bps: 0, nation_id: nil}
    end
  end

  @doc "批量查询角色名称映射 `%{cid => name}`，缺失角色省略。"
  @spec character_names([pos_integer()]) :: %{pos_integer() => String.t()}
  def character_names([]), do: %{}

  def character_names(cids) when is_list(cids) do
    ids = cids |> Enum.filter(&(is_integer(&1) and &1 > 0)) |> Enum.uniq()

    if ids == [] do
      %{}
    else
      Ecto.Adapters.SQL.query!(
        Repo,
        "SELECT id, name FROM characters WHERE id = ANY($1::bigint[])",
        [ids]
      ).rows
      |> Map.new(fn [id, name] -> {id, name} end)
    end
  end

  defp resolve_org_relation(nil, _guild_id, _nation_id), do: :neutral

  defp resolve_org_relation(hub_org_id, guild_id, _nation_id) when guild_id == hub_org_id,
    do: :own

  defp resolve_org_relation(hub_org_id, _guild_id, nation_id) when nation_id == hub_org_id,
    do: :own

  defp resolve_org_relation(hub_org_id, guild_id, nation_id) do
    targets = Enum.reject([guild_id, nation_id], &is_nil/1)

    if targets == [] do
      :neutral
    else
      rows =
        Ecto.Adapters.SQL.query!(
          Repo,
          """
          SELECT to_org_id, relation, locked
          FROM org_standings
          WHERE from_org_id = $1 AND to_org_id = ANY($2::bigint[])
          """,
          [hub_org_id, targets]
        ).rows

      pick_hub_standing(rows, guild_id, nation_id)
    end
  end

  defp pick_hub_standing([], _guild_id, _nation_id), do: :neutral

  defp pick_hub_standing(rows, guild_id, nation_id) do
    locked = Enum.find(rows, fn [_to, _rel, l] -> l end)

    chosen =
      locked ||
        Enum.find(rows, fn [to, _rel, _l] -> to == guild_id end) ||
        Enum.find(rows, fn [to, _rel, _l] -> to == nation_id end)

    case chosen do
      [_, "friendly", _] -> :friendly
      [_, "hostile", _] -> :hostile
      _ -> :neutral
    end
  end

  @doc "`MmoContracts.Relation` 档案：名字、主链、主链上组织对外的立场与当前公会职位原子权限。"
  def profile(%Character{} = character) do
    ids = Enum.reject([character.guild_id, character.nation_id], &is_nil/1)
    orgs = Repo.all(from(o in Org, where: o.id in ^ids)) |> Map.new(&{&1.id, &1})
    standings = Repo.all(from(s in OrgStanding, where: s.from_org_id in ^ids))
    guild_permissions = member_permissions(character.id, character.guild_id)

    %{
      name: character.name,
      guild: org_ref(orgs[character.guild_id]),
      nation: org_ref(orgs[character.nation_id]),
      guild_permissions: guild_permissions,
      standings:
        for s <- standings do
          %{
            from: if(s.from_org_id == character.guild_id, do: :guild, else: :nation),
            to: s.to_org_id,
            relation: String.to_existing_atom(s.relation),
            locked: s.locked,
            source: s.source
          }
        end
    }
  end

  @doc "按角色 ID 重新加载最新阵营与权限档案（供在线权限热同步调用）；角色不存在返回 nil。"
  @spec profile_by_cid(pos_integer()) :: map() | nil
  def profile_by_cid(cid) when is_integer(cid) and cid > 0 do
    case Repo.get(Character, cid) do
      nil -> nil
      %Character{} = character -> profile(character)
    end
  end

  defp org_ref(nil), do: nil
  defp org_ref(%Org{id: id, name: name}), do: %{id: id, name: name}

  defp resolve_role(org_id, :default) do
    case Repo.one(
           from(r in OrgRole,
             where: r.org_id == ^org_id and r.is_default == true,
             order_by: [asc: r.priority, asc: r.id],
             limit: 1
           )
         ) ||
           Repo.one(
             from(r in OrgRole,
               where: r.org_id == ^org_id and r.system_key == "member",
               limit: 1
             )
           ) do
      %OrgRole{} = role -> {:ok, role}
      nil -> {:error, :default_role_not_found}
    end
  end

  defp resolve_role(org_id, role_id) when is_integer(role_id) do
    case Repo.get_by(OrgRole, id: role_id, org_id: org_id) do
      %OrgRole{} = role -> {:ok, role}
      nil -> {:error, :role_not_found}
    end
  end

  defp resolve_role(org_id, ref) when is_binary(ref) do
    case Repo.one(
           from(r in OrgRole,
             where: r.org_id == ^org_id and (r.system_key == ^ref or r.name == ^ref),
             limit: 1
           )
         ) do
      %OrgRole{} = role -> {:ok, role}
      nil -> {:error, :role_not_found}
    end
  end

  defp resolve_role(_org_id, _ref), do: {:error, :role_not_found}

  defp upsert_membership(cid, org_id, role_id) do
    %OrgMembership{}
    |> OrgMembership.changeset(%{character_id: cid, org_id: org_id, role_id: role_id})
    |> Repo.insert(
      on_conflict: {:replace, [:org_id, :role_id, :updated_at]},
      conflict_target: [:character_id]
    )
  end

  defp role_summary(%OrgRole{} = r) do
    %{
      id: r.id,
      org_id: r.org_id,
      name: r.name,
      system_key: r.system_key,
      priority: r.priority,
      is_default: r.is_default,
      permissions: decode_permissions(r.permissions)
    }
  end

  defp decode_permissions(perms) when is_list(perms) do
    case OrgPermissions.normalize(perms) do
      {:ok, atoms} -> atoms
      _ -> []
    end
  end

  defp decode_permissions(_), do: []
end
