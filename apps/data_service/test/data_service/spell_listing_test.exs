defmodule DataService.SpellListingTest do
  @moduledoc "只测试锁定卖方行后、扣款前的交割条件，无数据库。"
  use ExUnit.Case, async: true
  alias DataService.CharacterSpells

  test "即使价格相符，过期目录仍拒绝交割" do
    old = <<1::256>>
    active = <<2::256>>

    assert {:error, :obsolete_catalog} =
             CharacterSpells.check_listing(true, 400, old, 400, active)

    assert :ok = CharacterSpells.check_listing(true, 400, active, 400, active)
  end
end
