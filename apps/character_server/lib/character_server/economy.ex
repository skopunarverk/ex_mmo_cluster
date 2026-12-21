defmodule CharacterServer.Economy do
  @moduledoc """
  全局系统功能（水平扩展决策稿 D1）：单库 PostgreSQL ACID 原子结算入口。

  货币复式账本（`DataService.Economy`）与角色材料/物品/装备/蓝图授权（`DataService.CharacterAssets`）
  位于同一 PostgreSQL 事务边界，彻底消除跨 `VoxelRegion.World` 的 Escrow + Reconciler 分布式 Saga：
  - 纯货币、纯材料/物品、钱↔料/物品双边交换及蓝图授权均在一笔 PG 事务内原子提交或整笔回滚；
  - 同 `settlement_id` 重放严格幂等，零孤儿托管、零刷钱、零刷料。
  """

  require Logger

  alias DataService.{CharacterAssets, Economy}
  alias MmoContracts.Economy, as: Contract

  @doc "只读查询角色钱包余额与修订号。"
  defdelegate wallet_state(cid), to: Economy

  @doc "只读查询任意账户余额。"
  defdelegate balance(account_key), to: Economy

  @doc "从 `{:system, :faucet}` 幂等投放货币。"
  defdelegate grant(idempotency_key, to_account, amount, meta \\ %{}), to: Economy

  @doc "两账户间幂等转账。"
  defdelegate transfer(idempotency_key, from, to, amount, kind \\ "transfer", meta \\ %{}),
    to: Economy

  @doc "全库复式账本零和与孤儿托管审计。"
  defdelegate audit_zero_sum(), to: Economy

  @doc "执行单库 ACID 原子结算（纯货币、纯资产或钱↔资产双边交换），不触碰任何 `VoxelRegion.World`。"
  @spec settle(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def settle(request, _opts \\ []) when is_map(request) do
    with {:ok, spec} <- normalize_request(request) do
      case CharacterAssets.settle_atomic(spec) do
        {:ok, res} ->
          unless res.replayed do
            item_cids =
              spec.transfers
              |> Enum.flat_map(fn
                %{from: from, to: to, asset: {:item, _, _, _}} ->
                  Enum.filter([from, to], &is_integer/1)

                _ ->
                  []
              end)
              |> Enum.concat(Map.get(res, :revoked_cids, []))

            if item_cids != [], do: CharacterServer.EquipmentNotifier.notify(item_cids)

            Logger.info(
              "character_economy_settlement settlement_id=#{spec.settlement_id} kind=#{spec.kind} " <>
                "scene_id=#{spec.scene_id} gross=#{spec.gross_currency} tax=#{spec.tax_currency} " <>
                "transfers=#{length(spec.transfers)} status=committed revision=#{res.revision}"
            )
          end

          {:ok, res}

        {:error, reason} ->
          Logger.info(
            "character_economy_settlement settlement_id=#{spec.settlement_id} kind=#{spec.kind} " <>
              "scene_id=#{spec.scene_id} status=rejected reason=#{inspect(reason)}"
          )

          {:error, reason}
      end
    end
  end

  @doc "单库 ACID 购买预制件蓝图商业授权。"
  @spec settle_prefab_license(map()) :: {:ok, map()} | {:error, term()}
  def settle_prefab_license(%{definition_id: def_id} = request) when is_binary(def_id) do
    CharacterAssets.settle_prefab_license_atomic(%{
      settlement_id: Map.fetch!(request, :settlement_id),
      scene_id: Map.fetch!(request, :scene_id),
      definition_id: def_id,
      payer_cid: Map.fetch!(request, :payer_cid),
      gross_currency: Map.fetch!(request, :gross_currency),
      tax_bps: Map.get(request, :tax_bps, 0)
    })
  end

  def settle_prefab_license(_), do: {:error, :invalid_settlement}

  defp normalize_request(request) do
    sid = Map.get(request, :settlement_id)
    kind = Map.get(request, :kind)
    scene_id = Map.get(request, :scene_id, 0)
    payer_cid = Map.get(request, :payer_cid) || 0
    payee_cid = Map.get(request, :payee_cid) || 0
    gross = Map.get(request, :gross_currency, 0)
    tax_bps = Map.get(request, :tax_bps, 0)
    transfers = Map.get(request, :transfers, [])
    meta = Map.get(request, :meta, %{})

    cond do
      not is_binary(sid) or sid == "" ->
        {:error, :invalid_settlement}

      not is_binary(kind) or kind == "" ->
        {:error, :invalid_settlement}

      not is_integer(scene_id) or scene_id < 0 ->
        {:error, :invalid_settlement}

      not is_integer(gross) or gross < 0 ->
        {:error, :invalid_amount}

      gross > 0 and
          (not is_integer(payer_cid) or payer_cid <= 0 or not is_integer(payee_cid) or
             payee_cid <= 0) ->
        {:error, :invalid_settlement}

      gross > 0 and payer_cid == payee_cid ->
        {:error, :self_trade_not_allowed}

      gross == 0 and transfers == [] ->
        {:error, :empty_settlement}

      not is_map(meta) ->
        {:error, :invalid_settlement}

      true ->
        with :ok <- Contract.validate_transfers(transfers),
             {:ok, %{fee: tax}} <- Contract.fee_and_net(gross, tax_bps) do
          {:ok,
           %{
             settlement_id: sid,
             kind: kind,
             scene_id: scene_id,
             payer_cid: payer_cid,
             payee_cid: payee_cid,
             gross_currency: gross,
             tax_currency: tax,
             transfers: transfers,
             meta: meta
           }}
        end
    end
  end
end
