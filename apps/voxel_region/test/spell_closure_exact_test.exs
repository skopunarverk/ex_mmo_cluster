defmodule VoxelRegion.SpellClosureExactTest do
  use ExUnit.Case, async: true

  alias VoxelRegion.Magic.{Catalog, Program}
  alias VoxelRegion.World.{Casting, Closure, Projectiles}

  # 复用真实发布的无质量光弹程序样本（speed=30 m/s, 能量 4000 J），确保飞行走廊超过 1 个 L0 region。
  @bolt_hex "020101000700010002000032000000000000010010006401001b0fa001001e7530010001002201002c00"

  defp catalog, do: Catalog.load(Catalog.published_path())

  defp base_state do
    c = catalog()

    %{
      magic: c,
      thermal: %{
        config: %{"ambient_kelvin" => 293.15, "emissivity" => 0.9, "environment_w_per_m2_k" => 10.0},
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
    actor = %{cid: 1001, player: self(), eye: {0.5, 10.5, 0.5}, feet: {0.5, 9.0, 0.5}, action_key: make_ref()}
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

  test "authorize_cast / check_cast / corridor_keys / residency_dependencies 不膨胀 L1–L5 粗层祖页" do
    state = base_state()
    {bytes, prog} = bolt_program(state.magic)
    key = make_ref()
    actor = %{cid: 1001, player: self(), eye: {1.0, 1.0, 1.0}, feet: {1.0, 0.0, 1.0}, action_key: key}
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
