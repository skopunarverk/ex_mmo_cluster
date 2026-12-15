defmodule WorldServer.CreativeTrade do
  @moduledoc "创作交易只接纳当前场景的明确报价，由经济编排器预留资金、交付和终结。"

  alias WorldServer.Economy

  @sales_tax_bps 250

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
          tax_bps: @sales_tax_bps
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

  @doc "没有卖方上架确权前拒绝法术交易，不访问私有法术书。"
  def trade_spell_recipe(_seller, _buyer, _spell_id, _price, _opts \\ []),
    do: {:error, :spell_trade_requires_listing}
end
