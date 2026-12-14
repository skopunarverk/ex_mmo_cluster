defmodule DataService.Repo.Migrations.ExpandOrgsAllianceAndOrders do
  use Ecto.Migration

  # 国家主权与公会结构 Sov-2：
  # 1. 扩展 `orgs.kind` 支持 `'alliance'`（玩家联盟/玩家国家）与 `'order'`（非排他公共/行业行会，如冒险者公会）；
  # 2. 为 `orgs` 增加 `executor_guild_id`（仅 `alliance` 可设置执政公会）；
  # 3. 新增 `order_memberships`（多对多非排他行会注册表，与 `characters.guild_id / nation_id` 政治主链彻底正交）。
  def up do
    drop(constraint(:orgs, :org_kind))

    alter table(:orgs) do
      add(:executor_guild_id, references(:orgs, on_delete: :nilify_all))
    end

    create(
      constraint(:orgs, :org_kind, check: "kind IN ('nation', 'alliance', 'guild', 'order')")
    )

    create(
      constraint(:orgs, :alliance_executor_only,
        check: "kind = 'alliance' OR executor_guild_id IS NULL"
      )
    )

    create table(:order_memberships, primary_key: false) do
      add(:character_id, references(:characters, on_delete: :delete_all), primary_key: true)
      add(:order_org_id, references(:orgs, on_delete: :delete_all), primary_key: true)
      add(:rank, :integer, null: false, default: 1)
      add(:status, :string, null: false, default: "active")
      add(:joined_at, :utc_datetime_usec, null: false)
      add(:promoted_at, :utc_datetime_usec)

      timestamps()
    end

    create(
      constraint(:order_memberships, :order_membership_rank, check: "rank >= 1 AND rank <= 6")
    )

    create(
      constraint(:order_memberships, :order_membership_status,
        check: "status IN ('active', 'suspended')"
      )
    )

    create(index(:order_memberships, [:order_org_id]))
    create(index(:order_memberships, [:character_id]))
  end

  def down do
    drop(table(:order_memberships))
    drop(constraint(:orgs, :alliance_executor_only))
    drop(constraint(:orgs, :org_kind))

    alter table(:orgs) do
      remove(:executor_guild_id)
    end

    create(constraint(:orgs, :org_kind, check: "kind IN ('nation', 'guild')"))
  end
end
