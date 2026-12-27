defmodule VoxelRegion.TestSupport.HeldPageLog do
  @moduledoc "只测试：真实文件后端，在指定的读页或扣费写入后等显式放行，保留原始结果。"
  alias VoxelRegion.TestSupport.Log
  defdelegate open(path, cv), to: Log
  defdelegate replay(path), to: Log

  def append(path, txn) do
    result = Log.append(path, txn)

    if txn[:caster_energy] && result == :ok do
      gate = {__MODULE__, path, :commit}

      if owner = :persistent_term.get(gate, nil) do
        :persistent_term.erase(gate)
        send(owner, {:committed, self(), txn.caster_energy})

        receive do
          :continue_commit -> :ok
        after
          5000 -> raise "等待放行首发超时"
        end
      end
    end

    result
  end

  defdelegate checkpoint(path, txn), to: Log
  defdelegate prefix(path), to: Log
  defdelegate clear_unpublished(path, prefix), to: Log
  defdelegate write_pages(path, cut, rows), to: Log
  defdelegate publish(path, cut, rows, globals), to: Log
  defdelegate load(path), to: Log
  defdelegate load_head(path, code), to: Log
  defdelegate locate(path, ids), to: Log
  defdelegate page_keys(path), to: Log
  defdelegate collect(path, prefix, limit), to: Log

  def read_pages(path, keys, fragments) do
    case :persistent_term.get({__MODULE__, path}, nil) do
      owner when is_pid(owner) ->
        :persistent_term.erase({__MODULE__, path})
        send(owner, {:holding_read, self()})
        receive do: (:continue_read -> :ok)

      nil ->
        :ok
    end

    Log.read_pages(path, keys, fragments)
  end
end
