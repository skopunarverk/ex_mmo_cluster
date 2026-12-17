defmodule DataService.Repo.Migrations.AddSpellListings do
  use Ecto.Migration

  def change do
    alter table(:character_spells) do
      add(:listed_for_sale, :boolean, null: false, default: false)
      add(:sale_price, :bigint, null: false, default: 0)
    end

    create(constraint(:character_spells, :sale_price_nonnegative, check: "sale_price >= 0"))

    create table(:spell_recipe_purchases, primary_key: false) do
      add(:purchase_id, :text, primary_key: true)
      add(:buyer_cid, :bigint, null: false)
      add(:seller_cid, :bigint, null: false)
      add(:source_spell_id, :bigint, null: false)
      add(:new_spell_id, :bigint, null: false)
      # 副本改名或删除后仍能重放原收据。
      add(:name, :text, null: false)
      add(:price, :bigint, null: false)
      add(:fee, :bigint, null: false)
      add(:inserted_at, :timestamptz, null: false)
    end
  end
end
