defmodule DataService.Repo.Migrations.SetVoxelPayloadStorageExternal do
  @moduledoc """
  体素持久化载荷（`VXP3` Zstd / `VXR` zlib）已在应用层压缩。
  将 PG TOAST 策略由默认 `EXTENDED` 切为 `EXTERNAL`，避免对大 `bytea` 重复做无收益的 pglz/lz4 压缩探测。
  """
  use Ecto.Migration

  def up do
    execute("ALTER TABLE voxel_page_segment ALTER COLUMN payload SET STORAGE EXTERNAL")
    execute("ALTER TABLE voxel_overlay_log ALTER COLUMN payload SET STORAGE EXTERNAL")
    execute("ALTER TABLE voxel_world_globals ALTER COLUMN payload SET STORAGE EXTERNAL")
  end

  def down do
    execute("ALTER TABLE voxel_page_segment ALTER COLUMN payload SET STORAGE EXTENDED")
    execute("ALTER TABLE voxel_overlay_log ALTER COLUMN payload SET STORAGE EXTENDED")
    execute("ALTER TABLE voxel_world_globals ALTER COLUMN payload SET STORAGE EXTENDED")
  end
end
