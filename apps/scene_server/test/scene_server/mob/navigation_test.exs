defmodule SceneServer.Mob.NavigationTest do
  use ExUnit.Case, async: true
  alias SceneServer.Mob.{Body, Navigation, Species}
  @moduletag :t0
  @from {0.5, 1.0, 0.5}
  @goal {4.5, 1.0, 0.5}

  defp grid({x, y, z}) when x in 0..5 and z in -2..2 and y in 0..5 do
    if y == 0 or (x == 2 and z == 0 and y <= 2), do: :solid, else: :open
  end

  defp grid(_), do: nil

  defp route(cache, goal, ms, opts) do
    env = Map.merge(%{grid_fn: &grid/1, revision: 1, max_nodes: 128}, opts)
    Navigation.next(cache, @from, goal, Species.fetch!(:wolf), env, ms)
  end

  test "绕过两格墙，拒绝直接登顶，预算耗尽可重试" do
    assert {{:ok, {_, 1.0, z}}, _} = route(nil, @goal, 0, %{})
    assert abs(z - 0.5) >= 1
    assert {:no_path, _} = route(nil, {2.5, 3.0, 0.5}, 0, %{})
    assert {{:unavailable, :search_limit}, cache} = route(nil, @goal, 0, %{max_nodes: 1})
    assert {{:ok, _}, _} = route(cache, @goal, 500, %{})
  end

  test "复用剩余路径，目标跨格后按间隔重算，碰撞变化不得沿旧路径走" do
    assert {result, cache} = route(nil, @goal, 0, %{})
    no_read = %{grid_fn: fn _ -> flunk("重复寻路") end}
    assert {^result, ^cache} = route(cache, @goal, 500, no_read)
    goal = {0.5, 1.0, 2.5}
    assert {{:unavailable, :throttled}, _} = route(cache, goal, 100, no_read)
    assert {{:ok, ^goal}, _} = route(cache, goal, 500, %{})
    assert {:no_path, _} = route(cache, @goal, 500, %{revision: 2, grid_fn: fn _ -> nil end})
  end

  test "跨层先抬脚后横移，步高不足拒绝攀爬" do
    step = fn
      {1, 1, 0} -> :solid
      cell -> grid(cell)
    end

    goal = {1.5, 2.0, 0.5}
    env = %{grid_fn: step, revision: 1, max_nodes: 128}
    assert {{:ok, {0.5, 2.0, 0.5} = up}, cache} = route(nil, goal, 0, env)
    assert {{:ok, ^goal}, _} = Navigation.next(cache, up, goal, Species.fetch!(:wolf), env, 100)
    assert {:no_path, _} =
             Navigation.next(nil, @from, goal, %{Species.fetch!(:boar) | step_height_m: 0.8}, env, 0)
  end

  test "四足按整体响应，直立者区分高度，锐击放大" do
    delta = fn id, part, kind ->
      s = Species.fetch!(id)

      {:ok, _, r} =
        Body.apply_effect(Body.new(s), s, %{
          kind: :impact,
          impact_j: 600,
          contact_kind: kind,
          part: part,
          effect_id: 1,
          life_generation: 1
        })

      r.applied_delta
    end

    for id <- [:deer, :wolf, :boar] do
      assert delta.(id, :head, :blunt) == delta.(id, :legs, :blunt)
    end

    # 灰狼 E50=1200，600 J 锐击（×1.5 = 900 J）走与玩家 Body 共用的 Hill 曲线。
    {_, expected_sharp} = SceneServer.Body.mechanical_hill_depth(900.0, 1200.0)
    assert_in_delta delta.(:wolf, :torso, :sharp), expected_sharp, 1.0e-6
    assert delta.(:wolf, :torso, :sharp) > delta.(:wolf, :torso, :blunt)
    assert delta.(:arcanist, :head, :blunt) > delta.(:arcanist, :torso, :blunt)
    assert delta.(:arcanist, :torso, :blunt) > delta.(:arcanist, :legs, :blunt)
  end

  test "同格横移复用已批准的格路径，重新拉直但不重跑节点搜索" do
    goal = {0.5, 1.0, 2.1}
    assert {{:ok, ^goal}, cache} = route(nil, goal, 0, %{})
    moved = {0.5, 1.0, 2.4}
    assert {{:ok, ^moved}, _} = route(cache, moved, 100, %{max_nodes: 1})
    # 原样例的 z=2.9 加狼半径后超出已知网格，冷算需要先到前一格。
    edge = {0.5, 1.0, 2.9}
    assert {{:ok, {0.5, 1.0, 1.5} = point}, _} = route(nil, edge, 100, %{})
    assert {{:ok, ^point}, _} = route(cache, edge, 100, %{max_nodes: 1})
  end

  defp side_wall({2, 1, 1}), do: :solid
  defp side_wall({_, y, _}), do: if(y == 0, do: :solid, else: :open)

  test "同格横移靠墙后，缓存与冷算都必须先走安全格心" do
    opts = %{grid_fn: &side_wall/1}
    assert {{:ok, @goal}, cache} = route(nil, @goal, 0, opts)
    moved = {4.5, 1.0, 0.98}
    assert {{:ok, {3.5, 1.0, 0.5} = point}, _} = route(nil, moved, 100, opts)
    assert {{:ok, ^point}, _} = route(cache, moved, 100, opts)
  end

  test "同格目标悬空时，缓存与冷算都取站立格脚高" do
    opts = %{grid_fn: &side_wall/1}
    assert {{:ok, @goal}, cache} = route(nil, @goal, 0, opts)
    lifted = {4.5, 1.8, 0.5}
    assert {{:ok, @goal}, _} = route(nil, lifted, 100, opts)
    assert {{:ok, @goal}, _} = route(cache, lifted, 100, opts)
  end
end
