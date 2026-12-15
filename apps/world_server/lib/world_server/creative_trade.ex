defmodule WorldServer.CreativeTrade do
  @moduledoc "蓝图授权由经济编排器跨 World 结算，法术抄本由法术书在同一数据库事务内交割。"

  alias WorldServer.Economy

  alias DataService.CharacterSpells

  @doc "同一场景和买方的购买号只能绑定一份报价。已预留或已提交的重放沿用原单。"
  def buy_prefab_license(buyer, definition_id, opts) do
    world = opts[:world_ref]
    scene = opts[:scene_id]
    price = opts[:expected_price]
    key = opts[:purchase_id]

    cond do
      is_nil(world) ->
        {:error, :world_unavailable}

      not is_integer(price) or price < 0 ->
        {:error, :price_required}

      not is_integer(scene) or scene <= 0 or not is_binary(key) or key == "" ->
        {:error, :invalid_purchase}

      true ->
        sid = "prefab:#{scene}:#{buyer}:#{key}"

        request = %{
          world_ref: world,
          scene_id: scene,
          settlement_id: sid,
          definition_id: definition_id,
          payer_cid: buyer,
          gross_currency: price,
          tax_bps: CharacterSpells.sales_tax_bps()
        }

        with {:ok, receipt} <- Economy.settle_prefab_license(request) do
          %{"payee_cid" => owner, "tax_currency" => fee} = receipt.payload

          {:ok,
           %{
             purchase_id: sid,
             definition_id: definition_id,
             buyer_cid: buyer,
             owner_cid: owner,
             price: price,
             fee: fee,
             net: price - fee,
             world_seq: receipt.world_seq
           }}
        end
    end
  end

  @doc "作者设置抄本报价。"
  def set_spell_listing(cid, id, listed, price),
    do: CharacterSpells.set_listing(cid, id, listed, price)

  @doc "读取卖方报价。"
  def spell_listing(seller, id), do: CharacterSpells.get_listing(seller, id)

  @doc "按报价交割法术抄本。"
  def buy_spell_recipe(buyer, seller, id, price, opts),
    do: CharacterSpells.buy_listed_spell(buyer, seller, id, price, opts[:purchase_id], opts)

  @doc "沿用卖方在前的调用顺序。"
  def trade_spell_recipe(seller, buyer, id, price, opts \\ []),
    do: buy_spell_recipe(buyer, seller, id, price, opts)
end
