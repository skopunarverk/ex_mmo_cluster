defmodule DataService.Repo.Migrations.AddGenesisSeedContractsAndCityProjects do
  use Ecto.Migration

  # World Genesis 开服初始数据支撑（docs/10-active/cross-cutting/2026-12-14-world-genesis-and-launch-data-design.md）：
  # 1. economy_contracts.seed_key + 部分唯一索引：支持势力执事 NPC 幂等发布与周期补挂公开委托合约；
  # 2. city_projects 表：持久化已批准的城市规划项目定义，解决重启后内存态丢失导致无法继续施工的问题。
  def up do
    alter table(:economy_contracts) do
      add(:seed_key, :string)
    end

    create(
      unique_index(:economy_contracts, [:hub_id, :seed_key],
        where: "status = 'open' AND seed_key IS NOT NULL",
        name: :economy_contracts_open_seed_key_idx
      )
    )

    create table(:city_projects, primary_key: false) do
      add(:project_id, :string, primary_key: true)
      add(:plan_rev, :integer, null: false)
      add(:plan_id, :string, null: false)
      add(:display_name, :string, null: false)
      add(:payload, :binary, null: false)

      timestamps(type: :utc_datetime_usec)
    end

    create(constraint(:city_projects, :city_projects_positive_rev, check: "plan_rev > 0"))
  end

  def down do
    drop(table(:city_projects))

    drop(
      index(:economy_contracts, [:hub_id, :seed_key],
        name: :economy_contracts_open_seed_key_idx
      )
    )

    alter table(:economy_contracts) do
      remove(:seed_key)
    end
  end
end
