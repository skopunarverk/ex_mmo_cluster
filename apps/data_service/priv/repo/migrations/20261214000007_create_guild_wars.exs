defmodule DataService.Repo.Migrations.CreateGuildWars do
  use Ecto.Migration

  # 国家主权与公会结构 Sov-6：公会 / 联盟正式宣战持久表（Factions.md §7.2）。
  def change do
    create table(:guild_wars) do
      add(:attacker_org_id, references(:orgs, on_delete: :delete_all), null: false)
      add(:defender_org_id, references(:orgs, on_delete: :delete_all), null: false)
      add(:state, :string, null: false, default: "announced")
      add(:war_hq_world_id, :string, null: false)
      add(:war_hq_x, :integer, null: false)
      add(:war_hq_y, :integer, null: false)
      add(:war_hq_z, :integer, null: false)
      add(:weekly_fee, :bigint, null: false, default: 0)
      add(:announced_at, :utc_datetime_usec, null: false)
      add(:starts_at, :utc_datetime_usec, null: false)
      add(:expires_at, :utc_datetime_usec)
      add(:ended_at, :utc_datetime_usec)
      add(:end_reason, :string)
      add(:cooldown_until, :utc_datetime_usec)

      timestamps()
    end

    create(
      constraint(:guild_wars, :guild_war_state,
        check: "state IN ('announced', 'active', 'ended')"
      )
    )

    create(
      constraint(:guild_wars, :guild_war_distinct_orgs,
        check: "attacker_org_id <> defender_org_id"
      )
    )

    create(
      unique_index(:guild_wars, [:attacker_org_id, :defender_org_id],
        where: "state IN ('announced', 'active')",
        name: :guild_wars_open_pair_unique_idx
      )
    )

    create(index(:guild_wars, [:state, :starts_at, :expires_at]))
    create(index(:guild_wars, [:attacker_org_id, :defender_org_id, :cooldown_until]))
  end
end
