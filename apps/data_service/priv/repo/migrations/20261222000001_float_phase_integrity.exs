defmodule DataService.Repo.Migrations.FloatPhaseIntegrity do
  use Ecto.Migration

  # 锁内检查往返精度，保留原列非空、默认值与非负约束；材料余额仍为整数。
  def up do
    execute("LOCK TABLE character_materials IN ACCESS EXCLUSIVE MODE")

    execute("""
    DO $$ BEGIN
      IF EXISTS (SELECT FROM character_materials WHERE phase_units::float8::bigint <> phase_units) THEN
        RAISE EXCEPTION 'phase_units cannot be represented exactly as float8';
      END IF;
    END $$;
    """)

    execute("ALTER TABLE character_materials ALTER COLUMN phase_units TYPE double precision")

    # 损毁冰可同时为零焓、零完整度，不能与不参与相变的材料混为一谈。
    alter table(:character_materials) do
      add(:phase_present, :boolean, null: false, default: false)
    end

    execute(
      "UPDATE character_materials SET phase_present = TRUE WHERE phase_energy <> 0 OR phase_units <> 0"
    )
  end

  def down do
    execute("LOCK TABLE character_materials IN ACCESS EXCLUSIVE MODE")

    execute("""
    DO $$ BEGIN
      IF EXISTS (SELECT FROM character_materials WHERE phase_units::bigint::float8 <> phase_units OR (phase_present AND phase_units = 0 AND phase_energy = 0)) THEN
        RAISE EXCEPTION 'phase inventory cannot be restored losslessly';
      END IF;
    END $$;
    """)

    execute(
      "ALTER TABLE character_materials ALTER COLUMN phase_units TYPE bigint USING phase_units::bigint"
    )

    alter table(:character_materials) do
      remove(:phase_present)
    end
  end
end
