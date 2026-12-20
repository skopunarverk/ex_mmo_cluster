defmodule SceneServer.Movement.ToolContextLifecycleTest do
  @moduledoc """
  只测试：Player 公共通信边界面对明确退休 owner 的结果，不模拟移动或 World 裁决。
  真实 GenServer 生命周期与 Intent.run 接缝；World 替身只记录是否被调用，不能接受旧请求重绑。
  """
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog
  alias MmoContracts.Session
  alias SceneServer.Movement.{Intent, Player}
  @moduletag :t0

  defmodule Owner do
    use GenServer
    def start_link(observer), do: GenServer.start_link(__MODULE__, observer)
    def init(observer), do: {:ok, observer}

    def handle_call({:tool_context, identity}, _from, observer) do
      send(observer, {:context_requested, self(), identity})
      {:noreply, observer}
    end
  end

  defmodule WorldProbe do
    use GenServer
    def start_link(observer), do: GenServer.start_link(__MODULE__, observer)
    def init(observer), do: {:ok, observer}

    def handle_call(request, _from, observer) do
      send(observer, {:world_called, request})
      {:reply, {:error, :unexpected_world_call}, observer}
    end
  end

  defp identity, do: %Session.Identity{session_epoch: 7, scene_id: 2, scene_epoch: 1}

  defp owner do
    start_supervised!(Supervisor.child_spec({Owner, self()}, restart: :temporary), id: make_ref())
  end

  @tag :retired_context
  test "队列保存的旧 owner 已退休：意图返回既有 typed 拒绝且完全不触 World" do
    old = owner()
    next = owner()
    world = start_supervised!({WorldProbe, self()})
    :ok = GenServer.stop(old, :normal)
    session = %{player: old, identity: identity(), cid: 20, world_ref: world}

    assert {{:error, :invalid_state}, false} =
             Intent.run(session, {:voxel_production_intent, %{request_id: 1, action: 1}}, %{})

    refute_receive {:world_called, _}
    refute_receive {:context_requested, ^next, _}
    assert Process.alive?(next)
  end

  for reason <- [:normal, :shutdown] do
    test "调用已入队后 owner #{reason} 退休，调用方收到 typed 拒绝而非退出" do
      target = owner()
      who = identity()
      caller = Task.async(fn -> Player.tool_context(target, who) end)
      assert_receive {:context_requested, ^target, ^who}
      :ok = GenServer.stop(target, unquote(reason))
      assert {:error, :invalid_state} = Task.await(caller)
    end
  end

  test "非生命周期故障仍显式传播，不被包装成角色已退休" do
    target = owner()
    who = identity()

    caller =
      Task.async(fn ->
        try do
          Player.tool_context(target, who)
        catch
          :exit, reason -> {:caller_exit, reason}
        end
      end)

    assert_receive {:context_requested, ^target, ^who}
    capture_log(fn -> :ok = GenServer.stop(target, :unexpected_owner_fault) end)
    assert {:caller_exit, {:unexpected_owner_fault, _call}} = Task.await(caller)
  end

  test "存活 owner 的正常调用超时仍传播，不当成退休或自动重试" do
    target = owner()
    who = identity()

    caller =
      Task.async(fn ->
        try do
          Player.tool_context(target, who)
        catch
          :exit, reason -> {:caller_exit, reason}
        end
      end)

    assert_receive {:context_requested, ^target, ^who}
    assert {:caller_exit, {:timeout, _call}} = Task.await(caller, 6_000)
    assert Process.alive?(target)
    refute_receive {:context_requested, ^target, ^who}
  end
end
