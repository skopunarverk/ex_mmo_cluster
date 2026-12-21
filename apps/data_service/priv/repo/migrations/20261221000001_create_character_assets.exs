defmodule DataService.Repo.Migrations.CreateCharacterAssets do
  @moduledoc """
  场景无关角色资产与蓝图授权 PostgreSQL 真值表（水平扩展决策稿 D1）。

  与 `economy_accounts` 同库，使货币、材料、相态库存、物品堆叠、装备栏与蓝图授权可在单事务内原子提交，
  彻底消除跨 World 交易 Saga。
  """
  use Ecto.Migration

  def up do
    # 角色材料与相态库存（同一行原子持有余额与可选相态能量/份数）
    create table(:character_materials, primary_key: false) do
      add(:cid, :bigint, null: false, primary_key: true)
      add(:material, :integer, null: false, primary_key: true)
      add(:balance, :bigint, null: false, default: 0)
      add(:phase_energy, :float, null: false, default: 0.0)
      add(:phase_units, :bigint, null: false, default: 0)
      add(:revision, :bigint, null: false, default: 0)
      add(:updated_at, :utc_datetime_usec, null: false)
    end

    create(
      constraint(:character_materials, :character_materials_non_negative,
        check: "balance >= 0 AND phase_units >= 0"
      )
    )

    # 角色物品堆叠（slots_key 为规范化 slots 的 SHA-256 唯一键）
    create table(:character_items, primary_key: false) do
      add(:cid, :bigint, null: false, primary_key: true)
      add(:item_id, :integer, null: false, primary_key: true)
      add(:slots_key, :binary, null: false, primary_key: true)
      add(:slots, :map, null: false)
      add(:count, :bigint, null: false, default: 0)
      add(:revision, :bigint, null: false, default: 0)
      add(:updated_at, :utc_datetime_usec, null: false)
    end

    create(
      constraint(:character_items, :character_items_non_negative, check: "count >= 0")
    )

    # 角色装备槽（物品转出归零时同事务自动吊销）
    create table(:character_loadouts, primary_key: false) do
      add(:cid, :bigint, null: false, primary_key: true)
      add(:slot, :string, null: false, primary_key: true)
      add(:item_id, :integer, null: false)
      add(:slots_key, :binary, null: false)
      add(:slots, :map, null: false)
      add(:updated_at, :utc_datetime_usec, null: false)
    end

    # 角色施法者能量账（整数 mJ）
    create table(:character_caster_state, primary_key: false) do
      add(:cid, :bigint, null: false, primary_key: true)
      add(:energy_mj, :bigint, null: false, default: 0)
      add(:granted_j, :float, null: false, default: 0.0)
      add(:revision, :bigint, null: false, default: 0)
      add(:updated_at, :utc_datetime_usec, null: false)
    end

    create(
      constraint(:character_caster_state, :character_caster_energy_non_negative,
        check: "energy_mj >= 0"
      )
    )

    # 角色已调谐传送信标
    create table(:character_beacon_attunements, primary_key: false) do
      add(:cid, :bigint, null: false, primary_key: true)
      add(:beacon_id, :string, null: false, primary_key: true)
      add(:attuned_at, :utc_datetime_usec, null: false)
    end

    # 角色待身体吸收的食物/消耗品回执（seq 单调递增）
    create table(:character_food_receipts) do
      add(:cid, :bigint, null: false)
      add(:idempotency_key, :string, null: false)
      add(:receipt, :binary, null: false)
      add(:consumed, :boolean, null: false, default: false)
      add(:inserted_at, :utc_datetime_usec, null: false)
    end

    create(unique_index(:character_food_receipts, [:idempotency_key]))
    create(index(:character_food_receipts, [:cid, :consumed, :id]))

    # 预制件蓝图商业授权与持有人表
    create table(:prefab_licenses, primary_key: false) do
      add(:definition_id, :binary, null: false, primary_key: true)
      add(:owner_cid, :bigint, null: false)
      add(:mode, :string, null: false)
      add(:price, :bigint, null: false, default: 0)
      add(:updated_at, :utc_datetime_usec, null: false)
    end

    create(
      constraint(:prefab_licenses, :prefab_licenses_valid_mode,
        check: "mode IN ('private', 'public_free', 'licensed_royalty') AND price >= 0"
      )
    )

    create table(:prefab_license_holders, primary_key: false) do
      add(:definition_id,
        references(:prefab_licenses, column: :definition_id, type: :binary, on_delete: :delete_all),
        null: false,
        primary_key: true
      )

      add(:holder_cid, :bigint, null: false, primary_key: true)
      add(:granted_at, :utc_datetime_usec, null: false)
    end

    # 角色资产全局幂等凭证表（覆盖交易结算、供给、地形预扣/入账/退款）
    create table(:character_asset_receipts, primary_key: false) do
      add(:idempotency_key, :string, null: false, primary_key: true)
      add(:kind, :string, null: false)
      add(:cid, :bigint, null: false, default: 0)
      add(:status, :string, null: false)
      add(:payload, :map, null: false, default: %{})
      add(:revision, :bigint, null: false, default: 1)
      add(:inserted_at, :utc_datetime_usec, null: false)
      add(:updated_at, :utc_datetime_usec, null: false)
    end

    create(
      constraint(:character_asset_receipts, :character_asset_receipts_valid_status,
        check: "status IN ('committed', 'refunded')"
      )
    )
  end

  def down do
    drop(table(:character_asset_receipts))
    drop(table(:prefab_license_holders))
    drop(table(:prefab_licenses))
    drop(table(:character_food_receipts))
    drop(table(:character_beacon_attunements))
    drop(table(:character_caster_state))
    drop(table(:character_loadouts))
    drop(table(:character_items))
    drop(table(:character_materials))
  end
end
