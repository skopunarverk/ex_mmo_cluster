defmodule VoxelRegion.World.CasterAccount do
  @moduledoc """
  共享服的施法账只在一次 World 回调内展开。起始版本随此次回调传到日志边界，
  不能跨读条、分页等待或热提交保留。隔离服沿用本地持久账。
  """
  alias CharacterServer.Assets
  alias VoxelRegion.OverlayLog

  @doc "启动时确定账本归属，Repo 中途退出不能把共享服切成本地服。"
  def mode(profile) do
    if Process.whereis(DataService.Repo) != nil and
         (profile == nil or not MmoContracts.WorldProfile.isolated_account?(profile)),
       do: :pg,
       else: :local
  end

  @doc "按实际参与人一次读入余额，结束时清除，包括拒绝及延迟回复。"
  def run(%{caster_mode: :pg} = state, [_ | _] = cids, fun) do
    case fun.(load(state, cids)) do
      {:reply, reply, next} -> {:reply, reply, clear(next)}
      {reply, next} -> {reply, clear(next)}
      next -> clear(next)
    end
  end

  def run(state, _, fun), do: fun.(state)

  @doc "热拍在生成有序付款链之后读取，直到热提交结束才清除。"
  def load(%{caster_mode: :pg} = state, cids) do
    cids = Enum.uniq(cids)
    rows = Assets.caster_states(cids)

    snapshot =
      Map.new(cids, fn cid ->
        case rows[cid] do
          nil -> {cid, :unopened}
          row -> {cid, {:present, row.energy_mj, row.revision}}
        end
      end)

    %{
      state
      | caster_snapshot: snapshot,
        caster_energy: Map.new(rows, fn {cid, row} -> {cid, row.energy_mj} end)
    }
  end

  def load(state, _), do: state

  @doc "退出回合，不保留共享余额或版本。"
  def clear(%{caster_mode: :pg} = state), do: %{state | caster_snapshot: %{}, caster_energy: %{}}
  def clear(state), do: state

  @doc "共享服的日志、切点与重放历史均不包含角色余额。"
  def strip(record, %{caster_mode: :pg}), do: Map.delete(record, :caster_energy)
  def strip(record, _), do: record

  @doc "Db 在行锁内用实发额追加热账。文件测试后端先结 PG，重放不重复写文件。"
  def refill(%{log: {OverlayLog.Db, _}}, cid, episode, capacity, append) do
    Assets.apply_caster_changes(episode, {:refill_to_capacity, cid, capacity}, append)
  end

  def refill(_, cid, episode, capacity, append) do
    with {:ok, result} <-
           Assets.apply_caster_changes(episode, {:refill_to_capacity, cid, capacity}),
         :ok <- if(result.replayed, do: :ok, else: append.(result)) do
      {:ok, result}
    end
  end

  @doc "授权通过后由日志唯一入口同时提交空间写集与角色差额。"
  def append(%{caster_mode: :pg} = state, %{caster_energy: balances} = txn)
      when map_size(balances) > 0 do
    changes =
      Map.new(balances, fn {cid, after_mj} ->
        case Map.fetch!(state.caster_snapshot, cid) do
          :unopened ->
            {cid,
             %{
               expected_rev: :unopened,
               delta_mj: after_mj,
               granted_mj: Map.get(txn, :caster_grant_mj, 0)
             }}

          {:present, before_mj, rev} ->
            {cid, %{expected_rev: rev, delta_mj: after_mj - before_mj}}
        end
      end)

    key = "caster:#{state.world_id}:#{state.shard_id}:#{state.cv}:#{txn.seq}"
    record = Map.drop(txn, [:caster_energy, :caster_grant_mj])

    case state.log do
      {OverlayLog.Db, handle} ->
        OverlayLog.Db.append(handle, record, {key, changes})

      {backend, handle} ->
        with {:ok, _} <- Assets.apply_caster_changes(key, changes),
             do: backend.append(handle, record)
    end
  end

  def append(%{log: {backend, handle}} = state, txn),
    do: backend.append(handle, strip(txn, state))
end
