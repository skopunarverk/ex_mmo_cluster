defmodule MmoContracts.OrderRanks do
  @moduledoc """
  全局系统功能：公共/行业行会（首推冒险者公会，扩展至工匠/法师/商盟等）职阶体系与晋升门槛纯契约（SSOT）。

  依据：`docs/10-active/cross-cutting/2026-12-14-nation-sovereignty-and-guild-structure-design.md` §4.3。
  声望吊销阈值直接复用 `MmoContracts.Reputation.standing_tier/1`（`:hostile`，即 `<= -2000`），不复制第二套阈值。
  """

  alias MmoContracts.Reputation

  @type rank_info :: %{
          rank: 1..6,
          key: :novice | :iron | :bronze | :silver | :gold | :mythril,
          label: String.t(),
          min_reputation: non_neg_integer()
        }

  @ranks [
    %{rank: 1, key: :novice, label: "见习", min_reputation: 0},
    %{rank: 2, key: :iron, label: "铁阶", min_reputation: 200},
    %{rank: 3, key: :bronze, label: "铜阶", min_reputation: 600},
    %{rank: 4, key: :silver, label: "银阶", min_reputation: 1_500},
    %{rank: 5, key: :gold, label: "金阶", min_reputation: 3_500},
    %{rank: 6, key: :mythril, label: "秘银", min_reputation: 7_000}
  ]

  @by_rank Map.new(@ranks, &{&1.rank, &1})

  @doc "全部 6 个规范职阶定义（按 rank 升序）。"
  @spec ranks() :: [rank_info()]
  def ranks, do: @ranks

  @doc "按职阶编号（1..6）查询职阶信息。"
  @spec rank_info(pos_integer()) :: {:ok, rank_info()} | :error
  def rank_info(rank) when is_integer(rank), do: Map.fetch(@by_rank, rank)
  def rank_info(_), do: :error

  @doc "查询当前职阶的下一阶；已达最高阶（6 秘银）返回 `:max_rank`。"
  @spec next_rank(pos_integer()) :: {:ok, rank_info()} | :max_rank | :error
  def next_rank(6), do: :max_rank

  def next_rank(rank) when is_integer(rank) and rank >= 1 and rank < 6 do
    Map.fetch(@by_rank, rank + 1)
  end

  def next_rank(_), do: :error

  @doc "按声望分计算理论最高可达职阶信息（仅只读参考，实际晋升需经显式晋升流程）。"
  @spec eligible_rank_for_score(integer()) :: rank_info()
  def eligible_rank_for_score(score) when is_integer(score) do
    @ranks
    |> Enum.filter(&(&1.min_reputation <= score))
    |> List.last()
    |> Kernel.||(hd(@ranks))
  end

  @doc "判定当前职阶在给定声望分下是否满足晋升至下一阶的条件（敌对吊销态不可晋升）。"
  @spec can_promote?(pos_integer(), integer()) :: boolean()
  def can_promote?(current_rank, score) when is_integer(current_rank) and is_integer(score) do
    if suspended_by_reputation?(score) do
      false
    else
      case next_rank(current_rank) do
        {:ok, next} -> score >= next.min_reputation
        _ -> false
      end
    end
  end

  @doc "个人声望跌破敌对阈值（复用 `MmoContracts.Reputation.standing_tier/1 == :hostile`）时触发行会徽章吊销。"
  @spec suspended_by_reputation?(integer()) :: boolean()
  def suspended_by_reputation?(score) when is_integer(score) do
    Reputation.standing_tier(score) == :hostile
  end
end
