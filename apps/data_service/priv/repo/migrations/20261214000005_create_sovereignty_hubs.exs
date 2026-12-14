defmodule DataService.Repo.Migrations.CreateSovereigntyHubs do
  use Ecto.Migration

  # 国家主权与公会结构 Sov-4：零安实体主权核心（SovHub / 界碑）持久表。
  # 设计稿：docs/10-active/cross-cutting/2026-12-14-nation-sovereignty-and-guild-structure-design.md §5.2 B。
  def change do
    create table(:sovereignty_hubs) do
      add(:world_id, :string, null: false)
      add(:zone_id, :integer, null: false)
      add(:alliance_id, references(:orgs, on_delete: :delete_all), null: false)
      add(:anchor_x, :integer, null: false)
      add(:anchor_y, :integer, null: false)
      add(:anchor_z, :integer, null: false)
      add(:state, :string, null: false, default: "anchoring")
      add(:fuel_units, :integer, null: false, default: 0)
      add(:base_hourly_fuel, :integer, null: false, default: 100)
      add(:fuel_updated_at, :utc_datetime_usec, null: false)
      add(:next_transition_at, :utc_datetime_usec)
      add(:vulnerability_window, :map, null: false)
      add(:pending_window, :map)
      add(:window_effective_at, :utc_datetime_usec)
      add(:contest_attacker_id, references(:orgs, on_delete: :nilify_all))

      timestamps()
    end

    create(
      constraint(:sovereignty_hubs, :sovereignty_hub_state,
        check:
          "state IN ('anchoring', 'active', 'low_fuel', 'contested', 'transferring', 'expired')"
      )
    )

    create(
      constraint(:sovereignty_hubs, :sovereignty_hub_non_negative_fuel,
        check: "fuel_units >= 0 AND base_hourly_fuel > 0"
      )
    )

    # 同一世界同一零安分区同一时刻至多存在一座未失效的主权核心。
    create(
      unique_index(:sovereignty_hubs, [:world_id, :zone_id],
        where: "state <> 'expired'",
        name: :sovereignty_hubs_active_zone_unique_idx
      )
    )

    create(index(:sovereignty_hubs, [:alliance_id, :state]))
    create(index(:sovereignty_hubs, [:world_id, :state]))
  end
end
