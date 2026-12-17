defmodule DataService.Repo.Migrations.CreateOrderCommissionProgress do
  use Ecto.Migration

  def change do
    # 板单在不同行会可有相同的账本键；其他领域以及直接结算保留全局身份。
    for {table, kind, org} <- [
          {:economy_transactions, "kind='order_commission_payout'",
           "(meta->>'order_id')::bigint"},
          {:reputation_entries, "reason='order_commission_completed'", "org_id"}
        ] do
      execute(
        "ALTER TABLE #{table} ADD COLUMN board_org_id bigint GENERATED ALWAYS AS (CASE WHEN #{kind} AND meta->>'scope'='board' THEN #{org} ELSE 0 END) STORED NOT NULL",
        "ALTER TABLE #{table} DROP COLUMN board_org_id"
      )

      drop(unique_index(table, [:idempotency_key]))
      create(unique_index(table, [:idempotency_key, :board_org_id]))
    end

    create table(:order_commission_progress, primary_key: false) do
      add(:scope, :text, primary_key: true)
      add(:character_id, references(:characters, on_delete: :delete_all), primary_key: true)
      add(:order_org_id, references(:orgs, on_delete: :delete_all), primary_key: true)
      add(:commission_key, :text, primary_key: true)
      add(:settlement_key, :text, null: false)
      add(:status, :text, null: false, default: "accepted")
      add(:payout, :bigint, null: false, default: 0)
      add(:service_fee, :bigint, null: false, default: 0)
      add(:reputation_gain, :integer, null: false, default: 0)
      add(:accepted_at, :utc_datetime_usec, null: false)
      add(:completed_at, :utc_datetime_usec)
    end

    create(
      constraint(:order_commission_progress, :valid_commission_progress,
        check:
          "(status = 'accepted' AND completed_at IS NULL) OR (status = 'completed' AND completed_at IS NOT NULL)"
      )
    )

    create(
      constraint(:order_commission_progress, :valid_order_scope,
        check: "scope IN ('board','direct')"
      )
    )

    create(unique_index(:order_commission_progress, [:settlement_key]))
    execute(fn -> backfill!(repo()) end, fn -> :ok end)
  end

  @doc "仅用于本次升级。在迁移事务内按旧幂等键核对赏金分录和声望，拒绝无法证明完整的历史结算。"
  def backfill!(repo) do
    # 升级期间阻止旧进程继续写入半笔结算。旧接口允许零声望，但账本无法区分未发与免发，须人工核对。
    repo.query!(
      "LOCK TABLE economy_transactions, economy_entries, reputation_entries IN SHARE MODE",
      []
    )

    sql = """
    SELECT t.id, t.idempotency_key, t.meta, t.inserted_at,
           jsonb_agg(jsonb_build_array(a.kind,a.owner_id,e.delta)) AS entries
      FROM economy_transactions t
      LEFT JOIN economy_entries e ON e.transaction_id=t.id
      LEFT JOIN economy_accounts a ON a.id=e.account_id
     WHERE t.kind='order_commission_payout'
     GROUP BY t.id,t.idempotency_key,t.meta,t.inserted_at ORDER BY t.id
    """

    Ecto.Adapters.SQL.stream(repo, sql, [], max_rows: 500)
    |> Enum.each(fn batch -> Enum.each(batch.rows, &restore!(repo, &1)) end)

    # 旧版零赏金或孤立声望没有足够的交付者身份，不能擅自归属。
    case repo.query!(
           """
           SELECT r.id FROM reputation_entries r
             LEFT JOIN order_commission_progress p ON p.order_org_id=r.org_id
               AND p.settlement_key=CASE WHEN r.meta->>'scope'='board'
                 THEN 'board:' || r.org_id || ':cid:' || (r.meta->>'completer_cid') || ':' || (r.meta->>'board_commission_key')
                 ELSE 'direct:' || (r.meta->>'commission_key') END
            WHERE r.reason='order_commission_completed' AND
              (p.settlement_key IS NULL OR r.org_id<>p.order_org_id OR r.delta<>p.reputation_gain OR
               r.idempotency_key<>(r.meta->>'commission_key') || ':rep:' || r.character_id::text)
            LIMIT 1
           """,
           []
         ).rows do
      [] -> :ok
      [[id]] -> raise "commission_backfill_invalid_reputation entry=#{id}"
    end
  end

  defp restore!(repo, [tx, bounty, meta, at, entries]) do
    with %{"commission_key" => prefix, "order_id" => org, "completer_cid" => cid}
         when is_binary(prefix) and prefix != "" and is_integer(org) and org > 0 and
                is_integer(cid) and cid > 0 <- meta,
         true <- bounty == prefix <> ":bounty",
         {scope, key, settlement} = identity!(tx, meta, prefix, org, cid),
         [[gain]] when gain in 1..2_147_483_647 <-
           repo.query!(
             """
             SELECT delta FROM reputation_entries WHERE idempotency_key=$1 AND character_id=$2
               AND org_id=$3 AND reason='order_commission_completed' AND meta->>'commission_key'=$4
               AND coalesce(meta->>'scope','direct')=$5
             """,
             ["#{prefix}:rep:#{cid}", cid, org, prefix, scope]
           ).rows do
      ledger = Map.new(entries, fn [kind, id, delta] -> {{kind, id}, delta} end)
      payout = Map.get(ledger, {"character", to_string(cid)}, 0)
      fee = Map.get(ledger, {"system", "sink"}, 0)
      debit = ledger[{"org", to_string(org)}]

      unless key != "" and payout >= 0 and fee >= 0 and payout + fee > 0 and
               debit == -(payout + fee) and
               length(entries) == 1 + Enum.count([payout, fee], &(&1 > 0)) do
        raise "commission_backfill_invalid_entries tx=#{tx}"
      end

      repo.query!(
        """
        INSERT INTO order_commission_progress
          (character_id,order_org_id,commission_key,settlement_key,scope,status,payout,service_fee,reputation_gain,accepted_at,completed_at)
        VALUES ($1,$2,$3,$4,$5,'completed',$6,$7,$8,$9,$9)
        """,
        [cid, org, key, settlement, scope, payout, fee, gain, at]
      )
    else
      _ -> raise "commission_backfill_incomplete tx=#{tx}"
    end
  end

  defp identity!(tx, meta, prefix, org, cid) do
    case Map.fetch(meta, "scope") do
      :error ->
        if String.ends_with?(prefix, ":cid:#{cid}"),
          do: raise("commission_backfill_ambiguous tx=#{tx} 需人工核对 scope")

        {"direct", prefix, "direct:#{prefix}"}

      {:ok, "direct"} ->
        {"direct", prefix, "direct:#{prefix}"}

      {:ok, "board"} ->
        key = meta["board_commission_key"]

        unless is_binary(key) and key != "" and prefix == "#{key}:cid:#{cid}",
          do: raise("commission_backfill_invalid_board tx=#{tx}")

        {"board", key, "board:#{org}:cid:#{cid}:#{key}"}

      _ ->
        raise "commission_backfill_invalid_scope tx=#{tx}"
    end
  end
end
