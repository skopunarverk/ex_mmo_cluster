defmodule WorldServer.Orders do
  @moduledoc """
  全局系统功能（Sov-2）：公共/行业行会（首推冒险者公会）的跨服业务编排层。

  职责与边界：
  - 编排冒险者公会成员注册、职阶晋升与中立分会飞地落盘（`VoxelRegion.World.author_regions/2` 写 `{:order, order_id}`）；
  - 编排冒险者委托结算：在复式账本 `DataService.Economy` 中以单笔原子零和分录发放赏金与扣除服务费回收口，
    并按幂等键给交付者及其小队成员（`party_cids`）记入 `DataService.Orders.record_reputation_in_tx/6` 声望流水。
  """
  require Logger

  alias DataService.{Economy, Orders, Orgs, OrderCommissions, Reputation}
  alias MmoContracts.{OrderRanks, Services}
  alias VoxelRegion.World
  alias WorldServer.ServiceDirectory

  @default_order_name "冒险者公会"

  @report_objectives ["接取后即可向分会回报，无需提交物资或行程记录。"]
  @default_commissions [
    %{
      commission_key: "adv_starter_patrol",
      title: "青岚近郊巡查",
      region_name: "青岚主城近郊",
      issuer_name: "冒险者委托官·林疏",
      description: "熟悉青岚主城广场与近郊矿区地形，确认道路畅通后返回分会报备。",
      min_rank: 1,
      gross_bounty: 120,
      service_fee_bps: 500,
      reputation_reward: 120,
      party_shared_rep: true,
      objectives: @report_objectives
    },
    %{
      commission_key: "adv_copper_survey",
      title: "铜脉勘采回报",
      region_name: "青岚矿带（25–52m）",
      issuer_name: "冒险者委托官·林疏",
      description: "分会征集青岚地下矿带铜矿分布与冶炼线索。",
      min_rank: 1,
      gross_bounty: 260,
      service_fee_bps: 500,
      reputation_reward: 160,
      party_shared_rep: true,
      objectives: @report_objectives
    },
    %{
      commission_key: "adv_deep_vein_expedition",
      title: "深层铁脉侦察",
      region_name: "深层岩省（53–80m）",
      issuer_name: "冒险者委托官·林疏",
      description: "面向铁阶及以上冒险者的深脉侦察，核查铁矿与伴生岩层稳定性。",
      min_rank: 2,
      gross_bounty: 520,
      service_fee_bps: 500,
      reputation_reward: 340,
      party_shared_rep: true,
      objectives: @report_objectives
    },
    %{
      commission_key: "adv_galaxia_escort",
      title: "云海星桥航路确认",
      region_name: "云海浮空主城",
      issuer_name: "冒险者委托官·林疏",
      description: "面向铜阶及以上冒险者，核查主世界与云海浮空主城之间的商路通行条件。",
      min_rank: 3,
      gross_bounty: 900,
      service_fee_bps: 500,
      reputation_reward: 450,
      party_shared_rep: true,
      objectives: @report_objectives
    }
  ]

  @doc "返回当前生效的冒险者公会委托目录（可由配置 `:world_server, :order_commissions` 覆盖）。"
  @spec commissions() :: [map()] | {:error, :invalid_commissions}
  def commissions do
    rows = Application.get_env(:world_server, :order_commissions, @default_commissions)

    if is_list(rows) and length(rows) <= Services.max_commissions() and
         Enum.all?(rows, &valid_config?/1) and Enum.uniq_by(rows, & &1.commission_key) == rows do
      rows
    else
      {:error, :invalid_commissions}
    end
  end

  defp valid_config?(%{objectives: objectives, party_shared_rep: shared} = c)
       when is_list(objectives) and is_boolean(shared) do
    Map.get(c, :gross_bounty) in 0..9_223_372_036_854_775_807 and
      Enum.all?(objectives, &is_binary/1) and
      Services.valid_commission?(Map.put(c, :objectives_text, Enum.join(objectives, "\n")))
  end

  defp valid_config?(_), do: false

  @doc "按同场景存活载体裁决距离，读取持久进度与当前位置的飞地归属。"
  @spec query_board(pos_integer(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def query_board(cid, target_id \\ @default_order_name, opts \\ [])
      when is_integer(cid) and cid > 0 and is_binary(target_id) do
    with {:ok, order} <- resolve_order(target_id),
         :ok <- check_order_proximity(order.name, opts),
         {:ok, in_enclave} <- enclave(order.id, opts),
         rows when is_list(rows) <- commissions() do
      profile = Orgs.profile_by_cid(cid) || %{name: "旅人 #{cid}", nation: nil, guild: nil}
      membership = Orders.membership(cid, order.id)
      rep_score = Reputation.score(cid, order.id)

      suspended? =
        OrderRanks.suspended_by_reputation?(rep_score) or
          match?(%{status: "suspended"}, membership)

      {registered?, rank} =
        case membership do
          %{rank: r} -> {true, r}
          nil -> {false, 0}
        end

      progress = OrderCommissions.list_progress(cid, order.id)

      board_commissions =
        rows
        |> Enum.reject(&(progress[&1.commission_key] == "completed"))
        |> Enum.map(fn c ->
          is_accepted = progress[c.commission_key] == "accepted"

          %{
            commission_key: c.commission_key,
            title: c.title,
            region_name: c.region_name,
            issuer_name: c.issuer_name,
            description: c.description,
            min_rank: c.min_rank,
            gross_bounty: c.gross_bounty,
            service_fee_bps: c.service_fee_bps,
            reputation_reward: c.reputation_reward,
            party_shared_rep: c.party_shared_rep,
            accepted: is_accepted,
            ready_to_turn_in: is_accepted and rank >= c.min_rank and not suspended?,
            objectives_text: Enum.join(c.objectives, "\n")
          }
        end)

      view = %{
        order_id: order.id,
        order_name: order.name,
        character_name: profile.name,
        political_chain: format_political_chain(profile),
        registered: registered?,
        rank: rank,
        reputation: rep_score,
        suspended: suspended?,
        in_enclave: in_enclave,
        enclave_name: Keyword.get(opts, :enclave_name, "#{order.name}分会"),
        commissions: board_commissions
      }

      with :ok <- Services.check_reputation(rep_score) do
        if Services.valid_board_text?(view), do: {:ok, view}, else: {:error, :invalid_board_text}
      end
    end
  end

  @doc """
  执行公共行会委托板动作（Hello 68）：
  - `:register` / `1`：注册见习成员；
  - `:promote` / `2`：按声望门槛晋升下一阶；
  - `:accept_commission` / `3`：接取指定委托（校验已注册、未吊销、职阶达标、未完成）；
  - `:turn_in_commission` / `4`：交付已接取委托，走 `DataService.OrderCommissions.complete/6` 完成零和赏金发放与声望结算。
  """
  @spec execute_action(
          pos_integer(),
          String.t(),
          Services.order_action() | 1..4,
          String.t(),
          keyword()
        ) ::
          {:ok, map()} | {:error, term()}
  def execute_action(cid, target_id, action, commission_key \\ "", opts \\ [])
      when is_integer(cid) and cid > 0 and is_binary(target_id) and is_binary(commission_key) do
    with {:ok, normalized_action} <- normalize_action(action),
         {:ok, order} <- resolve_order(target_id),
         :ok <- check_order_proximity(order.name, opts),
         {:ok, result} <- perform_action(normalized_action, cid, order, commission_key),
         :ok <- Services.check_reputation(result.reputation) do
      {:ok, result}
    end
  end

  defp perform_action(action, cid, order, _) when action in [:register, :promote] do
    result =
      case action do
        :register -> register_member(cid, order.id)
        :promote -> promote_member(cid, order.id)
      end

    with {:ok, m} <- result do
      {:ok,
       %{
         rank: m.rank,
         reputation: m.reputation,
         payout: 0,
         balance: Economy.balance({:character, cid})
       }}
    end
  end

  defp perform_action(action, cid, order, key) do
    with :ok <- Services.check_reputation(Reputation.score(cid, order.id)) do
      case action do
        :accept_commission -> handle_accept_commission(cid, order, key)
        :turn_in_commission -> handle_turn_in_commission(cid, order, key)
      end
    end
  end

  @doc "注册加入指定公共/行业行会（非排他，不影响政治主链）。"
  @spec register_member(pos_integer(), pos_integer()) :: {:ok, map()} | {:error, term()}
  def register_member(cid, order_org_id) do
    with :ok <- Services.check_reputation(Reputation.score(cid, order_org_id)),
         do: Orders.register(cid, order_org_id)
  end

  @doc "为行会成员办理职阶晋升。"
  @spec promote_member(pos_integer(), pos_integer()) :: {:ok, map()} | {:error, term()}
  def promote_member(cid, order_org_id) do
    with :ok <- Services.check_reputation(Reputation.score(cid, order_org_id)),
         do: Orders.promote(cid, order_org_id)
  end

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
    settle(commission_key, order_org_id, spec, :direct)
  end

  defp settle(key, org, spec, scope) do
    cid = spec.completer_cid

    opts = [
      fee_bps: Map.get(spec, :fee_bps, 500),
      reputation_gain: Map.get(spec, :reputation_gain, 0),
      min_rank: Map.get(spec, :min_rank, 1),
      scope: scope
    ]

    with {:ok, res} <-
           OrderCommissions.complete(
             cid,
             org,
             key,
             Map.get(spec, :party_cids, []),
             Map.get(spec, :reward_currency, 0),
             opts
           ) do
      Logger.info(
        "order_commission_settled key=#{key} order_id=#{org} completer=#{cid} payout=#{res.payout} fee=#{res.service_fee} replayed=#{res.replayed}"
      )

      {:ok, Map.merge(res, %{commission_key: key, order_id: org, completer_cid: cid})}
    end
  end

  defp normalize_action(a)
       when a in [:register, :promote, :accept_commission, :turn_in_commission],
       do: {:ok, a}

  defp normalize_action(code) when is_integer(code), do: Services.order_action_from_code(code)
  defp normalize_action(_), do: {:error, :invalid_order_action}

  defp resolve_order(""), do: Orders.ensure_adventurer_guild()
  defp resolve_order("adventurer_guild"), do: Orders.ensure_adventurer_guild()

  defp resolve_order(name) when is_binary(name) do
    case Orgs.get_by_name(name) do
      %{kind: "order"} = org -> {:ok, org}
      nil when name == @default_order_name -> Orders.ensure_adventurer_guild()
      nil -> {:error, :order_not_found}
      _ -> {:error, :org_kind_conflict}
    end
  end

  defp check_order_proximity(order_name, opts) do
    cond do
      ServiceDirectory.offline?(opts) ->
        :ok

      is_nil(opts[:position]) ->
        {:error, :position_unavailable}

      is_nil(opts[:scene_id]) ->
        {:error, :service_unavailable}

      true ->
        ServiceDirectory.check_proximity(
          :adventurer_guild,
          order_name,
          opts[:scene_id],
          opts[:position],
          opts
        )
    end
  end

  defp enclave(id, opts) do
    if ref = opts[:world_ref] do
      world = opts[:world_mod] || World
      {x, y, z} = opts[:position]

      case world.protection_holder(ref, {floor(x), floor(y), floor(z)}) do
        {:ok, holder} -> {:ok, holder == {:order, id}}
        {:error, reason} -> service_failure(reason)
      end
    else
      {:ok, false}
    end
  catch
    :exit, reason -> service_failure(reason)
  end

  defp service_failure(reason) do
    Logger.warning("order_service_failed reason=#{inspect(reason)}")
    {:error, :service_unavailable}
  end

  defp party_cids(cid, false), do: {:ok, [cid]}

  defp party_cids(cid, true) do
    case WorldServer.Party.party_of(cid) do
      {:ok, party} ->
        case WorldServer.Session.online_cids(Enum.map(party.members, & &1.cid)) do
          {:ok, online} ->
            {:ok, MapSet.to_list(online)}

          {:error, reason} = error ->
            Logger.warning("order_party_online_failed cid=#{cid} reason=#{reason}")
            error
        end

      :none ->
        {:ok, [cid]}

      {:error, _} = error ->
        error
    end
  end

  defp handle_accept_commission(cid, order, key) do
    with {:ok, c} <- fetch_commission(key),
         {:ok, :accepted} <- OrderCommissions.accept(cid, order.id, key, c.min_rank) do
      m = Orders.membership(cid, order.id)

      {:ok,
       %{
         rank: m.rank,
         reputation: m.reputation,
         payout: 0,
         balance: Economy.balance({:character, cid})
       }}
    end
  end

  defp handle_turn_in_commission(cid, order, commission_key) do
    with {:ok, c} <- fetch_commission(commission_key),
         {:ok, party} <- party_cids(cid, c.party_shared_rep),
         {:ok, settled} <-
           settle(
             commission_key,
             order.id,
             %{
               completer_cid: cid,
               party_cids: party,
               reward_currency: c.gross_bounty,
               fee_bps: c.service_fee_bps,
               min_rank: c.min_rank,
               reputation_gain: c.reputation_reward
             },
             :board
           ) do
      member = Orders.membership(cid, order.id)

      {:ok,
       %{
         rank: member.rank,
         reputation: member.reputation,
         payout: settled.payout,
         balance: Economy.balance({:character, cid}),
         replayed: settled.replayed
       }}
    end
  end

  defp fetch_commission(key) do
    with rows when is_list(rows) <- commissions() do
      case Enum.find(rows, &(&1.commission_key == key)) do
        nil -> {:error, :unknown_commission}
        c -> {:ok, c}
      end
    end
  end

  defp format_political_chain(%{nation: nation, guild: guild}) do
    [nation && nation.name, guild && guild.name]
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> "无所属势力"
      parts -> Enum.join(parts, " · ")
    end
  end
end
