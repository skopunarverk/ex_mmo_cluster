defmodule WorldServer.CityProjectPersistenceTest do
  @moduledoc """
  只测试（Layer 2.2 真实模块集成，城建项目定义持久化与重启恢复）：
  验证 `WorldServer.CityProject` 批准城市规划项目后同步落 PostgreSQL `city_projects` 表，
  进程停止并重新启动后自动恢复完整批准修订与规范施工单元，不再因服务重启丢失在建工程。
  """
  use ExUnit.Case, async: false

  alias DataService.{CityProjects, Repo}
  alias MmoContracts.CityPlan
  alias WorldServer.CityProject

  setup_all do
    MmoTest.Database.start!()
    :ok
  end

  setup do
    Ecto.Adapters.SQL.query!(Repo, "TRUNCATE TABLE city_projects RESTART IDENTITY", [])
    :ok
  end

  test "已批准的城市项目定义在 CityProject 进程重启后自动从 PostgreSQL 完整恢复" do
    plan = %CityPlan{
      schema_version: 1,
      plan_id: "qinglan_square_plan",
      display_name: "青岚广场扩建",
      geo_anchor: nil,
      bounds_macro_xyz: {{0, 0, 0}, {8, 8, 8}},
      phases: [%{id: "phase_1", order: 1}],
      earthworks: [],
      networks: %{nodes: [], road_edges: [], linear_chains: []},
      districts: [],
      lots: [],
      massings: [],
      placements: []
    }

    compiled = %{
      plan_id: "qinglan_square_plan",
      source_seq: 0,
      bounds_macro_xyz: {{0, 0, 0}, {8, 8, 8}},
      edits: [{{1, 0, 1}, {11, 0}}, {{2, 0, 1}, {11, 0}}],
      prefabs: []
    }

    {:ok, pid1} = CityProject.start_link(persist: true)

    assert {:ok, summary} =
             CityProject.approve_project(pid1, "proj_qinglan_square", 1, plan, :unused_world,
               compiled: compiled
             )

    assert summary.project_id == "proj_qinglan_square"
    assert summary.total_units >= 1

    {:ok, before_restart} = CityProject.get_project(pid1, "proj_qinglan_square")
    assert CityProjects.get("proj_qinglan_square").plan_rev == 1

    # 真实关闭服务进程，模拟节点重启
    GenServer.stop(pid1)

    {:ok, pid2} = CityProject.start_link(persist: true)
    on_exit(fn -> if Process.alive?(pid2), do: GenServer.stop(pid2) end)

    assert {:ok, after_restart} = CityProject.get_project(pid2, "proj_qinglan_square")
    assert after_restart == before_restart
  end
end
