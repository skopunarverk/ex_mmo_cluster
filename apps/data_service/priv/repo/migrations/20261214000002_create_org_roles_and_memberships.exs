defmodule DataService.Repo.Migrations.CreateOrgRolesAndMemberships do
  use Ecto.Migration

  # 国家主权与公会结构 Sov-1：玩家公会自定义职位（原子权限集合）与成员职位归属。
  # 设计稿：docs/10-active/cross-cutting/2026-12-14-nation-sovereignty-and-guild-structure-design.md §4.2。
  def change do
    create table(:org_roles) do
      add(:org_id, references(:orgs, on_delete: :delete_all), null: false)
      add(:name, :string, null: false)
      add(:system_key, :string)
      add(:priority, :integer, null: false, default: 100)
      add(:is_default, :boolean, null: false, default: false)
      add(:permissions, {:array, :string}, null: false, default: [])

      timestamps()
    end

    create(unique_index(:org_roles, [:org_id, :name]))

    create(
      unique_index(:org_roles, [:org_id, :system_key],
        where: "system_key IS NOT NULL",
        name: :org_roles_org_id_system_key_index
      )
    )

    create(index(:org_roles, [:org_id, :priority]))

    # 一人一公会主链：character_id 作为主键确保单角色至多一条公会职位记录，与 characters.guild_id 保持同步。
    create table(:org_memberships, primary_key: false) do
      add(:character_id, references(:characters, on_delete: :delete_all), primary_key: true)
      add(:org_id, references(:orgs, on_delete: :delete_all), null: false)
      add(:role_id, references(:org_roles, on_delete: :restrict), null: false)

      timestamps()
    end

    create(index(:org_memberships, [:org_id]))
    create(index(:org_memberships, [:role_id]))
  end
end
