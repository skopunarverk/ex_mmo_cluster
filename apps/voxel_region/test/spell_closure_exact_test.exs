defmodule VoxelRegion.SpellClosureExactTest do
  use ExUnit.Case, async: true

  alias VoxelRegion.Magic.{Catalog, Program}
  alias VoxelRegion.World.{Casting, Closure, Projectiles}

  # 复用真实发布的无质量光弹程序样本（speed=30 m/s, 能量 4000 J），确保飞行走廊超过 1 个 L0 region。
  @bolt_hex "020101000700010002000032000000000000010010006401001b0fa001001e7530010001002201002c00"

  defp catalog, do: Catalog.load(Catalog.published_path())

  @tag :corridor_review
  test "检查点与出手按当前眼点到起手冻结面的实际视线装页" do
    key = make_ref()

    actor = %{
      cid: 1,
      player: self(),
      eye: {56.001, 56.0005, 55.999},
      feet: {56.001, 54.5005, 55.999},
      action_key: key
    }

    current = %{actor | eye: {55.999, 56.0005, 56.001}}
    d = 1 / :math.sqrt(3)
    request = %{direction: {d, d, d}}

    effect = %{
      site: {72.0, 71.99950000000001, 71.998},
      normal: {-1.0, 0.0, 0.0},
      target: %{micro: {576, 568, 568}}
    }

    catalog = catalog()
    bytes = Enum.find(catalog.presets, &(&1.id == "scorch")).program
    {:ok, program} = Program.diagnose_ir(bytes, catalog)
    pending = %{actor: actor, request: request, program: program, checked: %{effect: effect}}
    state = %{base_state() | pending_casts: %{1 => pending}}

    for action <- [:check_cast, :authorize_cast] do
      assert {[], keys, []} = Closure.needs(state, {action, key, current, request})
      assert {0, {0, 1, 0}} in keys
      assert {0, {1, 1, 1}} in keys
    end
  end

  @tag :corridor_review
  test "零方向不会把瞄准读取放大成全向射程盒" do
    actor = %{eye: {12, 12, 12}}
    msg = {:quote_cast, actor, %{direction: {0, 0, 0}}, self()}
    assert {[], [{0, {0, 0, 0}}], []} = Closure.needs(base_state(), msg)
  end

  test "视线只取实际穿越的 L0 并集，300 米轴线恰好五页" do
    rays = [{{1, 0, 0}, 300}, {{1, 0, 0}, 64}]
    assert {[], exact, []} = Closure.needs(%{}, {:sight_snapshot, {0.5, 4, 4}, rays})
    assert length(exact) == 5
    assert Enum.sort(exact) == for(x <- 0..4, do: {0, {x, 0, 0}})
  end

  test "报价和起手保留手边、双脚与补偿眼点，排除瞄准反向冷页" do
    state = base_state()
    actor = %{eye: {10, 2, 33}, aim_eyes: [{10, 2, 35}], feet: {10, 64, 33}}
    request = %{action: 1, direction: {0, 0, 1}}

    for msg <- [
          {:quote_cast, actor, %{request | action: 0}, self()},
          {:prepare_cast, make_ref(), actor, request, self()},
          {:spell_intent, actor, request}
        ] do
      assert {[], keys, []} = Closure.needs(state, msg)
      refute {0, {-1, 0, 0}} in keys
      assert {0, {0, -1, 0}} in keys
      assert {0, {0, 0, 1}} in keys
      assert {0, {0, 1, 0}} in keys
    end
  end

  defp base_state do
    c = catalog()

    %{
      magic: c,
      thermal: %{
        config: %{
          "ambient_kelvin" => 293.15,
          "emissivity" => 0.9,
          "environment_w_per_m2_k" => 10.0
        },
        structures: %{}
      },
      climate: nil,
      pending_casts: %{}
    }
  end

  defp bolt_program(c) do
    bytes = Base.decode16!(@bolt_hex, case: :mixed)
    {:ok, prog} = Program.diagnose_ir(bytes, c)
    {bytes, prog}
  end

  test "prepare_cast / quote_cast / spell_intent 只请求精确 L0 施法域页，不做 27 邻页或 L1–L5 膨胀" do
    state = base_state()

    actor = %{
      cid: 1001,
      player: self(),
      eye: {0.5, 10.5, 0.5},
      feet: {0.5, 9.0, 0.5},
      action_key: make_ref()
    }

    request = %{action: 1, direction: {1.0, 0.0, 0.0}, program: <<>>}

    for msg <- [
          {:prepare_cast, actor.action_key, actor, request, self()},
          {:quote_cast, actor, %{request | action: 0}, self()},
          {:spell_intent, actor, request}
        ] do
      assert {expand, exact, []} = Closure.needs(state, msg)
      assert expand == []
      assert exact != []
      assert Enum.all?(exact, &match?({0, _}, &1))
      assert {0, {0, 0, 0}} in exact
    end
  end

  test "独立弹道在无界时读远页，划片后止于交接面" do
    state = base_state()
    {bytes, prog} = bolt_program(state.magic)
    key = make_ref()

    actor = %{
      cid: 1,
      player: self(),
      eye: {1.0, 1.0, 1.0},
      feet: {1.0, 0.0, 1.0},
      action_key: key
    }

    request = %{action: 1, direction: {-1.0, 0.0, 0.0}, program: bytes}
    pending = %{actor: actor, request: request, program: prog}
    state = %{state | pending_casts: %{1 => pending}}
    assert {[], keys, []} = Closure.needs(state, {:authorize_cast, key, actor, request})
    assert {0, {-2, 0, 0}} in keys
    local = Map.put(state, :shard_bounds, VoxelRegion.ShardBounds.new!(rx_min: 0))
    assert {[], clipped, []} = Closure.needs(local, {:authorize_cast, key, actor, request})
    assert Enum.sort(clipped) == for(y <- -1..0, z <- -1..0, do: {0, {0, y, z}})
  end

  test "authorize_cast / check_cast / corridor_keys / residency_dependencies 不膨胀 L1–L5 粗层祖页" do
    state = base_state()
    {bytes, prog} = bolt_program(state.magic)
    key = make_ref()

    actor = %{
      cid: 1001,
      player: self(),
      eye: {1.0, 1.0, 1.0},
      feet: {1.0, 0.0, 1.0},
      action_key: key
    }

    request = %{action: 1, direction: {1.0, 0.0, 0.0}, program: bytes}

    state = %{
      state
      | pending_casts: %{1001 => %{actor: actor, request: request, program: prog}}
    }

    for msg <- [
          {:authorize_cast, key, actor, request},
          {:check_cast, key, actor, request}
        ] do
      assert {expand, exact, []} = Closure.needs(state, msg)
      assert expand == []
      assert Enum.all?(exact, &match?({0, _}, &1))
      assert {0, {0, 0, 0}} in exact
      assert {0, {1, 0, 0}} in exact
      assert {0, {2, 0, 0}} in exact
    end

    assert {:ok, {res_expand, res_exact, []}} = Casting.residency_dependencies(state)
    assert res_expand == []
    assert Enum.all?(res_exact, &match?({0, _}, &1))
    assert {0, {2, 0, 0}} in res_exact

    corridor =
      Projectiles.corridor_keys(%{
        starts: [{1.5, 1.0, 1.0}],
        velocity: {30.0, 0.0, 0.0},
        massless: true,
        horizon_s: 5.0
      })

    assert Enum.all?(corridor, &match?({0, _}, &1))
    assert {0, {2, 0, 0}} in corridor
  end
end
