defmodule CharacterServer.SpellPurchaseTest do
  @moduledoc "只测试抄本交易缺失场景目录的拒绝路径，不连接数据库。"
  use ExUnit.Case, async: true

  test "未携带活动目录时不能开始扣款" do
    assert {:error, :magic_unavailable} =
             CharacterServer.CreativeTrade.buy_spell_recipe(2, 1, 3, 400, purchase_id: "no-catalog")
  end
end
