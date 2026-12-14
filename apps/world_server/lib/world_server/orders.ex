defmodule WorldServer.Orders do
  @moduledoc """
  全局系统功能（Sov-2）：公共/行业行会（首推冒险者公会）的跨服业务编排层。

  职责与边界：
  - 编排冒险者公会成员注册、职阶晋升与中立分会飞地落盘（`VoxelRegion.World.author_regions/2` 写 `{:order, order_id}`）；
  - 编排冒险者委托结算：在复式账本 `DataService.Economy` 中以单笔原子零和分录发放赏金与扣除服务费回收口，
    并按幂等键给交付者及其小队成员（`party_cids`）记入 `DataService.Orders.record_reputation/6` 声望流水。
  """
  require Logger

  alias DataService.{Economy, Orders}
  alias MmoContracts.Economy, as: EconomyContract
  alias VoxelRegion.World

  @doc "注册加入指定公共/行业行会（非排他，不影响政治主链）。"
  @spec register_member(pos_integer(), pos_integer()) :: {:ok, map()} | {:error, term()}
  def register_member(cid, order_org_id), do: Orders.register(cid, order_org_id)

  @doc "为行会成员办理职阶晋升。"
  @spec promote_member(pos_integer(), pos_integer()) :: {:ok, map()} | {:error, term()}
  def promote_member(cid, order_org_id), do: Orders.promote(cid, order_org_id)

  @doc """
  在指定体素世界落盘公共行会的中立分会飞地保护区（`holder: {:order, order_org_id}`）。
  分会内对角色主体只读且遵守中立停火契约（`VoxelRegion.Protection.enclave_truce?/3`）。
  """
  @spec bootstrap_enclave(
          GenServer.server(),
          pos_integer(),
          {{integer(), integer()}, {integer(), integer()}}
        ) :: {:ok, non_neg_integer()} | {:error, term()}
  def bootstrap_enclave(world_ref, order_org_id, {min_xz, max_xz})
      when is_integer(order_org_id) and order_org_id > 0 do
    World.author_regions(world_ref, [
      %{holder: {:order, order_org_id}, min: min_xz, max: max_xz}
    ])
  end

  @doc """
  幂等结算一笔冒险者公会委托：
  - `commission_key`：全局唯一委托结算幂等键（重放零双发、零重复记声望）；
  - `order_org_id`：行会 ID（赏金从 `{:org, order_org_id}` 悬赏池划拨）；
  - `spec`：
    - `completer_cid`：交付领取赏金的主角色 ID（须为该行会 `active` 成员）；
    - `party_cids`（可选）：协同完成的小队成员 ID 列表，共享声望奖励（未注册该行会或已吊销者跳过）；
    - `reward_currency`：委托标称赏金（整数 >= 0）；
    - `fee_bps`（可选，默认 500 = 5%）：服务费回收口基点，划入 `{:system, :sink}`；
    - `reputation_gain`：完成委托获得的声望分（整数 >= 0）。
  """
  @spec settle_commission(String.t(), pos_integer(), map()) :: {:ok, map()} | {:error, term()}
  def settle_commission(commission_key, order_org_id, spec)
      when is_binary(commission_key) and byte_size(commission_key) > 0 and
             is_integer(order_org_id) and order_org_id > 0 and is_map(spec) do
    completer_cid = Map.fetch!(spec, :completer_cid)
    reward = Map.get(spec, :reward_currency, 0)
    fee_bps = Map.get(spec, :fee_bps, 500)
    rep_gain = Map.get(spec, :reputation_gain, 0)

    party_cids =
      spec
      |> Map.get(:party_cids, [completer_cid])
      |> List.wrap()
      |> then(&[completer_cid | &1])
      |> Enum.filter(&(is_integer(&1) and &1 > 0))
      |> Enum.uniq()

    with :ok <- verify_active_member(completer_cid, order_org_id),
         {:ok, %{fee: service_fee, net: payout, replayed: replayed}} <-
           settle_bounty(commission_key, order_org_id, completer_cid, reward, fee_bps) do
      rep_results =
        if is_integer(rep_gain) and rep_gain > 0 do
          for cid <- party_cids,
              match?(%{status: "active"}, Orders.membership(cid, order_org_id)),
              into: %{} do
            key = "#{commission_key}:rep:#{cid}"

            {:ok, rep} =
              Orders.record_reputation(
                key,
                cid,
                order_org_id,
                rep_gain,
                "order_commission_completed",
                %{commission_key: commission_key}
              )

            {cid, rep}
          end
        else
          %{}
        end

      Logger.info(
        "order_commission_settled key=#{commission_key} order_id=#{order_org_id} completer=#{completer_cid} payout=#{payout} fee=#{service_fee} rep_members=#{inspect(Map.keys(rep_results), charlists: :as_lists)} replayed=#{replayed}"
      )

      {:ok,
       %{
         commission_key: commission_key,
         order_id: order_org_id,
         completer_cid: completer_cid,
         payout: payout,
         service_fee: service_fee,
         replayed: replayed,
         reputation: rep_results
       }}
    end
  end

  defp verify_active_member(cid, order_org_id) do
    case Orders.membership(cid, order_org_id) do
      nil -> {:error, :order_membership_not_found}
      %{status: "suspended"} -> {:error, :order_membership_suspended}
      %{status: "active"} -> :ok
    end
  end

  defp settle_bounty(_key, _order_id, _cid, 0, _fee_bps),
    do: {:ok, %{fee: 0, net: 0, replayed: false}}

  defp settle_bounty(commission_key, order_org_id, completer_cid, reward, fee_bps)
       when is_integer(reward) and reward > 0 do
    with {:ok, %{fee: fee, net: payout}} <- EconomyContract.fee_and_net(reward, fee_bps) do
      entries =
        [{{:org, order_org_id}, -reward}] ++
          if(payout > 0, do: [{{:character, completer_cid}, payout}], else: []) ++
          if(fee > 0, do: [{{:system, :sink}, fee}], else: [])

      case Economy.post(
             "#{commission_key}:bounty",
             "order_commission_payout",
             entries,
             %{
               commission_key: commission_key,
               order_id: order_org_id,
               completer_cid: completer_cid
             }
           ) do
        {:ok, tx} -> {:ok, %{fee: fee, net: payout, replayed: tx.replayed}}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp settle_bounty(_key, _order_id, _cid, _reward, _fee_bps), do: {:error, :invalid_amount}
end
