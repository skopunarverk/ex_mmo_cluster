defmodule DataService.Repo.Migrations.CreateSovereigntyZones do
  use Ecto.Migration

  # 国家主权与公会结构 Sov-3：按 world_id 隔离的 32 m 固定行政分区表与网格映射表。
  # 设计稿：docs/10-active/cross-cutting/2026-12-14-nation-sovereignty-and-guild-structure-design.md §5.1。
  def change do
    create table(:sovereignty_zones) do
      add(:world_id, :string, null: false)
      add(:zone_id, :integer, null: false)
      add(:name, :string, null: false)
      add(:sovereign_id, references(:orgs, on_delete: :nilify_all))
      add(:security_tier, :string, null: false, default: "null_sec")
      add(:tax_bps, :integer, null: false, default: 0)
      add(:land_policy, :map, null: false, default: %{})

      timestamps()
    end

    create(unique_index(:sovereignty_zones, [:world_id, :zone_id]))

    create(
      constraint(:sovereignty_zones, :sovereignty_zone_id_range,
        check: "zone_id >= 1 AND zone_id <= 65535"
      )
    )

    create(
      constraint(:sovereignty_zones, :sovereignty_zone_security_tier,
        check: "security_tier IN ('city', 'high_sec', 'low_sec', 'warzone', 'null_sec')"
      )
    )

    create(
      constraint(:sovereignty_zones, :sovereignty_zone_tax_bps,
        check: "tax_bps >= 0 AND tax_bps <= 2000"
      )
    )

    create table(:sovereignty_zone_cells, primary_key: false) do
      add(:world_id, :string, primary_key: true)
      add(:zx, :integer, primary_key: true)
      add(:zz, :integer, primary_key: true)
      add(:zone_id, :integer, null: false)
    end

    create(index(:sovereignty_zone_cells, [:world_id, :zone_id]))
  end
end
