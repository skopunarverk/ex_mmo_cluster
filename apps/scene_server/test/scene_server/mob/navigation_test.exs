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
             Navigation.next(
               nil,
               @from,
               goal,
               %{Species.fetch!(:boar) | step_height_m: 0.8},
               env,
               0
             )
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

  test "表面目标模式按步高自动上下台阶，超步高仍拒绝" do
    terrace = fn
      {x, y, z} when x in -2..5 and z in -2..2 and y in -2..5 ->
        cond do
          # x <= 0: 地面 y=1；x in 1..2: 抬升 1 格到 y=2；x >= 3: 再抬升 2 格到 y=4（超 1 格步高）
          x <= 0 -> if(y <= 0, do: :solid, else: :open)
          x in 1..2 -> if(y <= 1, do: :solid, else: :open)
          true -> if(y <= 3, do: :solid, else: :open)
        end

      _ ->
        nil
    end

    env = %{grid_fn: terrace, revision: 1, max_nodes: 128}
    wolf = Species.fetch!(:wolf)

    # 目标合成高度仍写 y=1.0，但实际地表在 y=2.0（+1 格 <= 步高），表面目标模式应自动上阶
    assert {{:ok, {0.5, 2.0, 0.5} = up}, cache} =
             Navigation.next(nil, @from, {2.5, 1.0, 0.5}, wolf, env, 0, match_y: false)

    assert {{:ok, {1.5, 2.0, 0.5} = step_in}, cache} =
             Navigation.next(cache, up, {2.5, 1.0, 0.5}, wolf, env, 100, match_y: false)

    assert {{:ok, {2.5, 2.0, 0.5} = top}, cache} =
             Navigation.next(cache, step_in, {2.5, 1.0, 0.5}, wolf, env, 200, match_y: false)

    # 到达后应保持解析出的真实地表高度 y=2.0，而非回落到输入的 y=1.0
    assert {{:ok, ^top}, _} =
             Navigation.next(cache, top, {2.5, 1.0, 0.5}, wolf, env, 300, match_y: false)

    # 从高台 y=2.0 下到 y=1.0 同样按列解析地表
    assert {{:ok, {1.5, 2.0, 0.5} = pre_drop}, down_cache} =
             Navigation.next(nil, top, {-1.5, 2.0, 0.5}, wolf, env, 0, match_y: false)

    assert {{:ok, {0.5, 2.0, 0.5} = edge}, down_cache} =
             Navigation.next(down_cache, pre_drop, {-1.5, 2.0, 0.5}, wolf, env, 100,
               match_y: false
             )

    assert {{:ok, {0.5, 1.0, 0.5} = landed}, down_cache} =
             Navigation.next(down_cache, edge, {-1.5, 2.0, 0.5}, wolf, env, 200, match_y: false)

    assert {{:ok, {-1.5, 1.0, 0.5}}, _} =
             Navigation.next(down_cache, landed, {-1.5, 2.0, 0.5}, wolf, env, 300, match_y: false)

    # x=3 处垂直高差 2 格超过步高 1，仍返回 :no_path
    assert {:no_path, _} =
             Navigation.next(nil, top, {3.5, 2.0, 0.5}, wolf, env, 0, match_y: false)

    # 同列冷算（cells == []）与同格水平微调后缀复用（match_y: false）都应保持解析地表高度
    assert {{:ok, {2.7, 2.0, 0.5}}, same_col_cache} =
             Navigation.next(nil, top, {2.7, 0.2, 0.5}, wolf, env, 400, match_y: false)

    assert {{:ok, {2.3, 2.0, 0.5}}, _} =
             Navigation.next(same_col_cache, top, {2.3, 0.2, 0.5}, wolf, env, 500, match_y: false)
  end
end
