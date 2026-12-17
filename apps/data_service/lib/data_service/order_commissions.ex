defmodule DataService.OrderCommissions do
  @moduledoc "委托进度与回执的持久真值。进度行锁串行化同一角色在同一行会的同一委托交付。"
  use MmoContracts.StateClassed, class: :durable_authoritative
  alias DataService.{Economy, Orders, Repo}
  alias MmoContracts.Economy, as: Rules

  @doc "直接读取角色在本行会的委托状态，数据库失败向调用方传播。"
  def list_progress(cid, org) do
    Repo.query!(
      "SELECT commission_key,status FROM order_commission_progress WHERE character_id=$1 AND order_org_id=$2 AND scope='board'",
      [cid, org]
    ).rows
    |> Map.new(fn [key, status] -> {key, status} end)
  end

  @doc "幂等接取，不覆盖原接取时间或已完成记录。"
  def accept(cid, org, key, min_rank \\ 1) do
    Repo.transaction(fn ->
      prefix = settlement_key(:board, cid, org, key)
      insert_accepted(cid, org, key, prefix, :board)

      case lock_progress(cid, org, key, prefix) do
        ["completed" | _] ->
          Repo.rollback(:commission_already_completed)

        ["accepted" | _] ->
          lock_members(cid, org, [], min_rank)
          :accepted
      end
    end)
  end

  defp settlement_key(:direct, _, _, key), do: "direct:#{key}"
  defp settlement_key(:board, cid, org, key), do: "board:#{org}:cid:#{cid}:#{key}"

  defp insert_accepted(cid, org, key, prefix, scope) do
    Repo.query!(
      """
      INSERT INTO order_commission_progress(character_id,order_org_id,commission_key,settlement_key,scope,accepted_at)
      VALUES ($1,$2,$3,$4,$5,now()) ON CONFLICT DO NOTHING
      """,
      [cid, org, key, prefix, Atom.to_string(scope)]
    )
  end

  defp lock_progress(cid, org, key, prefix) do
    case Repo.query!(
           """
           SELECT character_id,order_org_id,commission_key,status,payout,service_fee,reputation_gain
           FROM order_commission_progress WHERE settlement_key=$1 FOR UPDATE
           """,
           [prefix]
         ).rows do
      [[^cid, ^org, ^key | row]] -> row
      [] -> Repo.rollback(:commission_not_accepted)
      _ -> Repo.rollback(:commission_identity_conflict)
    end
  end

  defp lock_members(cid, org, party, min_rank) do
    members =
      Repo.query!(
        """
        SELECT character_id,status,rank FROM order_memberships
        WHERE order_org_id=$1 AND character_id=ANY($2::bigint[])
        ORDER BY character_id FOR UPDATE
        """,
        [org, [cid | party]]
      ).rows

    case Enum.find(members, fn [id, _, _] -> id == cid end) do
      nil -> Repo.rollback(:order_membership_not_found)
      [_, "suspended", _] -> Repo.rollback(:order_membership_suspended)
      [_, "active", rank] -> if rank < min_rank, do: Repo.rollback(:rank_too_low)
    end

    members
  end

  @doc "内部直接结算可在同一事务建立进度；委托板交付必须已有接取记录。"
  def complete(cid, org, key, party, reward, opts) do
    Repo.transaction(fn ->
      complete_in_tx(cid, org, key, party, reward, opts)
    end)
  end

  @doc "在调用方事务中一并提交赏金、服务费、队员声望和完成回执。"
  def complete_in_tx(cid, org, key, party, reward, opts) do
    true = Repo.in_transaction?()

    scope = Keyword.fetch!(opts, :scope)
    settlement = settlement_key(scope, cid, org, key)
    if scope == :direct, do: insert_accepted(cid, org, key, settlement, scope)

    case lock_progress(cid, org, key, settlement) do
      ["completed", net, fee, gain] ->
        %{payout: net, service_fee: fee, reputation_gain: gain, replayed: true, reputation: %{}}

      ["accepted" | _] ->
        members = lock_members(cid, org, party, opts[:min_rank])
        gain = opts[:reputation_gain]
        unless gain in 0..2_147_483_647, do: Repo.rollback(:invalid_reputation_entry)
        unless reward in 0..9_223_372_036_854_775_807, do: Repo.rollback(:invalid_amount)
        prefix = if scope == :board, do: "#{key}:cid:#{cid}", else: key

        meta = %{
          scope: Atom.to_string(scope),
          commission_key: prefix,
          order_id: org,
          completer_cid: cid
        }

        meta = if scope == :board, do: Map.put(meta, :board_commission_key, key), else: meta

        with {:ok, %{net: net, fee: fee}} <- Rules.fee_and_net(reward, opts[:fee_bps]),
             :ok <- pay(prefix, meta, reward, net, fee) do
          reps =
            for [member, "active", _] <- members, gain > 0, into: %{} do
              rep =
                Orders.record_reputation_in_tx(
                  "#{prefix}:rep:#{member}",
                  member,
                  org,
                  gain,
                  "order_commission_completed",
                  meta
                )

              if rep.replayed, do: Repo.rollback(:commission_ledger_conflict)

              case MmoContracts.Services.check_reputation(rep.score) do
                :ok -> :ok
                {:error, reason} -> Repo.rollback(reason)
              end

              {member, rep}
            end

          Repo.query!(
            """
            UPDATE order_commission_progress SET status='completed', payout=$2, service_fee=$3,
              reputation_gain=$4, completed_at=now()
            WHERE settlement_key=$1
            """,
            [settlement, net, fee, gain]
          )

          %{
            payout: net,
            service_fee: fee,
            reputation_gain: gain,
            replayed: false,
            reputation: reps
          }
        else
          {:error, reason} -> Repo.rollback(reason)
        end
    end
  end

  defp pay(_, _, 0, _, _), do: :ok

  defp pay(prefix, meta, reward, net, fee) do
    entries = [
      {{:org, meta.order_id}, -reward},
      {{:character, meta.completer_cid}, net},
      {{:system, :sink}, fee}
    ]

    with {:ok, normalized} <- Rules.validate_entries(Enum.reject(entries, &(elem(&1, 1) == 0))),
         {:ok, tx} <-
           Economy.post_in_tx(prefix <> ":bounty", "order_commission_payout", normalized, meta) do
      if tx.replayed, do: {:error, :commission_ledger_conflict}, else: :ok
    end
  end
end
