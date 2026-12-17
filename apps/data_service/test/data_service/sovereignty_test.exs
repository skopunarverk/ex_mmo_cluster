defmodule DataService.SovereigntyTest do
  @moduledoc """
  只测试：在测试 VM 独占的 PostgreSQL 验证创世种入冲突和跨批事务回滚。
  WSL 下 MMO_DB_PORT=55432 mix test --no-start test/data_service/sovereignty_test.exs。
  """
  use ExUnit.Case, async: false
  alias DataService.{Orgs, Sovereignty}

  setup_all do
    MmoTest.Database.start!()
    :ok
  end

  test "初次种入写主权，主动清空后重放只更新属性" do
    {:ok, nation} = Orgs.ensure_nation("初始国")
    zone = %{world_id: "seed", zone_id: 1, name: "谷", sovereign_id: nation.id}
    assert {:ok, seeded} = Sovereignty.seed_zone(zone)
    assert seeded.sovereign_id == nation.id
    assert {:ok, _} = Sovereignty.transfer_zone_sovereign("seed", 1, nil)

    assert {:ok, %{name: "城", sovereign_id: nil} = replay} =
             Sovereignty.seed_zone(%{zone | name: "城"})

    assert replay == Sovereignty.load_world("seed").zones[1]
  end

  test "第二批编码失败回滚第一批，替换失败也不丢失原集合" do
    assert {:ok, _} = Sovereignty.upsert_zone(%{world_id: "rollback", zone_id: 1, name: "区"})
    assert {:ok, 1} = Sovereignty.assign_cells("rollback", 1, [{-1, -1}])
    first = for i <- 0..4999, do: {i, 0}
    invalid = first ++ [{2_147_483_648, 0}]
    assert {:error, _} = Sovereignty.assign_cells("rollback", 1, invalid)
    assert Sovereignty.load_world("rollback").cells == %{{-1, -1} => 1}

    # 故障注入：让目标集先通过删差集和第一批写入，再由真实 PG 拒绝第二批。
    Ecto.Adapters.SQL.query!(
      DataService.Repo,
      """
      ALTER TABLE sovereignty_zone_cells ADD CONSTRAINT reject_last_test_cell
      CHECK (world_id <> 'rollback' OR zx <> 5000)
      """,
      []
    )

    try do
      assert {:error, {:storage_error, Postgrex.Error, _}} =
               Sovereignty.replace_zone_cells("rollback", 1, first ++ [{5000, 0}])

      assert Sovereignty.load_world("rollback").cells == %{{-1, -1} => 1}
    after
      Ecto.Adapters.SQL.query!(
        DataService.Repo,
        "ALTER TABLE sovereignty_zone_cells DROP CONSTRAINT reject_last_test_cell",
        []
      )
    end

    assert {:error, :zone_not_found} = Sovereignty.replace_zone_cells("rollback", 2, [])
  end
end
