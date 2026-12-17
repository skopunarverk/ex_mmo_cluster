defmodule SceneServer.Mob.LootRoll do
  @moduledoc "场内稀有掉落会话。名单由击杀结算冻结，投票与截止只由 Runtime 串行驱动。"
  @limit 256

  @doc "登记唯一掉落物和已排序的合格玩家，使用场时间计算期限。"
  def open(state, _, _) when map_size(state) >= @limit, do: {:error, :roll_limit}

  def open(state, %{roll_id: id, eligible_cids: [_, _ | _]} = item, timeout)
      when is_integer(timeout) and timeout > 0 do
    session = Map.merge(item, %{choices: %{}, expires_at_ms: item.created_at_ms + timeout})
    {:ok, Map.put(state, id, session)}
  end

  @doc "同一票可重放，末票立即移除会话并返回结果。"
  def vote(_, _, _, choice) when choice not in [:need, :greed, :pass],
    do: {:error, :invalid_choice}

  def vote(state, id, cid, choice) do
    case state[id] do
      nil ->
        {:error, :not_found}

      %{choices: %{^cid => ^choice}} ->
        {:ok, state, :already_voted}

      %{choices: %{^cid => _}} ->
        {:error, :already_voted}

      session ->
        if cid in session.eligible_cids do
          session = put_in(session.choices[cid], choice)

          if map_size(session.choices) == length(session.eligible_cids) do
            {:settled, Map.delete(state, id), settle(session)}
          else
            {:ok, Map.put(state, id, session), :voted}
          end
        else
          {:error, :not_eligible}
        end
    end
  end

  @doc "一次结清所有到期项，跳拍时按截止时间和会话号稳定排序。"
  def tick(state, now) do
    due = for {id, r} <- state, r.expires_at_ms <= now, do: {r.expires_at_ms, id}

    {results, remaining} =
      Enum.map_reduce(Enum.sort(due), state, fn {_, id}, acc ->
        {session, rest} = Map.pop!(acc, id)
        {settle(session), rest}
      end)

    {remaining, results}
  end

  defp settle(%{roll_id: id, choices: choices} = r) do
    tier = if :need in Map.values(choices), do: :need, else: :greed

    rolls =
      Map.new(r.eligible_cids, fn cid ->
        choice = Map.get(choices, cid, :greed)

        roll =
          if choice == tier do
            {n, _} = :rand.uniform_s(99, :rand.seed_s(:exsss, :erlang.phash2({id, cid})))
            n
          end

        {cid, %{choice: choice, auto: not Map.has_key?(choices, cid), roll: roll}}
      end)

    candidates = for {cid, %{roll: n}} <- rolls, n != nil, do: cid

    winner =
      Enum.max_by(
        candidates,
        fn cid ->
          {rolls[cid].roll, :erlang.phash2({id, :tie, cid}), -cid}
        end,
        fn -> nil end
      )

    r
    |> Map.take([:roll_id, :mob_id, :species_id, :material_id, :units, :rarity])
    |> Map.merge(%{
      winner_cid: winner,
      outcome: if(winner, do: :won, else: :all_passed),
      rolls: rolls
    })
  end
end
