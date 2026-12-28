defmodule VoxelRegion.OverlayLogColdTest do
  use ExUnit.Case, async: true

  alias VoxelRegion.OverlayLog
  alias VoxelRegion.World.Pages

  test "冷 VM 分别从未压实日志和全局行恢复服务锚点，并拒绝未知原子" do
    anchors =
      for {kind, x} <- [adventurer_guild: 1, market: 2], into: %{} do
        id = "anchor#{x}"
        {id, %{id: id, service_kind: kind, scene_id: 1, target_id: id, label: id,
               core: {x, 2, 3}, reach_m: 2.0}}
      end

    txn = %{seq: 1, entries: [], coarse: [], service_anchors: anchors}
    [%{kind: 3, payload: log}] = OverlayLog.rows(txn)
    globals = Pages.globals(Map.merge(txn, %{protection: %{regions: %{}}, thermal: nil}))

    # 子进程只接收二进制，避免断言或测试夹具提前把枚举载入原子表。
    script = """
    [source, payload] = System.argv()
    false = :code.is_loaded(MmoContracts.Services)
    bytes = Base.decode64!(payload)
    record = case source do
      "log" -> VoxelRegion.OverlayLog.term(bytes)
      "globals" -> VoxelRegion.World.Pages.decode(bytes)
    end
    unknown = "unknown_overlay_atom_928741"
    try do
      VoxelRegion.OverlayLog.term(<<131, 119, byte_size(unknown), unknown::binary>>)
      raise "未知原子未被拒绝"
    rescue
      ArgumentError -> :ok
    end
    IO.write(Base.encode64(:erlang.term_to_binary(record.service_anchors)))
    """

    for {source, bytes} <- [{"log", log}, {"globals", globals}] do
      args = ["--erl", "+S 1", "-pa", Path.join(Mix.Project.build_path(), "lib/*/ebin"),
              "-e", script, "--", source, Base.encode64(bytes)]
      {output, status} = System.cmd("elixir", args, stderr_to_stdout: true)
      assert status == 0, output
      assert :erlang.binary_to_term(Base.decode64!(output), [:safe]) == anchors
    end
  end
end
