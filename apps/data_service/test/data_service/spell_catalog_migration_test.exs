defmodule DataService.SpellCatalogMigrationTest do
  @moduledoc "只测试离线抄本流，转换器替身按 id 返回不同裁决，不访问数据库。"
  use ExUnit.Case, async: true
  alias DataService.CharacterSpells

  test "活动书排除待确认和拒绝原稿，候选隔离、下架可追溯、重跑不重复转换" do
    rows =
      Stream.map(1..5, fn n ->
        %{
          id: n,
          cid: 17,
          name: "灯#{n}",
          program: <<n>>,
          catalog_digest: if(n == 5, do: <<2::256>>, else: <<1::256>>),
          listed_for_sale: n != 4,
          sale_price: if(n == 4, do: 0, else: 50)
        }
      end)

    convert = fn
      %{catalog_digest: <<2::256>>} ->
        :unchanged

      %{id: 1} ->
        {:ok, %{action: :strip_default_speed, catalog_digest: <<2::256>>, program: <<10>>}}

      %{id: 2} ->
        {:review_required,
         %{
           reason: :custom_transmit_speed,
           old_speed_mmps: 25_000,
           candidate_program: <<20>>,
           catalog_digest: <<2::256>>
         }}

      _ ->
        {:reject, :invalid_program}
    end

    report = CharacterSpells.migrate_catalog_records(rows, convert)

    assert [
             %{id: 1, program: <<10>>, catalog_digest: <<2::256>>, listed_for_sale: false},
             %{id: 5, listed_for_sale: true}
           ] = report.active

    assert [%{id: 1, action: :strip_default_speed}] = report.migrated

    assert [
             %{
               id: 2,
               program: <<2>>,
               listed_for_sale: false,
               sale_price: 0,
               catalog_digest: <<1::256>>,
               review: %{candidate_program: <<20>>}
             }
           ] = report.review_required

    assert [%{id: 3, listed_for_sale: false, reason: :invalid_program}, %{id: 4}] =
             report.rejected

    assert report.delisted_ids == [1, 2, 3]

    assert %{migrated: [], delisted_ids: []} =
             CharacterSpells.migrate_catalog_records(report.active, convert)
  end

  test "满书的不可用旧抄本完整留档，不再占用活动书的容量或名称" do
    rows =
      for id <- 1..CharacterSpells.max_spells(),
          do: %{
            id: id,
            cid: 1,
            name: "残卷#{id}",
            program: <<0>>,
            catalog_digest: <<0::256>>,
            listed_for_sale: false,
            sale_price: 0
          }

    report = CharacterSpells.migrate_catalog_records(rows, fn _ -> {:reject, :unknown_digest} end)
    assert report.active == []
    assert Enum.map(report.rejected, &Map.delete(&1, :reason)) == rows
  end
end
