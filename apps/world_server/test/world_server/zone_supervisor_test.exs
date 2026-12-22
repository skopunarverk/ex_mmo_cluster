defmodule WorldServer.ZoneSupervisorTest do
  @moduledoc """
  权威层单测（水平扩展 D2 / Slice 2）：
  验证 `WorldServer.ZoneSupervisor` 的 `:rest_for_one` 共置不变量：
  1. 杀死 `Scene`（子树 B）时，`World`（子树 A）保持同一 PID 不重启，`Scene` 独立重建并直连同一 `world_ref`；
  2. 杀死 `World`（子树 A）时，`:rest_for_one` 连带重建 `Scene`（两者均获得新 PID，且 `Scene` 绑定重生的 `World`）。
  """
  use ExUnit.Case, async: true

  alias WorldServer.ZoneSupervisor

  defmodule FakeWorld do
    use GenServer
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))
    @impl true
    def init(opts), do: {:ok, opts}
  end

  defmodule FakeScene do
    use GenServer
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))
    @impl true
    def init(opts),
      do:
        {:ok,
         %{
           world_ref: Keyword.fetch!(opts, :world_ref),
           world_api: Keyword.fetch!(opts, :world_api),
           world_pid: GenServer.whereis(Keyword.fetch!(opts, :world_ref))
         }}
  end

  defp await_change(sup, pred, deadline \\ System.monotonic_time(:millisecond) + 3_000) do
    {w, s} = ZoneSupervisor.children_pids(sup)

    if is_pid(w) and is_pid(s) and pred.({w, s}) do
      {w, s}
    else
      if System.monotonic_time(:millisecond) > deadline,
        do: flunk("timeout waiting for zone supervisor restart")

      Process.sleep(10)
      await_change(sup, pred, deadline)
    end
  end

  test "杀 Scene 不重启 World，杀 World 连带重建 Scene 且直连 VoxelRegion.World" do
    world_name = :"zone_sup_world_#{System.unique_integer([:positive])}"

    sup =
      start_supervised!(
        {ZoneSupervisor,
         zone_id: :zone_test_1,
         world_name: world_name,
         world_module: FakeWorld,
         scene_module: FakeScene,
         world_opts: [],
         scene_opts: []}
      )

    {w1, s1} = ZoneSupervisor.children_pids(sup)
    assert is_pid(w1) and is_pid(s1)
    s1_state = :sys.get_state(s1)
    assert s1_state.world_ref == world_name
    assert s1_state.world_api == VoxelRegion.World
    assert s1_state.world_pid == w1

    # 1. 杀死 Scene：World PID 绝对不变，仅 Scene 重启。
    Process.exit(s1, :kill)
    {w2, s2} = await_change(sup, fn {w, s} -> w == w1 and s != s1 end)
    assert w2 == w1
    assert s2 != s1
    assert :sys.get_state(s2).world_pid == w1

    # 2. 杀死 World：:rest_for_one 连带重启 Scene，两者均换新 PID 且 Scene 重新绑定新 World。
    Process.exit(w1, :kill)
    {w3, s3} = await_change(sup, fn {w, s} -> w != w1 and s != s2 end)
    assert w3 != w1
    assert s3 != s2
    assert :sys.get_state(s3).world_pid == w3
  end
end
