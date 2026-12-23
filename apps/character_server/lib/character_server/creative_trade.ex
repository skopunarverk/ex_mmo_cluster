defmodule CharacterServer.CreativeTrade do
  @moduledoc """
  场景无关的蓝图授权与法术抄本商业交割入口（单库 PostgreSQL ACID，零跨 World Saga）。
  """

  alias CharacterServer.Economy
  alias DataService.CharacterSpells

  @doc "同一场景和买方的购买号只能绑定一份报价；单库 ACID 完成授权写入与记账，重放沿用原单。"
  @spec buy_prefab_license(pos_integer(), binary(), keyword()) :: {:ok, map()} | {:error, term()}
  def buy_prefab_license(buyer, definition_id, opts) when is_list(opts) do
    scene = opts[:scene_id]
    price = opts[:expected_price]
    key = opts[:purchase_id]

    cond do
      not is_integer(buyer) or buyer <= 0 or not is_binary(definition_id) or
          byte_size(definition_id) == 0 ->
        {:error, :invalid_purchase}

      not is_integer(price) or price < 0 ->
        {:error, :price_required}

      not is_integer(scene) or scene <= 0 or not is_binary(key) or key == "" ->
        {:error, :invalid_purchase}

      true ->
        sid = "prefab:#{scene}:#{buyer}:#{key}"

        request = %{
          scene_id: scene,
          settlement_id: sid,
          definition_id: definition_id,
          payer_cid: buyer,
          gross_currency: price,
          tax_bps: CharacterSpells.sales_tax_bps()
        }

        with {:ok, receipt} <- Economy.settle_prefab_license(request) do
          {:ok,
           %{
             purchase_id: sid,
             definition_id: definition_id,
             buyer_cid: buyer,
             owner_cid: receipt.owner_cid,
             price: receipt.price,
             fee: receipt.fee,
             net: receipt.net,
             world_seq: receipt.revision
           }}
        end
    end
  end

  @doc "作者设置抄本报价。"
  def set_spell_listing(cid, id, listed, price),
    do: CharacterSpells.set_listing(cid, id, listed, price)

  @doc "读取卖方报价。"
  def spell_listing(seller, id), do: CharacterSpells.get_listing(seller, id)

  @doc "按报价交割法术抄本，expected_digest 由接入方从当前 World 读取。"
  def buy_spell_recipe(buyer, seller, id, price, opts),
    do: CharacterSpells.buy_listed_spell(buyer, seller, id, price, opts[:purchase_id], opts)

  @doc "沿用卖方在前的调用顺序。"
  def trade_spell_recipe(seller, buyer, id, price, opts \\ []),
    do: buy_spell_recipe(buyer, seller, id, price, opts)
end
