defmodule DataService.Repo.Migrations.CreateVoxelWorldState do
  @moduledoc "非空间实体与空间段共享发布前缀，按域、实体键独立保留切点版本。"
  use Ecto.Migration

  @doc "创建实体行表，已压缩的 VXP3 载荷仅允许外置。"
  def change do
    create table(:voxel_world_state, primary_key: false) do
      add(:content_version, :bigint, null: false, primary_key: true)
      add(:domain, :smallint, null: false, primary_key: true)
      add(:entity_key, :binary, null: false, primary_key: true)
      add(:cut_seq, :bigint, null: false, primary_key: true)
      add(:payload, :binary, null: false)
    end

    execute(
      "ALTER TABLE voxel_world_state ALTER COLUMN payload SET STORAGE EXTERNAL",
      "ALTER TABLE voxel_world_state ALTER COLUMN payload SET STORAGE EXTENDED"
    )
  end
end
