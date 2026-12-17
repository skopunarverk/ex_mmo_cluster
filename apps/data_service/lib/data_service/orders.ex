defmodule DataService.Orders do
  @moduledoc """
  全局系统功能（Sov-2）：非排他公共/行业行会（首推冒险者公会，可扩展工匠/法师/商盟等）持久真值。

  设计边界（`docs/10-active/cross-cutting/2026-12-14-nation-sovereignty-and-guild-structure-design.md` §4.3）：
  - 与 `DataService.Orgs` 政治主链（`characters.guild_id / nation_id`）完全正交：角色可同时注册多个 `order`，
    绝不修改政治国籍与公会，也不进入 `MmoContracts.Relation` 敌我主链；
  - 声望真值唯一归 `DataService.Reputation`，本模块只维护职阶 `rank` 与徽章状态 `status`（`active | suspended`），
    并在声望跌破敌对阈值或恢复时自动同步吊销/复权状态。
  """
  use MmoContracts.StateClassed, class: :durable_authoritative

  import Ecto.Query, only: [from: 2]
  require Logger

  alias DataService.{Repo, Reputation}
  alias DataService.Schema.{Character, Org, OrderMembership}
  alias MmoContracts.OrderRanks

  @adventurer_guild_name "冒险者公会"

  @doc "幂等确保指定公共/行业行会（`orgs.kind = \"order\"`）存在。"
  @spec ensure_order(String.t()) :: {:ok, Org.t()} | {:error, term()}
  def ensure_order(name) when is_binary(name) and byte_size(name) > 0 do
    case Repo.get_by(Org, name: name) do
      %Org{kind: "order"} = org -> {:ok, org}
      %Org{} -> {:error, :org_kind_conflict}
      nil -> %Org{} |> Org.changeset(%{kind: "order", name: name}) |> Repo.insert()
    end
  end

  @doc "幂等确保跨国中立的「冒险者公会」存在。"
  @spec ensure_adventurer_guild() :: {:ok, Org.t()} | {:error, term()}
  def ensure_adventurer_guild, do: ensure_order(@adventurer_guild_name)

  @doc "在公共/行业行会注册成为见习成员（幂等；不触碰角色政治主链）。"
  @spec register(pos_integer(), pos_integer()) :: {:ok, map()} | {:error, term()}
  def register(cid, order_org_id)
      when is_integer(cid) and cid > 0 and is_integer(order_org_id) and order_org_id > 0 do
    with %Character{} <- Repo.get(Character, cid) || {:error, :character_not_found},
         %Org{kind: "order"} = org <- Repo.get(Org, order_org_id) || {:error, :order_not_found} do
      score = Reputation.score(cid, order_org_id)

      initial_status =
        if OrderRanks.suspended_by_reputation?(score), do: "suspended", else: "active"

      case Repo.get_by(OrderMembership, character_id: cid, order_org_id: order_org_id) do
        %OrderMembership{} = existing ->
          {:ok, format_membership(existing, org.name, score)}

        nil ->
          now = DateTime.utc_now()

          case %OrderMembership{}
               |> OrderMembership.changeset(%{
                 character_id: cid,
                 order_org_id: order_org_id,
                 rank: 1,
                 status: initial_status,
                 joined_at: now
               })
               |> Repo.insert() do
            {:ok, m} ->
              Logger.info(
                "order_membership_changed cid=#{cid} order_id=#{order_org_id} name=#{org.name} action=register rank=#{m.rank} status=#{m.status}"
              )

              {:ok, format_membership(m, org.name, score)}

            {:error, changeset} ->
              {:error, changeset}
          end
      end
    end
  end

  @doc "只读查询角色在指定公共行会的成员快照（结合实时声望与下一阶资格）；未注册返回 nil。"
  @spec membership(pos_integer(), pos_integer()) :: map() | nil
  def membership(cid, order_org_id)
      when is_integer(cid) and cid > 0 and is_integer(order_org_id) and order_org_id > 0 do
    case Repo.one(
           from(m in OrderMembership,
             join: o in Org,
             on: o.id == m.order_org_id,
             where: m.character_id == ^cid and m.order_org_id == ^order_org_id,
             select: {m, o.name}
           )
         ) do
      nil -> nil
      {m, name} -> format_membership(m, name, Reputation.score(cid, order_org_id))
    end
  end

  @doc "列出角色已注册的全部公共/行业行会及实时职阶/声望。"
  @spec list_memberships(pos_integer()) :: [map()]
  def list_memberships(cid) when is_integer(cid) and cid > 0 do
    Repo.all(
      from(m in OrderMembership,
        join: o in Org,
        on: o.id == m.order_org_id,
        where: m.character_id == ^cid,
        order_by: [asc: m.order_org_id],
        select: {m, o.name}
      )
    )
    |> Enum.map(fn {m, name} ->
      format_membership(m, name, Reputation.score(cid, m.order_org_id))
    end)
  end

  @doc """
  按当前声望门槛将行会成员晋升一级（1..6）：
  - 吊销态（`suspended`）显式返回 `{:error, :order_membership_suspended}`；
  - 已达最高阶返回 `{:error, :max_rank_reached}`；
  - 声望未达下一阶门槛返回 `{:error, :insufficient_reputation}`。
  """
  @spec promote(pos_integer(), pos_integer()) :: {:ok, map()} | {:error, term()}
  def promote(cid, order_org_id)
      when is_integer(cid) and cid > 0 and is_integer(order_org_id) and order_org_id > 0 do
    Repo.transaction(fn ->
      case Repo.one(
             from(m in OrderMembership,
               join: o in Org,
               on: o.id == m.order_org_id,
               where: m.character_id == ^cid and m.order_org_id == ^order_org_id,
               lock: "FOR UPDATE OF o0",
               select: {m, o.name}
             )
           ) do
        nil ->
          Repo.rollback(:order_membership_not_found)

        {%OrderMembership{status: "suspended"}, _name} ->
          Repo.rollback(:order_membership_suspended)

        {%OrderMembership{} = m, name} ->
          score = Reputation.score(cid, order_org_id)

          cond do
            OrderRanks.suspended_by_reputation?(score) ->
              {:ok, _} = m |> OrderMembership.changeset(%{status: "suspended"}) |> Repo.update()
              Repo.rollback(:order_membership_suspended)

            OrderRanks.next_rank(m.rank) == :max_rank ->
              Repo.rollback(:max_rank_reached)

            not OrderRanks.can_promote?(m.rank, score) ->
              Repo.rollback(:insufficient_reputation)

            true ->
              next_rank = m.rank + 1
              now = DateTime.utc_now()

              {:ok, updated} =
                m
                |> OrderMembership.changeset(%{rank: next_rank, promoted_at: now})
                |> Repo.update()

              Logger.info(
                "order_rank_changed cid=#{cid} order_id=#{order_org_id} prev_rank=#{m.rank} new_rank=#{next_rank} reputation=#{score}"
              )

              format_membership(updated, name, score)
          end
      end
    end)
  end

  @doc """
  记录一笔公共行会声望流水（复用 `DataService.Reputation` 幂等账本），
  并在同一事务语义下自动同步成员徽章状态（跌破敌对阈值 → `suspended`，恢复非敌对 → `active`）。
  """
  @spec record_reputation(
          String.t(),
          pos_integer(),
          pos_integer(),
          integer(),
          String.t(),
          map()
        ) :: {:ok, map()} | {:error, term()}
  def record_reputation(idempotency_key, cid, order_org_id, delta, reason, meta \\ %{}) do
    Repo.transaction(fn ->
      case Repo.get(Org, order_org_id) do
        %Org{kind: "order"} -> :ok
        nil -> Repo.rollback(:order_not_found)
        _ -> Repo.rollback(:org_kind_conflict)
      end

      # 和委托结算保持相同锁序，避免吊销与发奖并发覆盖。
      Repo.one(
        from(m in OrderMembership,
          where: m.character_id == ^cid and m.order_org_id == ^order_org_id,
          lock: "FOR UPDATE"
        )
      )

      record_reputation_in_tx(idempotency_key, cid, order_org_id, delta, reason, meta)
    end)
  end

  @doc "在已锁定成员的交付事务内同步声望流水与徽章状态。"
  def record_reputation_in_tx(key, cid, order_id, delta, reason, meta) do
    rep = Reputation.adjust_in_tx(key, cid, order_id, delta, reason, meta)
    Map.put(rep, :status, sync_status_for_score(cid, order_id, rep.score))
  end

  defp sync_status_for_score(cid, order_org_id, score) do
    desired = if OrderRanks.suspended_by_reputation?(score), do: "suspended", else: "active"

    case Repo.get_by(OrderMembership, character_id: cid, order_org_id: order_org_id) do
      nil ->
        nil

      %OrderMembership{status: ^desired} ->
        desired

      %OrderMembership{status: prev} = m ->
        {:ok, _} = m |> OrderMembership.changeset(%{status: desired}) |> Repo.update()

        Logger.info(
          "order_membership_changed cid=#{cid} order_id=#{order_org_id} action=status_sync prev_status=#{prev} new_status=#{desired} reputation=#{score}"
        )

        desired
    end
  end

  defp format_membership(%OrderMembership{} = m, order_name, score) do
    {:ok, info} = OrderRanks.rank_info(m.rank)

    %{
      cid: m.character_id,
      order_id: m.order_org_id,
      order_name: order_name,
      rank: m.rank,
      rank_key: info.key,
      rank_label: info.label,
      status: m.status,
      reputation: score,
      can_promote: m.status == "active" and OrderRanks.can_promote?(m.rank, score),
      joined_at: m.joined_at,
      promoted_at: m.promoted_at
    }
  end
end
