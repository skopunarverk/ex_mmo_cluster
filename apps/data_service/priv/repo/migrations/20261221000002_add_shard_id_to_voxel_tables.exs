defmodule DataService.Repo.Migrations.AddShardIdToVoxelTables do
  use Ecto.Migration

  @moduledoc """
  水平扩展决策稿 D3（Slice 3）：为体素日志、安全前缀与全局表引入 `shard_id` 分片维度，
  允许同一大陆（同一 `content_version`）下多个 `WorldShard` 各自拥有独立单调 `shard_seq` 与切点前缀，
  互不锁表、零主键冲突。

  既有生产库旧行自动获得 `shard_id = 'default'`，幂等平滑升级不丢数据；
  `voxel_page_segment` 已按 `(content_version, level, region_x, region_y, region_z, ...)` 空间坐标天然正交。
  """

  def up do
    # 1. voxel_overlay_log
    alter table(:voxel_overlay_log) do
      add(:shard_id, :text, null: false, default: "default")
    end

    drop_if_exists(
      unique_index(:voxel_overlay_log, [:content_version, :seq, :ordinal],
        name: :voxel_overlay_log_content_version_seq_ordinal_index
      )
    )

    create(
      unique_index(:voxel_overlay_log, [:content_version, :shard_id, :seq, :ordinal],
        name: :voxel_overlay_log_cv_shard_seq_ordinal_idx
      )
    )

    # 2. voxel_safe_prefix
    alter table(:voxel_safe_prefix) do
      add(:shard_id, :text, null: false, default: "default")
    end

    execute("ALTER TABLE voxel_safe_prefix DROP CONSTRAINT voxel_safe_prefix_pkey")
    execute("ALTER TABLE voxel_safe_prefix ADD PRIMARY KEY (content_version, shard_id)")

    # 3. voxel_world_globals
    alter table(:voxel_world_globals) do
      add(:shard_id, :text, null: false, default: "default")
    end

    execute("ALTER TABLE voxel_world_globals DROP CONSTRAINT voxel_world_globals_pkey")

    execute(
      "ALTER TABLE voxel_world_globals ADD PRIMARY KEY (content_version, shard_id, cut_seq)"
    )
  end

  def down do
    execute("ALTER TABLE voxel_world_globals DROP CONSTRAINT voxel_world_globals_pkey")
    execute("ALTER TABLE voxel_world_globals ADD PRIMARY KEY (content_version, cut_seq)")

    alter table(:voxel_world_globals) do
      remove(:shard_id)
    end

    execute("ALTER TABLE voxel_safe_prefix DROP CONSTRAINT voxel_safe_prefix_pkey")
    execute("ALTER TABLE voxel_safe_prefix ADD PRIMARY KEY (content_version)")

    alter table(:voxel_safe_prefix) do
      remove(:shard_id)
    end

    drop_if_exists(
      unique_index(:voxel_overlay_log, [:content_version, :shard_id, :seq, :ordinal],
        name: :voxel_overlay_log_cv_shard_seq_ordinal_idx
      )
    )

    alter table(:voxel_overlay_log) do
      remove(:shard_id)
    end

    create(
      unique_index(:voxel_overlay_log, [:content_version, :seq, :ordinal],
        name: :voxel_overlay_log_content_version_seq_ordinal_index
      )
    )
  end
end
