defmodule DataService.Repo.Migrations.CreatePlotVaults do
  use Ecto.Migration

  # 国家主权与公会结构 Sov-5：主权变更冻结宽限记录与 VXPL 地块安全寄存库。
  # 设计稿：docs/10-active/cross-cutting/2026-12-14-nation-sovereignty-and-guild-structure-design.md §5.3。
  def change do
    create table(:plot_vaults) do
      add(:world_id, :string, null: false)
      add(:zone_id, :integer)
      add(:region_key, :string, null: false)
      add(:holder_kind, :string, null: false)
      add(:holder_id, :bigint, null: false)
      add(:min_x, :integer, null: false)
      add(:min_z, :integer, null: false)
      add(:max_x, :integer, null: false)
      add(:max_z, :integer, null: false)
      add(:min_y, :integer, null: false)
      add(:max_y, :integer, null: false)
      add(:reason, :string, null: false)
      add(:fingerprint, :string, null: false)
      add(:vxpl_bytes, :binary, null: false)
      add(:byte_size, :integer, null: false)
      add(:status, :string, null: false, default: "stored")
      add(:restored_at, :utc_datetime_usec)

      timestamps()
    end

    create(
      constraint(:plot_vaults, :plot_vault_holder_kind,
        check: "holder_kind IN ('character', 'guild')"
      )
    )

    create(
      constraint(:plot_vaults, :plot_vault_status,
        check: "status IN ('stored', 'restored')"
      )
    )

    create(unique_index(:plot_vaults, [:world_id, :region_key]))
    create(index(:plot_vaults, [:holder_kind, :holder_id, :status]))

    create table(:plot_grace_records) do
      add(:world_id, :string, null: false)
      add(:zone_id, :integer)
      add(:region_seq, :bigint, null: false)
      add(:region_ord, :integer, null: false)
      add(:holder_kind, :string, null: false)
      add(:holder_id, :bigint, null: false)
      add(:min_x, :integer, null: false)
      add(:min_z, :integer, null: false)
      add(:max_x, :integer, null: false)
      add(:max_z, :integer, null: false)
      add(:grace_expires_at, :utc_datetime_usec, null: false)
      add(:reason, :string, null: false)
      add(:status, :string, null: false, default: "frozen")
      add(:vault_id, references(:plot_vaults, on_delete: :nilify_all))

      timestamps()
    end

    create(
      constraint(:plot_grace_records, :plot_grace_holder_kind,
        check: "holder_kind IN ('character', 'guild')"
      )
    )

    create(
      constraint(:plot_grace_records, :plot_grace_status,
        check: "status IN ('frozen', 'renewed', 'evacuated', 'auto_vaulted')"
      )
    )

    create(unique_index(:plot_grace_records, [:world_id, :region_seq, :region_ord]))
    create(index(:plot_grace_records, [:status, :grace_expires_at]))
    create(index(:plot_grace_records, [:holder_kind, :holder_id, :status]))
  end
end
