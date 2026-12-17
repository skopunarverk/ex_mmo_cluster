defmodule VoxelRegion.WorldServiceAnchorsTest do
  @moduledoc "Hello 68 物理服务锚点安装、核心格存活校验、挖毁自动失效与冷重启持久化集成测试。"
  use ExUnit.Case, async: true

  alias VoxelRegion.{OverlayLog, TestSupport, World}

  defp start_world(root) do
    File.mkdir_p!(Path.join(root, "prefabs"))

    {:ok, pid} =
      World.start_link(
        source: TestSupport.Source,
        root: root,
        observer: self(),
        name: nil,
        log: OverlayLog.File,
        prefab_catalog_path: Path.join(root, "prefabs")
      )

    pid
  end

  test "细化格跨页冷装读取真实槽位，移除整件后目录失效" do
    root =
      Path.join(
        System.tmp_dir!(),
        "service_prefab_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm_rf!(root) end)
    File.mkdir_p!(Path.join(root, "prefabs"))

    bytes =
      VoxelRegion.Prefab.encode(%{
        cells: [{{0, 0, 0}, 11}, {{1, 0, 0}, 11}],
        children: [],
        attachments: [],
        macro_cells: []
      })

    File.write!(Path.join(root, "prefabs/desk.vxpd"), bytes)
    w = start_world(root)
    assert {:ok, 1} = World.place_prefab(w, :crypto.hash(:sha256, bytes), {511, 16, 8}, 0)

    a = %{
      id: "desk",
      service_kind: :market,
      target_id: "qinglan_market",
      label: "柜台",
      core: {512, 16, 8}
    }

    assert {:error, :not_a_solid_anchor} =
             World.service_anchor_install(w, "empty", %{a | core: {513, 16, 8}})

    assert {:ok, _} = World.service_anchor_install(w, "desk", a)
    assert :ok = World.compact(w)
    GenServer.stop(w)
    cold = start_world(root)
    assert [%{id: "desk"}] = World.service_anchor_directory(cold)
    assert {:ok, _} = World.remove_prefab(cold, {1, 0})
    assert [] = World.service_anchor_directory(cold)
    GenServer.stop(cold)
  end

  test "物理服务锚点幂等安装、拒绝空气核心、挖毁自动失效并支持冷重启恢复" do
    root =
      Path.join(
        System.tmp_dir!(),
        "service_anchors_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    w = start_world(root)

    # 先放两个实心石块作为物理载体（macro {1, 2, 1} 与 {3, 2, 3} -> micro {8, 16, 8} 与 {24, 16, 24}）
    assert {:ok, _} = World.apply_edits(w, [{{1, 2, 1}, 11}, {{3, 2, 3}, 11}])

    # 1. 空气核心（macro {5, 10, 5} -> micro {40, 80, 40}）必须显式拒绝
    assert {:error, :not_a_solid_anchor} =
             World.service_anchor_install(w, "air_counter", %{
               id: "air_counter",
               service_kind: :market,
               target_id: "qinglan_market",
               label: "空气台",
               core: {40, 80, 40},
               reach_m: 6.0
             })

    assert [] = World.service_anchor_directory(w, self())
    # 2. 在实心方块上安装市集行情台与冒险者委托板
    assert {:ok, r1} =
             World.service_anchor_install(w, "qinglan_counter", %{
               id: "qinglan_counter",
               service_kind: :market,
               target_id: "qinglan_market",
               label: "青岚行情台",
               core: {8, 16, 8},
               reach_m: 6.0
             })

    assert_receive {:service_anchors_changed, ^w}
    # 同 key 重放严格幂等，返回同一回执
    assert {:ok, ^r1} =
             World.service_anchor_install(w, "qinglan_counter", %{
               id: "qinglan_counter",
               service_kind: :market,
               target_id: "qinglan_market",
               label: "青岚行情台",
               core: {8, 16, 8},
               reach_m: 6.0
             })

    assert {:ok, _} =
             World.service_anchor_install(w, "adv_board", %{
               scene_id: 2,
               id: "adv_board",
               service_kind: :adventurer_guild,
               target_id: "冒险者公会",
               label: "冒险者委托板",
               core: {24, 16, 24},
               reach_m: 5.5
             })

    dir_list = World.service_anchor_directory(w)
    assert Enum.map(dir_list, & &1.id) == ["adv_board", "qinglan_counter"]
    assert Enum.find(dir_list, &(&1.id == "qinglan_counter")).service_kind == :market
    assert Enum.find(dir_list, &(&1.id == "adv_board")).service_kind == :adventurer_guild

    # 3. 冷重启恢复：重启 World 从 OverlayLog 恢复全部锚点
    assert {:ok, _} = World.apply_edits(w, [{{1282, 129, -127}, 11}])
    assert :ok = World.compact(w)
    status = World.maintain_residency(w)
    assert status.status == :ready
    refute VoxelRegion.World.Pages.resident?(:sys.get_state(w), {0, {20, 2, -2}})
    assert status.reasons.service_anchors > 0
    assert [%{scene_id: 2}, %{scene_id: nil}] = World.service_anchor_directory(w)
    GenServer.stop(w)
    w2 = start_world(root)
    dir_after_restart = World.service_anchor_directory(w2, self())
    assert Enum.map(dir_after_restart, & &1.id) == ["adv_board", "qinglan_counter"]

    # 4. 挖毁 qinglan_counter 核心格为空气后，目录自动过滤掉已毁锚点，仅保留完好的 adv_board
    assert {:ok, _} = World.apply_edits(w2, [{{1, 2, 1}, 0}])

    assert_receive {:service_anchors_changed, ^w2}
    dir_after_destroy = World.service_anchor_directory(w2)
    assert Enum.map(dir_after_destroy, & &1.id) == ["adv_board"]
    assert {:ok, _} = World.apply_edits(w2, [{{1, 2, 1}, 11}])
    assert_receive {:service_anchors_changed, ^w2}
    assert length(World.service_anchor_directory(w2)) == 2
    GenServer.stop(w2)
  end
end
