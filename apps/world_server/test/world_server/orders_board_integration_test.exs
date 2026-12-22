defmodule WorldServer.OrdersBoardIntegrationTest do
  @moduledoc "真实 PostgreSQL 委托板。每次接取和交付由短命请求进程执行，退出后从新进程重读。"
  use ExUnit.Case, async: false
  alias DataService.{CharacterStore, Economy, Reputation, Repo}
  alias WorldServer.Orders
  @name "独立测试冒险者公会"

  setup_all do
    MmoTest.Database.start!()

    # 已在独立 VM 迁移的库不会再执行迁移脚本，回填用例仍需加载同一份实现。
    unless Code.ensure_loaded?(DataService.Repo.Migrations.CreateOrderCommissionProgress) do
      Code.require_file(
        "repo/migrations/20261214000008_create_order_commission_progress.exs",
        Application.app_dir(:data_service, "priv")
      )
    end

    :ok
  end

  defp action(cid, op, key \\ "") do
    Task.async(fn -> Orders.execute_action(cid, @name, op, key) end) |> Task.await()
  end

  test "委托持久化、余额不足回滚、零和重放、零赏金和单人晋升铜阶" do
    {:ok, order} = DataService.Orders.ensure_order(@name)
    {:ok, %{id: cid}} = CharacterStore.ensure_npc("委托板测试员")
    assert {:ok, %{rank: 1}} = action(cid, :register)
    [first, second, third, fourth] = Orders.commissions()
    key = first.commission_key
    assert {:error, :party_unavailable} = action(cid, :turn_in_commission, key)
    start_supervised!({WorldServer.Party, name: WorldServer.Party, persist: false})
    assert {:error, :commission_not_accepted} = action(cid, :turn_in_commission, key)

    {:ok, _} =
      DataService.Orders.record_reputation("board:suspend", cid, order.id, -2500, "suspension")

    assert {:error, :order_membership_suspended} = action(cid, :accept_commission, key)
    assert %{} == DataService.OrderCommissions.list_progress(cid, order.id)

    {:ok, _} =
      DataService.Orders.record_reputation("board:restore", cid, order.id, 2500, "restoration")

    assert {:ok, _} = action(cid, :accept_commission, key)
    assert {:ok, _} = action(cid, :accept_commission, key)

    assert {:ok, %{commissions: [%{accepted: true, ready_to_turn_in: true} | _]}} =
             Orders.query_board(cid, @name)

    assert {:error, :insufficient_funds} = action(cid, :turn_in_commission, key)
    assert Reputation.score(cid, order.id) == 0
    assert {:ok, %{commissions: [%{accepted: true} | _]}} = Orders.query_board(cid, @name)

    {:ok, _} = Economy.grant("board:pool", {:org, order.id}, 1000, %{})
    sink = Economy.balance({:system, :sink})

    parent = self()

    tasks =
      for _ <- 1..2 do
        Task.async(fn ->
          send(parent, {:ready, self()})

          receive do
            :go -> Orders.execute_action(cid, @name, :turn_in_commission, key)
          after
            5000 -> flunk("未收到并发起跑信号")
          end
        end)
      end

    for %{pid: pid} <- tasks, do: assert_receive({:ready, ^pid})
    Enum.each(tasks, &send(&1.pid, :go))
    results = Task.await_many(tasks)

    assert Enum.sort(
             for {:ok, %{payout: 114, balance: 114, reputation: 120, replayed: r}} <- results,
                 do: r
           ) == [false, true]

    prefix = "#{key}:cid:#{cid}"

    assert [[1]] =
             Repo.query!("SELECT count(*) FROM economy_transactions WHERE idempotency_key=$1", [
               prefix <> ":bounty"
             ]).rows

    assert [[1]] =
             Repo.query!("SELECT count(*) FROM reputation_entries WHERE idempotency_key=$1", [
               prefix <> ":rep:#{cid}"
             ]).rows

    assert Economy.balance({:system, :sink}) == sink + 6
    assert {:error, :commission_already_completed} = action(cid, :accept_commission, key)
    assert {:error, :rank_too_low} = action(cid, :accept_commission, third.commission_key)
    assert {:ok, _} = action(cid, :accept_commission, second.commission_key)
    assert {:ok, %{reputation: 280}} = action(cid, :turn_in_commission, second.commission_key)
    assert {:ok, %{rank: 2}} = action(cid, :promote)
    assert {:ok, _} = action(cid, :accept_commission, third.commission_key)
    assert {:ok, %{reputation: 620}} = action(cid, :turn_in_commission, third.commission_key)
    assert {:ok, %{rank: 3}} = action(cid, :promote)
    assert {:ok, _} = action(cid, :accept_commission, fourth.commission_key)
    old = Application.fetch_env(:world_server, :order_commissions)

    on_exit(fn ->
      case old do
        :error -> Application.delete_env(:world_server, :order_commissions)
        {:ok, v} -> Application.put_env(:world_server, :order_commissions, v)
      end
    end)

    Application.put_env(
      :world_server,
      :order_commissions,
      for(i <- 1..33, do: %{first | commission_key: Integer.to_string(i)})
    )

    assert {:error, :invalid_commissions} = Orders.query_board(cid, @name)

    Application.put_env(:world_server, :order_commissions, [
      %{first | title: String.duplicate("委", 22)}
    ])

    assert {:error, :invalid_commissions} = Orders.commissions()

    Application.put_env(:world_server, :order_commissions, [
      %{first | commission_key: "zero", gross_bounty: 0}
    ])

    assert {:ok, _} = action(cid, :accept_commission, "zero")
    assert {:ok, %{payout: 0, reputation: 740}} = action(cid, :turn_in_commission, "zero")
    assert {:ok, %{commissions: []}} = Orders.query_board(cid, @name)
    assert {:error, :commission_already_completed} = action(cid, :accept_commission, "zero")
    assert %{ok: true, total_balance: 0} = Economy.audit_zero_sum()
  end

  test "旧版全局与板单流水回填后拒绝换人和重复发奖" do
    {:ok, org} = DataService.Orders.ensure_order("旧版悬赏池")
    {:ok, %{id: cid}} = CharacterStore.ensure_npc("旧版领赏人")
    {:ok, %{id: other}} = CharacterStore.ensure_npc("另一领赏人")
    for id <- [cid, other], do: Orders.register_member(id, org.id)
    {:ok, _} = Economy.grant("old:pool", {:org, org.id}, 1000, %{})
    key = "adv_starter_patrol"

    for prefix <- ["legacy", "#{key}:cid:#{cid}"] do
      meta = %{commission_key: prefix, order_id: org.id, completer_cid: cid}

      meta =
        if prefix == "legacy",
          do: meta,
          else: Map.merge(meta, %{scope: "board", board_commission_key: key})

      {:ok, _} =
        Economy.post(
          prefix <> ":bounty",
          "order_commission_payout",
          [{{:org, org.id}, -120}, {{:character, cid}, 114}, {{:system, :sink}, 6}],
          meta
        )

      {:ok, _} =
        DataService.Orders.record_reputation(
          prefix <> ":rep:#{cid}",
          cid,
          org.id,
          120,
          "order_commission_completed",
          meta
        )
    end

    # 仅迁移本测试刚通过旧版公共入口生成的流水，提交后再独立重放。
    assert {:ok, _} = migrate_history(org)
    start_supervised!({WorldServer.Party, name: WorldServer.Party, persist: false})

    assert {:ok, %{replayed: true, payout: 114}} =
             Orders.execute_action(cid, org.name, :turn_in_commission, key)

    spec = %{completer_cid: cid, reward_currency: 120, reputation_gain: 120}

    assert {:ok, %{replayed: true, payout: 114, service_fee: 6, reputation_gain: 120}} =
             Orders.settle_commission("legacy", org.id, spec)

    assert {:error, :commission_identity_conflict} =
             Orders.settle_commission("legacy", org.id, %{spec | completer_cid: other})

    assert {:error, :commission_already_completed} =
             Orders.execute_action(cid, org.name, :accept_commission, key)

    assert Economy.balance({:character, cid}) == 228
    assert Economy.balance({:character, other}) == 0
    assert Reputation.score(cid, org.id) == 240

    assert [[2]] =
             Repo.query!("SELECT count(*) FROM order_commission_progress WHERE order_org_id=$1", [
               org.id
             ]).rows

    assert %{ok: true, total_balance: 0} = Economy.audit_zero_sum()
  end

  test "累计声望溢出导致本次赏金和进度同时回滚" do
    {:ok, org} = DataService.Orders.ensure_order("声望边界")
    {:ok, %{id: cid}} = CharacterStore.ensure_npc("声望边界员")
    {:ok, _} = Orders.register_member(cid, org.id)
    {:ok, _} = Economy.grant("limit:pool", {:org, org.id}, 1000, %{})

    {:ok, _} =
      DataService.Orders.record_reputation("limit:rep", cid, org.id, 2_147_483_647, "limit")

    spec = %{completer_cid: cid, reward_currency: 120, reputation_gain: 1}
    assert {:error, :reputation_out_of_range} = Orders.settle_commission("limit", org.id, spec)
    assert Economy.balance({:character, cid}) == 0
    assert Reputation.score(cid, org.id) == 2_147_483_647
    assert %{} == DataService.OrderCommissions.list_progress(cid, org.id)
  end

  test "旧账缺失声望或元数据必须阻断回填" do
    {:ok, org} = DataService.Orders.ensure_order("不完整旧账")
    {:ok, %{id: cid}} = CharacterStore.ensure_npc("旧账测试员")
    {:ok, _} = Economy.grant("broken:pool", {:org, org.id}, 500, %{})

    for {key, meta} <- [
          {"missing", %{order_id: org.id}},
          {"partial", %{order_id: org.id, commission_key: "partial", completer_cid: cid}}
        ] do
      {:ok, tx} =
        Economy.post(
          key <> ":bounty",
          "order_commission_payout",
          [{{:org, org.id}, -120}, {{:character, cid}, 114}, {{:system, :sink}, 6}],
          meta
        )

      assert_raise RuntimeError, "commission_backfill_incomplete tx=#{tx.tx_id}", fn ->
        migrate_history(org, tx.tx_id)
      end
    end

    assert %{} == DataService.OrderCommissions.list_progress(cid, org.id)
  end

  test "板单按行会独立，直接单与同名板单及同文本账本键互不覆盖" do
    start_supervised!({WorldServer.Party, name: WorldServer.Party, persist: false})
    {:ok, %{id: cid}} = CharacterStore.ensure_npc("跨会会员")
    key = "adv_starter_patrol"
    prefix = "#{key}:cid:#{cid}"

    [a, b] =
      for name <- ["甲分会", "乙分会"] do
        {:ok, org} = DataService.Orders.ensure_order(name)
        {:ok, _} = Economy.grant("pool:" <> name, {:org, org.id}, 1000, %{})
        {:ok, _} = Orders.execute_action(cid, name, :register)
        {:ok, _} = Orders.execute_action(cid, name, :accept_commission, key)

        assert {:ok, %{payout: 114, reputation: 120, replayed: false}} =
                 Orders.execute_action(cid, name, :turn_in_commission, key)

        org.id
      end

    spec = %{completer_cid: cid, reward_currency: 120, reputation_gain: 120}

    for direct <- [key, prefix] do
      assert {:ok, %{payout: 114, replayed: false}} = Orders.settle_commission(direct, a, spec)
    end

    assert Economy.balance({:character, cid}) == 456
    assert Reputation.score(cid, a) == 360
    assert Reputation.score(cid, b) == 120

    assert [[2]] =
             Repo.query!(
               "SELECT count(*) FROM economy_transactions WHERE idempotency_key=$1 AND meta->>'scope'='board' AND meta->>'board_commission_key'=$2",
               [prefix <> ":bounty", key]
             ).rows

    assert [["direct"]] =
             Repo.query!(
               "SELECT meta->>'scope' FROM economy_transactions WHERE idempotency_key=$1 AND meta->>'scope'='direct'",
               [prefix <> ":bounty"]
             ).rows

    assert [[4]] =
             Repo.query!("SELECT count(*) FROM order_commission_progress WHERE character_id=$1", [
               cid
             ]).rows

    {:ok, _} = DataService.Orders.record_reputation("over:replay", cid, a, 2_147_483_647, "limit")

    assert {:error, :reputation_out_of_range} =
             Orders.execute_action(cid, "甲分会", :turn_in_commission, key)

    assert %{ok: true, total_balance: 0} = Economy.audit_zero_sum()
  end

  test "无 scope 的旧后缀不猜归属" do
    {:ok, org} = DataService.Orders.ensure_order("待核对账")
    {:ok, %{id: cid}} = CharacterStore.ensure_npc("待核对员")
    prefix = "legacy:cid:#{cid}"
    {:ok, _} = Economy.grant("ambiguous:pool", {:org, org.id}, 500, %{})
    meta = %{commission_key: prefix, order_id: org.id, completer_cid: cid}

    {:ok, tx} =
      Economy.post(
        prefix <> ":bounty",
        "order_commission_payout",
        [{{:org, org.id}, -100}, {{:character, cid}, 100}],
        meta
      )

    {:ok, _} =
      DataService.Orders.record_reputation(
        prefix <> ":rep:#{cid}",
        cid,
        org.id,
        5,
        "order_commission_completed",
        meta
      )

    assert_raise RuntimeError, ~r/commission_backfill_ambiguous/, fn ->
      migrate_history(org, tx.tx_id)
    end
  end

  test "队伍存在但会话服务不可用时拒绝交付，恢复后可区分离线成员" do
    start_supervised!({WorldServer.Party, name: WorldServer.Party, persist: false})
    {:ok, %{id: cid}} = CharacterStore.ensure_npc("查询队长")
    {:ok, %{id: other}} = CharacterStore.ensure_npc("离线队员")
    {:ok, _} = WorldServer.Party.ensure_party("test-service-party", "测试队伍", cid, [other])
    {:ok, org} = DataService.Orders.ensure_order("队伍分会")
    {:ok, _} = Economy.grant("party:pool", {:org, org.id}, 500, %{})
    for id <- [cid, other], do: Orders.register_member(id, org.id)
    key = "adv_starter_patrol"
    {:ok, _} = Orders.execute_action(cid, org.name, :accept_commission, key)

    assert {:error, :session_unavailable} =
             Orders.execute_action(cid, org.name, :turn_in_commission, key)

    assert Economy.balance({:character, cid}) == 0
    assert %{^key => "accepted"} = DataService.OrderCommissions.list_progress(cid, org.id)
    start_supervised!({WorldServer.Session, name: WorldServer.Session})
    assert {:ok, %{payout: 114}} = Orders.execute_action(cid, org.name, :turn_in_commission, key)
    assert Reputation.score(other, org.id) == 0
  end

  test "越界声望在注册、晋升、接取、交付与查询时均拒绝" do
    {:ok, org} = DataService.Orders.ensure_order("超界分会")
    {:ok, %{id: cid}} = CharacterStore.ensure_npc("超界旅人")
    {:ok, _} = DataService.Orders.record_reputation("oob", cid, org.id, 2_147_483_648, "limit")
    assert {:error, :reputation_out_of_range} = Orders.query_board(cid, org.name)

    for action <- [:register, :promote, :accept_commission, :turn_in_commission] do
      assert {:error, :reputation_out_of_range} =
               Orders.execute_action(cid, org.name, action, "adv_starter_patrol")
    end

    refute DataService.Orders.membership(cid, org.id)
  end

  defp migrate_history(org, tx_id \\ nil) do
    filter = if tx_id, do: "AND id=#{tx_id}", else: ""

    Repo.transaction(fn ->
      Repo.query!(
        "CREATE TEMP VIEW economy_transactions AS SELECT * FROM public.economy_transactions WHERE meta->>'order_id'='#{org.id}' #{filter}",
        []
      )

      Repo.query!(
        "CREATE TEMP VIEW reputation_entries AS SELECT * FROM public.reputation_entries WHERE org_id=#{org.id}",
        []
      )

      apply(DataService.Repo.Migrations.CreateOrderCommissionProgress, :backfill!, [Repo])
      Repo.query!("DROP VIEW pg_temp.economy_transactions, pg_temp.reputation_entries", [])
    end)
  end
end
