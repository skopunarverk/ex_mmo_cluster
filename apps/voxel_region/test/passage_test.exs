defmodule VoxelRegion.PassageTest do
  use ExUnit.Case, async: true

  alias VoxelRegion.Passage

  @moduletag :t0
  @origin {0, 0, 0}

  # 纯算法测试。每次调用用独立坐标表表示局部分类，回传本次读取集合。
  # 在 voxel_region 下用 MIX_ENV=test mix test --no-start test/passage_test.exs 复跑。
  defp routes(cells, budget, origin \\ @origin) do
    {routes, _reads} =
      Passage.routes(origin, budget, MapSet.new(), fn point, reads ->
        refute point == origin
        refute MapSet.member?(reads, point)
        {Map.get(cells, point, :wall), MapSet.put(reads, point)}
      end)

    routes
  end

  test "直路必须穿过空格，贴面端口不计入，填堵后重查不可达" do
    cells = %{{1, 0, 0} => :open, {2, 0, 0} => {:port, :far}, {0, 0, 1} => {:port, :near}}

    assert routes(cells, 1) == [%{key: :far, cost: 1, path: [{1, 0, 0}]}]
    assert routes(Map.put(cells, {1, 0, 0}, :wall), 1) == []
  end

  test "负坐标上跨三轴转弯，预算恰好够时路径从起点向外排列" do
    origin = {-64, -65, -1}
    path = [{-64, -64, -1}, {-65, -64, -1}, {-65, -64, 0}]
    cells = Map.put(Map.from_keys(path, :open), {-66, -64, 0}, {:port, :out})

    assert routes(cells, 2, origin) == []
    assert routes(cells, 3, origin) == [%{key: :out, cost: 3, path: path}]
  end

  test "空格之间的棱接和空格到端口的角接都不可通行" do
    cells = %{
      {1, 0, 0} => :open,
      {2, 1, 0} => :open,
      {3, 1, 0} => {:port, :edge},
      {2, -1, 1} => {:port, :corner}
    }

    assert routes(cells, 4) == []
  end

  test "同一路径中段多开一个侧孔增加一点代价，侧孔未知时禁行" do
    path = [{0, 0, 1}, {0, 0, 2}, {0, 0, 3}]

    cells = %{
      {0, 0, 1} => :open,
      {0, 0, 2} => :open,
      {0, 0, 3} => :open,
      {0, 0, 4} => {:port, :out}
    }

    side = {0, -1, 2}
    vented = Map.put(cells, side, :open)

    assert routes(cells, 3) == [%{key: :out, cost: 3, path: path}]
    assert routes(vented, 3) == []
    assert routes(vented, 4) == [%{key: :out, cost: 4, path: path}]
    assert routes(Map.put(cells, side, :unknown), 4) == []
  end

  test "多路汇合时按坐标选路，同一路径按端口键排序，同键只留一条" do
    cells = %{
      {1, 0, 0} => :open,
      {0, 1, 0} => :open,
      {1, 1, 0} => :open,
      {1, 1, 1} => {:port, :b},
      {2, 1, 0} => {:port, :a},
      {1, 1, -1} => {:port, :a},
      {2, 0, 0} => {:port, :z}
    }

    assert routes(cells, 2) == [
             %{key: :z, cost: 1, path: [{1, 0, 0}]},
             %{key: :a, cost: 2, path: [{0, 1, 0}, {1, 1, 0}]},
             %{key: :b, cost: 2, path: [{0, 1, 0}, {1, 1, 0}]}
           ]
  end

  test "同一端口的四格绕路比两格直路损耗小，按总代价取舍" do
    # 直路两格各有五面开放，代价 4 + 4。绕路代价 1 + 2 + 2 + 1。
    cells =
      for x <- [1, 2], {y, z} <- [{0, 0}, {1, 0}, {-1, 0}, {0, 1}, {0, -1}], into: %{} do
        {{x, y, z}, :open}
      end

    cells =
      Map.merge(cells, %{{0, 1, 0} => :open, {3, 1, 0} => :open, {3, 0, 0} => {:port, :out}})

    path = [{0, 1, 0}, {1, 1, 0}, {2, 1, 0}, {3, 1, 0}]

    assert routes(cells, 8) == [%{key: :out, cost: 6, path: path}]
  end

  test "全开放时首格耗尽四点预算，只读取两圈并回传累积的上下文" do
    {[], reads} =
      Passage.routes(@origin, 4, [], fn {x, y, z} = point, reads ->
        assert (abs(x) + abs(y) + abs(z)) in 1..2
        refute point in reads
        {:open, [point | reads]}
      end)

    # 第一圈六格，第二圈六个轴向格和十二个棱向格。
    assert length(reads) == 24
  end
end
