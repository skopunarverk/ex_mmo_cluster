defmodule WorldServer.Economy do
  @moduledoc """
  全局系统功能：跨 World 与 PostgreSQL 复式账本的原子结算编排器（Saga，无阻塞 2PC）。

  结算三步协议（docs/10-active/economy/2026-11-26-circulation-and-economy-design.md §4）：
  1. PG 单事务落 `reserved` 结算单并将买方资金扣入 `{:escrow, settlement_id}`；
  2. 向对应 `VoxelRegion.World` 发送幂等划转或蓝图授权请求，交付与收据同笔持久化；
  3. World 明确成功 → PG 放款净额给卖方 + 税额入 `:sink` 并标 `committed`；
     World 明确拒绝 → PG 全额退回买方并标 `aborted`；
     World 调用超时/异常（结果未知）→ **保留 `reserved`**，绝不盲目退款，交由
     `WorldServer.Economy.Reconciler` 经 `cancel_trade_receipt` 裁决后补跑终结或退款。
  """

  require Logger

  alias MmoContracts.Economy, as: Contract

  @default_expires_ms 30_000

  @doc "执行一笔跨 World 幂等结算；支持纯货币、纯材料或钱↔料双边原子交换。"
  @spec settle(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def settle(request, opts \\ []) when is_map(request) and is_list(opts) do
    ledger_mod = Keyword.get(opts, :ledger_mod, DataService.Economy)
    world_mod = Keyword.get(opts, :world_mod, VoxelRegion.World)

    with {:ok, spec} <- normalize_request(request),
         {:ok, world_ref} <- resolve_world(spec) do
      do_settle(spec, world_ref, ledger_mod, world_mod)
    end
  end

  @doc "使用与材料交易相同的托管和恢复流程，交付由指定 World 原子授予授权并落收据。"
  def settle_prefab_license(%{world_ref: world, definition_id: id} = request)
      when not is_nil(world) do
    spec =
      Map.merge(request, %{
        kind: "prefab_license",
        meta: %{"definition_id" => Base.encode64(id)},
        expires_in_ms: @default_expires_ms,
        transfers: []
      })

    with {:ok, row} <- license_reservation(spec),
         :ok <- match_purchase(spec, row) do
      resume(
        row,
        Map.put(spec, :payee_cid, Map.fetch!(row.payload, "payee_cid")),
        world,
        DataService.Economy,
        VoxelRegion.World
      )
    end
  end

  defp license_reservation(spec) do
    case DataService.Economy.get_settlement(spec.settlement_id) do
      nil -> reserve_license(spec)
      existing -> {:ok, existing}
    end
  end

  defp reserve_license(spec) do
    case VoxelRegion.World.prefab_license_status(
           spec.world_ref,
           spec.definition_id,
           spec.payer_cid
         ) do
      {:error, _} = error ->
        error

      %{price: current} when spec.gross_currency != current ->
        {:error, :price_changed}

      %{mode: :public_free} ->
        {:error, :prefab_is_free}

      %{owner: owner} when owner == spec.payer_cid ->
        {:error, :self_trade_not_allowed}

      %{licensed: true} ->
        {:error, :already_licensed}

      %{owner: owner} ->
        with {:ok, %{fee: fee}} <- Contract.fee_and_net(spec.gross_currency, spec.tax_bps) do
          reserve(Map.merge(spec, %{payee_cid: owner, tax_currency: fee}), DataService.Economy)
        end
    end
  end

  defp do_settle(spec, world_ref, ledger_mod, world_mod) do
    with {:ok, row} <- reserve(spec, ledger_mod) do
      resume(row, spec, world_ref, ledger_mod, world_mod)
    end
  end

  defp reserve(spec, ledger_mod) do
    reserve_attrs = %{
      kind: spec.kind,
      scene_id: spec.scene_id,
      payer_cid: spec.payer_cid,
      payee_cid: spec.payee_cid,
      gross_currency: spec.gross_currency,
      tax_currency: spec.tax_currency,
      payload: Map.put(spec.meta, "transfers_count", length(spec.transfers)),
      expires_at: DateTime.add(DateTime.utc_now(), spec.expires_in_ms, :millisecond)
    }

    ledger_mod.reserve_settlement(spec.settlement_id, reserve_attrs)
  end

  # 并发插入可能交错，作者只取预留单，报价和定义必须与本次购买一致。
  defp match_purchase(spec, row) do
    if row.kind == spec.kind and row.scene_id == spec.scene_id and
         row.payload["payer_cid"] == spec.payer_cid and
         row.payload["definition_id"] == spec.meta["definition_id"] and
         row.payload["gross_currency"] == spec.gross_currency,
       do: :ok,
       else: {:error, :purchase_conflict}
  end

  defp resume(row, spec, world_ref, ledger_mod, world_mod) do
    case row do
      %{status: "committed"} = existing ->
        {:ok, existing}

      %{status: "aborted", reason: reason} ->
        {:error, decode_abort_reason(reason)}

      %{status: "reserved"} ->
        log_stage(spec, :reserved, nil, :ok)
        execute_world_stage(spec, world_ref, ledger_mod, world_mod)
    end
  end

  defp deliver(%{definition_id: id} = spec, world, mod) do
    purchase = %{
      purchase_id: spec.settlement_id,
      owner_cid: spec.payee_cid,
      buyer_cid: spec.payer_cid,
      expected_price: spec.gross_currency
    }

    case mod.grant_prefab_license(world, id, purchase) do
      {:ok, _} = success ->
        success

      {:error, _} = rejection ->
        # 同单并发或迟到请求仍可能交付。只在墓碑持久化后退款。
        case mod.cancel_trade_receipt(world, spec.settlement_id) do
          :cancelled -> rejection
          {:already_committed, seq} -> {:ok, seq}
          {:error, reason} -> {:world_exit, reason}
        end
    end
  end

  defp deliver(spec, world, mod) do
    audit = Map.merge(spec.meta, %{kind: spec.kind, scene_id: spec.scene_id})
    mod.settle_trade(world, spec.settlement_id, spec.transfers, audit)
  end

  defp execute_world_stage(spec, world_ref, ledger_mod, world_mod) do
    world_result =
      try do
        deliver(spec, world_ref, world_mod)
      catch
        :exit, reason -> {:world_exit, reason}
      end

    case world_result do
      {:ok, world_seq} ->
        log_stage(spec, :world_ok, world_seq, :ok)

        case ledger_mod.commit_settlement(spec.settlement_id, world_seq) do
          {:ok, committed} ->
            log_stage(spec, :committed, world_seq, :ok)
            {:ok, committed}

          {:error, reason} ->
            Logger.error(
              "economy_settlement settlement_id=#{spec.settlement_id} kind=#{spec.kind} stage=commit_failed world_seq=#{world_seq} reason=#{inspect(reason)}"
            )

            {:error, reason}
        end

      {:error, reason} ->
        log_stage(spec, :world_err, nil, reason)

        case ledger_mod.abort_settlement(spec.settlement_id, reason) do
          {:ok, _aborted} ->
            log_stage(spec, :aborted, nil, reason)
            {:error, reason}

          {:error, abort_err} ->
            Logger.error(
              "economy_settlement settlement_id=#{spec.settlement_id} kind=#{spec.kind} stage=abort_failed reason=#{inspect(abort_err)}"
            )

            {:error, abort_err}
        end

      {:world_exit, reason} ->
        # World 调用结果未知：资金留在 Escrow，等 Reconciler 用 cancel_trade_receipt 裁决。
        Logger.warning(
          "economy_settlement settlement_id=#{spec.settlement_id} kind=#{spec.kind} stage=world_unknown reason=#{inspect(reason)}"
        )

        {:error, :settlement_pending}
    end
  end

  defp normalize_request(request) do
    sid = Map.get(request, :settlement_id)
    kind = Map.get(request, :kind)
    scene_id = Map.get(request, :scene_id)
    payer_cid = Map.get(request, :payer_cid)
    payee_cid = Map.get(request, :payee_cid)
    gross = Map.get(request, :gross_currency, 0)
    tax_bps = Map.get(request, :tax_bps, 0)
    transfers = Map.get(request, :transfers, [])
    expires_in_ms = Map.get(request, :expires_in_ms, @default_expires_ms)
    meta = Map.get(request, :meta, %{})
    world_ref = Map.get(request, :world_ref)

    with true <- is_binary(sid) and byte_size(sid) > 0,
         true <- is_binary(kind) and byte_size(kind) > 0,
         true <- is_integer(scene_id) and scene_id > 0,
         true <- is_integer(expires_in_ms) and expires_in_ms > 0,
         true <- is_map(meta),
         {:ok, %{fee: tax_currency}} <- Contract.fee_and_net(gross, tax_bps),
         :ok <- Contract.validate_transfers(transfers) do
      {:ok,
       %{
         settlement_id: sid,
         kind: kind,
         scene_id: scene_id,
         payer_cid: payer_cid,
         payee_cid: payee_cid,
         gross_currency: gross,
         tax_currency: tax_currency,
         transfers: transfers,
         expires_in_ms: expires_in_ms,
         meta: meta,
         world_ref: world_ref
       }}
    else
      false -> {:error, :invalid_settlement}
      {:error, _} = err -> err
    end
  end

  defp resolve_world(%{world_ref: world_ref}) when not is_nil(world_ref), do: {:ok, world_ref}

  defp resolve_world(%{scene_id: scene_id}) do
    case WorldServer.Movement.route(scene_id) do
      {:ok, %{world_ref: world_ref}} -> {:ok, world_ref}
      {:error, reason} -> {:error, reason}
    end
  end

  defp decode_abort_reason("price_changed"), do: :price_changed
  defp decode_abort_reason("already_licensed"), do: :already_licensed
  defp decode_abort_reason("insufficient_material"), do: :insufficient_material
  defp decode_abort_reason("settlement_cancelled"), do: :settlement_cancelled
  defp decode_abort_reason("timeout_reconciled"), do: :timeout_reconciled
  defp decode_abort_reason("unknown_resource"), do: :unknown_resource
  defp decode_abort_reason(_), do: :settlement_aborted

  defp log_stage(spec, stage, world_seq, reason) do
    Logger.info(
      "economy_settlement settlement_id=#{spec.settlement_id} kind=#{spec.kind} stage=#{stage} world_seq=#{inspect(world_seq)} reason=#{inspect(reason)}"
    )
  end
end
