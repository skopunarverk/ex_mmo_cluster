defmodule DataService.Repo.Migrations.CorePlacementFences do
  @moduledoc "保存物理锚点的 World 生效序号与主权失守后待完成的冻结工作。"
  use Ecto.Migration

  def change do
    alter table(:sovereignty_hubs) do
      add(:placed_seq, :bigint, null: false, default: 0)
      add(:fuel_remainder, :integer, null: false, default: 0)
      add(:freeze_pending, :boolean, null: false, default: false)
      add(:freeze_through_seq, :bigint)
    end

    create(
      constraint(:sovereignty_hubs, :hub_fuel_remainder_range,
        check: "fuel_remainder BETWEEN 0 AND 3599"
      )
    )

    create(index(:sovereignty_hubs, [:id], where: "freeze_pending", name: :hubs_pending_freeze))

    alter table(:guild_wars) do
      add(:placed_seq, :bigint, null: false, default: 0)
    end
  end
end
