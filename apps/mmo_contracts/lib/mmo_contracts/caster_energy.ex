defmodule MmoContracts.CasterEnergy do
  @moduledoc "施法账户的整数毫焦结算规则。"
  @doc "只补足容量差额，已有超额能量完整保留。"
  def refill_mj(balance, capacity), do: max(capacity - balance, 0)
end
