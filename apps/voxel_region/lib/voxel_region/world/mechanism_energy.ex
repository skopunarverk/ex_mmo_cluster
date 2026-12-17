defmodule VoxelRegion.World.MechanismEnergy do
  @moduledoc "机构与角色、灵炁场之间的支付暂存及退役核算。统一由 World 写日志。"
  require Logger
  alias VoxelRegion.{Access, AnimaField, MechanismPower}
  alias VoxelRegion.Magic.{Cost, Structure}
  alias VoxelRegion.World.{Canonical, Casting}
  @ms Structure.tick_ms()
  @sources [:caster_spent_mj, :caster_supplied_mj, :crystal_supplied_mj, :authored_mj]
  @outputs [:bank_mj, :stored_mj, :startup_mj, :loss_mj, :light_mj, :construction_waste_mj]

  defp credit(state, key, n),
    do: %{state | mechanism_ledger: Map.update(state.mechanism_ledger, key, n, &(&1 + n))}

  @doc "作者投入或从玩家余额扣除足额建构费。"
  def charge(state, nil, n), do: {:ok, credit(state, :authored_mj, n)}

  def charge(state, actor, n) do
    left = Casting.balance_mj(state, actor.cid) - n

    if left < 0 do
      Logger.warning(
        "mechanism_install_rejected cid=#{actor.cid} reason=insufficient_energy cost_mj=#{n}"
      )

      {:error, :insufficient_energy}
    else
      {:ok, credit(put_in(state.caster_energy[actor.cid], left), :caster_spent_mj, n)}
    end
  end

  @doc "提交后向当前角色会话发布新余额。"
  def publish(before, %{magic: magic} = state, %{cid: cid, gate: gate, identity: identity})
      when magic != nil do
    spent = Casting.balance_mj(before, cid) - Casting.balance_mj(state, cid)

    Casting.publish_caster_state({gate, identity}, 0, %{
      Casting.caster_status(state, cid)
      | spent_j: spent / 1000
    })
  end

  def publish(_, _, _), do: :ok

  defp outputs(p),
    do: Map.take(p, @outputs) |> Map.put(:construction_waste_mj, p.construction_mj - p.loaded_mj)

  defp plus(a, b), do: Map.merge(a, b, fn _, x, y -> x + y end)

  @doc "随拆除事务封存末态各科目，不退款。"
  def retire(state, dead) do
    Enum.reduce(dead, state, fn id, state ->
      case Map.pop(state.mechanisms, id) do
        {nil, _} ->
          state

        {m, live} ->
          totals =
            plus(
              Map.get(state.mechanism_ledger, :removed, %{}),
              outputs(MechanismPower.summary(m.sim))
            )

          put_in(%{state | mechanisms: live}.mechanism_ledger[:removed], totals)
      end
    end)
  end

  @doc "整数毫焦收支，两条独立残差与全局差额。"
  def accounting(state) do
    ledger = state.mechanism_ledger
    sources = Map.new(@sources, &{&1, Map.get(ledger, &1, 0)})
    live = Map.new(state.mechanisms, fn {id, m} -> {id, MechanismPower.summary(m.sim)} end)
    removed = Map.merge(Map.new(@outputs, &{&1, 0}), Map.get(ledger, :removed, %{}))
    totals = Enum.reduce(live, removed, fn {_, p}, a -> plus(a, outputs(p)) end)
    input = Enum.sum(Map.values(sources))
    output = Enum.sum(Map.values(totals))

    audit =
      Map.new(state.mechanisms, fn {id, m} ->
        {id,
         Map.take(m.sim, [:max_abs_residual_j, :max_impulse_error_ns, :max_angular_error_nms])}
      end)

    %{
      audit: audit,
      sources: Map.put(sources, :total_in_mj, input),
      live_and_removed: Map.put(totals, :total_out_mj, output),
      gap_mj: input - output,
      per_mechanism: live
    }
  end

  @doc "重建所有停机挂点的建构总价（毫焦）。"
  def rebuild(s),
    do: Enum.sum_by(s.mounts, fn m -> if m.drive == nil, do: m.spell.quote.total_mj, else: 0 end)

  @doc "按付款人顺序再按可写晶石场结算。返回同笔日志的稀疏写集。"
  def supply(state, %{mode: :restore, sim: s} = m, txn) do
    top =
      Enum.sum_by(s.mounts, fn
        %{drive: nil} ->
          0

        mount ->
          min(
            trunc(mount.drive.phi_cap_w * @ms),
            max(0, mount.spell.drive.e_op_mj - mount.drive.e_op_mj)
          )
      end)

    demand =
      max(0, min(rebuild(s) + top, trunc(s.catalog.caster.max_power_w * @ms)) - s.power.bank_mj)

    {state, left, txn} =
      Enum.reduce(Enum.sort(m.supply_links), {state, demand, txn}, fn {cid, link},
                                                                      {world, left, t} ->
        balance = Casting.balance_mj(world, cid)
        paid = min(left, min(link.power_w * @ms, balance))

        if paid > 0 do
          world =
            credit(put_in(world.caster_energy[cid], balance - paid), :caster_supplied_mj, paid)

          {world, left - paid, put_in(t.caster_energy[cid], balance - paid)}
        else
          {world, left, t}
        end
      end)

    with {state, gained, txn} <- crystals(state, m, left, txn) do
      {state, %{m | sim: MechanismPower.deposit(s, demand - left + gained)}, txn}
    end
  end

  def supply(state, m, txn), do: {state, m, txn}

  defp crystals(%{magic: %{anima: params}} = state, m, left, txn)
       when params != nil and left > 0 do
    with {:ok, mu, state} <- Canonical.fetch_anima_mu_map(state, m.gather) do
      draw(state, m, left, txn, params, mu)
    end
  end

  defp crystals(state, _, _, txn), do: {state, 0, txn}

  defp draw(state, m, left, txn, params, mu) do
    cells =
      Enum.filter(m.gather, fn cell ->
        Map.fetch!(mu, cell) > 1.0 and
          (m.owner_cid == nil or
             Access.writable?({:character, m.owner_cid}, state.protection, [cell]))
      end)

    now = MmoContracts.ServerTime.server_us(state.server_clock)
    get = &Map.fetch!(mu, &1)
    {values, total} = AnimaField.available(state.anima, cells, params, now, get)
    draw = Cost.draw(left, trunc(total * 1000), 0, state.magic, :anima)

    if draw.gained_mj > 0 do
      change = AnimaField.take(state.anima, values, total, draw.taken_mj / 1000, params, now, get)

      ledger =
        plus(state.anima_ledger, %{
          field_taken_mj: draw.taken_mj,
          field_loss_radiated_mj: draw.loss_mj,
          field_background_j: change.background_j
        })

      state =
        credit(
          %{
            state
            | anima: AnimaField.apply_delta(state.anima, change.delta),
              anima_ledger: ledger
          },
          :crystal_supplied_mj,
          draw.gained_mj
        )

      {state, draw.gained_mj,
       Map.merge(txn, %{
         anima: Map.merge(Map.get(txn, :anima, %{}), change.delta),
         anima_ledger: ledger
       })}
    else
      {state, 0, txn}
    end
  end
end
