defmodule VoxelRegion.TestSupport.MagicCatalog do
  @moduledoc "只测试：历史符号进入现行目录时允许的语义变化。"

  @doc "〈遇〉不再由无接触事件的〈传〉单独满足，其他旧定义逐项保留。"
  def expected_symbols(old) do
    update_in(old.symbols[34].requires_any, &(&1 -- [["motion:transmit"]])).symbols
  end
end
