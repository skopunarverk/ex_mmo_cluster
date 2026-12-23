defmodule VoxelRegion.DamageRayRegionsTest do
  use ExUnit.Case, async: true
  @moduletag :t0
  alias VoxelRegion.{Damage, Spatial}
  alias VoxelRegion.Magic.Semblance

  for {a, b, stone} <- [
        {{63.125, 2.5, 0.0625}, {64.0, 2.5, 0.46875}, {64, 2, 0}},
        {{63.0, 0.0625, 2.5}, {64.0, 52.0625, 2.5}, {64, 52, 2}}
      ] do
    @tag :closed_finish
    test "终点恰到 #{inspect(stone)} 时，反除的舍入不改变末页和命中比例" do
      a = unquote(Macro.escape(a))
      b = unquote(Macro.escape(b))
      stone = unquote(Macro.escape(stone))
      assert {{1.0, ^b, ^stone}, _} = cast_stone(a, b, stone)
      assert assert_segment_coverage(a, b) == [{0, 0, 0}, {1, 0, 0}]
      {^a, dir, range} = Damage.segment_ray(a, b)
      assert Damage.ray_regions(a, dir, range) == [{0, 0, 0}, {1, 0, 0}]
    end
  end

  @tag :closed_finish
  test "闭端的 Z 面不能带动尚未到达的 X 面" do
    a = {-1.0, 2.5, 2.375}
    b = {-1.0e-11, 2.5, 2.5}
    assert {nil, _} = cast_stone(a, b, {0, 2, 2})
    assert assert_segment_coverage(a, b) == [{-1, 0, 0}]
  end

  @tag :ray_recheck
  test "非对称斜弦的归一化与真实求交共用同一射线" do
    a = {-0.125, -0.375, 1.0}
    b = {1.3624, 4.0872, 1.0}
    assert_segment_coverage(a, b)
  end

  @tag :ray_recheck
  test "准确穿棱的正反弦段均不碰擦角石格" do
    a = {63.875, 63.625, 2.5}
    b = {64.125, 64.375, 2.5}

    for {start, finish} <- [{a, b}, {b, a}] do
      assert {nil, _} = cast_stone(start, finish, {64, 63, 2})
      assert_segment_coverage(start, finish)
    end
  end

  @tag :ray_recheck
  test "端面外一个浮点间隔不命中，到达端面才命中" do
    a = {-1.0, 2.5, 2.5}
    b = {-1.1102230246251565e-16, 2.5, 2.5}
    assert {nil, _} = cast_stone(a, b, {0, 2, 2})
    assert {{1.0, _, _}, _} = cast_stone(a, {0.0, 2.5, 2.5}, {0, 2, 2})
    assert_segment_coverage(a, b)
    assert Damage.segment_regions(a, b) == [{-1, 0, 0}]
  end

  defp cast_stone(a, b, stone) do
    Semblance.segment(a, b, {0, 0, 0}, nil, fn origin, dir, length, state ->
      case Damage.raycast(origin, dir, length, state, fn micro, acc ->
             hit = if Damage.macro(%{micro: micro}) == stone, do: {stone, micro}
             {hit, acc}
           end) do
        {:ok, hit, state} -> {hit, state}
        {:error, :no_target, state} -> {nil, state}
      end
    end)
  end

  defp assert_segment_coverage(a, b) do
    {nil, pages} =
      Semblance.segment(a, b, {0, 0, 0}, [], fn start, dir, {length, ^b} = range, _ ->
        assert {start, dir, length} == Damage.segment_ray(a, b)
        {nil, micro_pages(start, dir, range)}
      end)

    assert Damage.segment_regions(a, b) == pages
    pages
  end

  @tag :ray_recheck
  test "远程灯第六拍装页覆盖积分读取的全部微格" do
    body = %{
      origin: {57.5, 54.5, 2.5},
      velocity: {22.58735662367961, 33.01229044999327, 0.0},
      massless: true,
      flight_s: 0.43468659109664776,
      flight: %{age_s: 0.25},
      infowave: %{anchor_lost: false, speed: 40.0}
    }

    state = %{magic: nil, thermal: %{structures: %{42 => %{body: body}}}}
    results = [{42, 0.25, {:sample, 0.3, nil, nil, 1_000_300_000}}]
    keys = VoxelRegion.World.Projectiles.result_keys(state, results)
    {origin, dir, range, 0.3} = VoxelRegion.World.Structures.infowave_ray(body, 0.3)
    pages = micro_pages(origin, dir, range)
    assert pages == [{0, 0, 0}, {1, 1, 0}]
    assert keys == Enum.map(pages, &{0, &1})
  end

  @tag :corridor_review
  test "第三轴微格面不会使相近但不同时的页界合轴" do
    origin = {62.99999999996, 62.99999999992, 0.125}
    d = 1 / :math.sqrt(3)
    dir = {d, d, d}
    pages = micro_pages(origin, dir, 3.46)
    assert pages == [{0, 0, 0}, {1, 0, 0}, {1, 1, 0}]
    assert Damage.ray_regions(origin, dir, 3.46) == pages
  end

  for x <- [1.0, -1.0] do
    @tag :corridor_review
    test "从 x=#{x} 斜向原点平面闭端时按真实弦段射线装入相邻页" do
      a = {unquote(x), 0.0, 0.0}
      b = {0.0, 52.0, 0.0}

      assert Enum.sort(assert_segment_coverage(a, b)) == [{-1, 0, 0}, {0, 0, 0}]
    end
  end

  defp micro_pages(origin, dir, range) do
    width = Spatial.micro_resolution() * Spatial.region_size()

    {:error, :no_target, cells} =
      Damage.trace_intervals(origin, dir, range, [], fn {x, y, z}, _, _, acc ->
        {nil, [{floor(x / width), floor(y / width), floor(z / width)} | acc]}
      end)

    cells |> Enum.reverse() |> Enum.dedup()
  end

  test "300 米轴线只穿五页，负向贴面、端点、平行轴与棱角按微格访问顺序" do
    for {origin, dir, range, expected} <- [
          {{0.5, 4, 4}, {1, 0, 0}, 300, for(x <- 0..4, do: {x, 0, 0})},
          {{-64, -0.5, 64}, {-1, 0, 0}, 64, [{-1, -1, 1}, {-2, -1, 1}, {-3, -1, 1}]},
          {{63, 63, 0}, {1, 1, 0}, 1, [{0, 0, 0}, {1, 1, 0}]},
          {{-1, -1, -1}, {1, 1, 1}, 1, [{-1, -1, -1}, {0, 0, 0}]},
          {{0, 0, 0}, {0, 0, 0}, 10, [{0, 0, 0}]},
          {{0, 0, 0}, {-1, 0, 0}, 0, [{0, 0, 0}]}
        ] do
      assert Damage.ray_regions(origin, dir, range) == expected
      assert micro_pages(origin, dir, range) == expected
    end
  end

  test "静止点和跨页长对角弦段" do
    assert Damage.segment_regions({-1, 0, 0}, {-1, 0, 0}) == [{-1, 0, 0}]
    assert assert_segment_coverage({0, 0, 0}, {64, 64, 0}) == [{0, 0, 0}, {1, 1, 0}]
    assert Damage.segment_regions({1, 1, 1}, {200, 200, 200}) == for(i <- 0..3, do: {i, i, i})
  end

  test "斜线归一化的舍入误差不能漏掉恰在页界的端格" do
    distance = :math.sqrt(1 + 52 * 52)
    dir = {1 / distance, 52 / distance, 0}
    origin = {63, 0, 0}
    assert Damage.segment_regions(origin, {64, 52, 0}) == [{0, 0, 0}, {1, 0, 0}]

    assert {:ok, :endpoint, ^distance, nil} =
             Damage.trace(origin, dir, distance, nil, fn {x, _, _}, state ->
               {if(x == Spatial.region_size() * Spatial.micro_resolution(), do: :endpoint), state}
             end)
  end
end
