defmodule DataService.Schema.Org do
  @moduledoc "全局系统功能：国家、联盟、公会或公共/行业行会（Sov-2）。公会最多挂在一个国家或联盟下。"
  use Ecto.Schema
  use MmoContracts.StateClassed, class: :durable_authoritative
  import Ecto.Changeset

  schema "orgs" do
    field(:kind, :string)
    field(:name, :string)
    field(:nation_id, :id)
    field(:executor_guild_id, :id)
    field(:tax_bps, :integer, default: 0)

    timestamps()
  end

  def changeset(org, attrs) do
    org
    |> cast(attrs, [:kind, :name, :nation_id, :executor_guild_id, :tax_bps])
    |> validate_required([:kind, :name])
    |> validate_inclusion(:kind, ["nation", "alliance", "guild", "order"])
    |> validate_number(:tax_bps, greater_than_or_equal_to: 0, less_than_or_equal_to: 2_000)
    |> check_constraint(:nation_id, name: :nation_has_no_nation)
    |> check_constraint(:executor_guild_id, name: :alliance_executor_only)
    |> check_constraint(:tax_bps, name: :orgs_valid_tax_bps)
    |> unique_constraint(:name)
  end
end

defmodule DataService.Schema.OrgStanding do
  @moduledoc "全局系统功能：组织对组织的立场；锁定条目（战争、盟约）下级不能覆盖（Factions.md §3）。"
  use Ecto.Schema
  use MmoContracts.StateClassed, class: :durable_authoritative
  import Ecto.Changeset

  @primary_key false
  schema "org_standings" do
    field(:from_org_id, :id, primary_key: true)
    field(:to_org_id, :id, primary_key: true)
    field(:relation, :string)
    field(:locked, :boolean, default: false)
    field(:source, :string)

    timestamps()
  end

  def changeset(standing, attrs) do
    standing
    |> cast(attrs, [:from_org_id, :to_org_id, :relation, :locked, :source])
    |> validate_required([:from_org_id, :to_org_id, :relation, :source])
    |> validate_inclusion(:relation, ["allied", "friendly", "neutral", "hostile"])
  end
end

defmodule DataService.Schema.OrgRole do
  @moduledoc "全局系统功能：公会职位与原子权限集合（Sov-1，权限名称 SSOT 见 `MmoContracts.OrgPermissions`）。"
  use Ecto.Schema
  use MmoContracts.StateClassed, class: :durable_authoritative
  import Ecto.Changeset

  alias MmoContracts.OrgPermissions

  schema "org_roles" do
    field(:org_id, :id)
    field(:name, :string)
    field(:system_key, :string)
    field(:priority, :integer, default: 100)
    field(:is_default, :boolean, default: false)
    field(:permissions, {:array, :string}, default: [])

    timestamps()
  end

  def changeset(role, attrs) do
    {attrs, perm_error} = normalize_permission_attrs(attrs)

    role
    |> cast(attrs, [:org_id, :name, :system_key, :priority, :is_default, :permissions])
    |> maybe_put_perm_error(perm_error)
    |> validate_required([:org_id, :name, :priority])
    |> validate_length(:name, min: 1, max: 64)
    |> validate_number(:priority, greater_than_or_equal_to: 0, less_than_or_equal_to: 10_000)
    |> unique_constraint([:org_id, :name])
    |> unique_constraint([:org_id, :system_key], name: :org_roles_org_id_system_key_index)
  end

  defp normalize_permission_attrs(attrs) when is_map(attrs) do
    cond do
      Map.has_key?(attrs, :permissions) ->
        normalize_key(attrs, :permissions)

      Map.has_key?(attrs, "permissions") ->
        normalize_key(attrs, "permissions")

      true ->
        {attrs, nil}
    end
  end

  defp normalize_permission_attrs(attrs), do: {attrs, nil}

  defp normalize_key(attrs, key) do
    case OrgPermissions.normalize(Map.get(attrs, key)) do
      {:ok, normalized} ->
        {Map.put(attrs, key, OrgPermissions.to_strings(normalized)), nil}

      {:error, {:invalid_permissions, invalid}} ->
        {Map.delete(attrs, key), "包含未知原子权限: #{inspect(invalid)}"}
    end
  end

  defp maybe_put_perm_error(changeset, nil), do: changeset
  defp maybe_put_perm_error(changeset, msg), do: add_error(changeset, :permissions, msg)
end

defmodule DataService.Schema.OrgMembership do
  @moduledoc "全局系统功能：角色在公会中的职位归属（单角色单公会，`character_id` 为主键）。"
  use Ecto.Schema
  use MmoContracts.StateClassed, class: :durable_authoritative
  import Ecto.Changeset

  @primary_key false
  schema "org_memberships" do
    field(:character_id, :id, primary_key: true)
    field(:org_id, :id)
    field(:role_id, :id)

    timestamps()
  end

  def changeset(membership, attrs) do
    membership
    |> cast(attrs, [:character_id, :org_id, :role_id])
    |> validate_required([:character_id, :org_id, :role_id])
  end
end

defmodule DataService.Schema.OrderMembership do
  @moduledoc "全局系统功能：非排他公共/行业行会（如冒险者公会）成员职阶与状态（Sov-2，与政治主链正交）。"
  use Ecto.Schema
  use MmoContracts.StateClassed, class: :durable_authoritative
  import Ecto.Changeset

  @primary_key false
  schema "order_memberships" do
    field(:character_id, :id, primary_key: true)
    field(:order_org_id, :id, primary_key: true)
    field(:rank, :integer, default: 1)
    field(:status, :string, default: "active")
    field(:joined_at, :utc_datetime_usec)
    field(:promoted_at, :utc_datetime_usec)

    timestamps()
  end

  def changeset(membership, attrs) do
    membership
    |> cast(attrs, [:character_id, :order_org_id, :rank, :status, :joined_at, :promoted_at])
    |> validate_required([:character_id, :order_org_id, :rank, :status, :joined_at])
    |> validate_number(:rank, greater_than_or_equal_to: 1, less_than_or_equal_to: 6)
    |> validate_inclusion(:status, ["active", "suspended"])
  end
end
