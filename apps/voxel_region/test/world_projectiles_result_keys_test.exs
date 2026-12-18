defmodule VoxelRegion.World.ProjectilesResultKeysTest do
  @moduledoc "只测试：Projectiles.result_keys/2 对 5 元本地采样与 6 元带候选后端采样返回同一页集合；不启动 World 或数据库。"
  use ExUnit.Case, async: true
  @moduletag :t0

  alias VoxelRegion.World.Projectiles

  test "6 元带候选 :sample 与 5 元本地 :sample 返回相同弦段页集合，过期 from 被忽略" do
    # 起点位于 region {0, 0, 0}，沿 +X 100 m/s 无重力飞行 0.8 s（x: 10.0 -> 90.0，跨越 L0 region 边界）。
    body = %{
      origin: {10.0, 4.0, 4.0},
      velocity: {100.0, 0.0, 0.0},
      massless: true,
      flight: %{age_s: 0.0}
    }

    state = %{thermal: %{structures: %{42 => %{body: body}}}}

    five_tuple = [{42, 0.0, {:sample, 0.8, nil, nil, 1_000_000}}]
    six_tuple = [{42, 0.0, {:sample, 0.8, %{cid: 1}, nil, 1_000_000, [%{id: 2}]}}]
    stale_from = [{42, 0.2, {:sample, 0.8, %{cid: 1}, nil, 1_000_000, []}}]

    keys_five = Projectiles.result_keys(state, five_tuple)
    keys_six = Projectiles.result_keys(state, six_tuple)

    assert length(keys_five) >= 2
    assert {0, {0, 0, 0}} in keys_five
    assert keys_six == keys_five
    assert Projectiles.result_keys(state, stale_from) == []
  end
end
