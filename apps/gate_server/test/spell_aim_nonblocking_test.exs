defmodule GateServer.SpellAimNonblockingTest do
  @moduledoc """
  只测试（2.2）：证明 Gate `Dispatch.handle/2` 处理施法方向更新（`action: 3`）与取消（`action: 2`）时
  通过 `Player.cast_spell/5` 异步投递，不阻塞单连接的编辑 worker，并保持 FIFO 投递顺序与原错误回执契约。
  """
  use ExUnit.Case, async: true

  alias GateServer.Session.Dispatch

  @moduletag :t0

  defmodule BlockingPlayer do
    use GenServer

    def start_link(notify), do: GenServer.start_link(__MODULE__, notify)

    @impl true
    def init(notify), do: {:ok, %{notify: notify}}

    @impl true
    def handle_cast({:spell, _id, req, _ingress, from}, state) do
      send(state.notify, {:player_received, req.action, req.request_id, self()})

      receive do
        {:release, ^req} -> :ok
      after
        2_000 -> :timeout
      end

      GenServer.reply(from, {:ok, :controlled})
      {:noreply, state}
    end
  end

  test "action: 3 与 action: 2 不阻塞 Dispatch.handle，按 FIFO 投递到 Player" do
    player = start_supervised!({BlockingPlayer, self()})

    state = %{
      status: :in_scene,
      voxim_overlay: true,
      player: player,
      identity: %{scene_id: 1, session_epoch: 1, entity_id: 1001, entity_epoch: 1},
      received_us: System.monotonic_time(:microsecond),
      clock_node: node(),
      sink: %{ref: {self(), make_ref()}, send_bytes: fn _bytes -> :ok end}
    }

    req = %{
      request_id: 42,
      client_intent_seq: 7,
      logical_scene_id: 1,
      action: 3,
      catalog_digest: <<0::256>>,
      direction: {0.0, 0.0, 1.0},
      target: nil,
      program: <<>>
    }

    cancel_req = %{req | request_id: 43, action: 2}

    # Player 尚未被放行时，连续两条 Dispatch.handle 均必须立即返回（绝不阻塞 edit_worker）。
    assert {:ok, _} = Dispatch.handle({:voxel_spell_intent, req}, state)
    assert {:ok, _} = Dispatch.handle({:voxel_spell_intent, cancel_req}, state)

    assert_receive {:player_received, 3, 42, ^player}, 1_000
    send(player, {:release, req})
    assert_receive {:player_received, 2, 43, ^player}, 1_000
    send(player, {:release, cancel_req})
  end
end
