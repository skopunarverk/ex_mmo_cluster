defmodule SceneServer.Mob.BodyTest do
  use ExUnit.Case, async: true
  alias SceneServer.Mob.{Body, Species}
  @env %{air_k: 293.15, wind_mps: 1.0, external_heat_w: 0.0, natural_heal?: false}

  test "同一生命接纳 65 笔后重投第一笔仍返回原回执，拒绝旧代和即时抹伤" do
    wolf = Species.fetch!(:wolf)

    hit = %{
      kind: :impact,
      part: :torso,
      contact_kind: :blunt,
      impact_j: 1,
      life_generation: 2,
      effect_id: 1
    }

    body = Body.new(wolf, life_generation: 2)

    assert {:error, :stale_life_generation} =
             Body.apply_effect(body, wolf, %{hit | life_generation: 1})

    {:ok, first, receipt} = Body.apply_effect(body, wolf, hit)

    final =
      Enum.reduce(2..65, first, fn id, b ->
        {:ok, next, _} = Body.apply_effect(b, wolf, %{hit | effect_id: id})
        next
      end)

    assert {:duplicate, ^final, ^receipt} = Body.apply_effect(final, wolf, hit)

    assert {:error, :invalid_effect} =
             Body.apply_effect(final, wolf, %{
               kind: :heal,
               heal_trauma: 1,
               effect_id: 66,
               life_generation: 2
             })
  end

  test "同刻 300kJ 分 1、2、10 笔只改变能量，一步后温度、剂量和生命严格一致" do
    for s <- Map.values(Species.all()) do
      results =
        for n <- [1, 2, 10] do
          b =
            Enum.reduce(1..n, Body.new(s), fn i, b ->
              {:ok, next, _} =
                Body.apply_effect(b, s, %{
                  effect_id: i,
                  life_generation: 1,
                  kind: :heat,
                  heat_j: 300_000 / n
                })

              next
            end)

          assert b.burn_dose == 0
          assert Body.life(b, s) == 100
          next = Body.step_thermo(b, s, 0.1, @env)
          assert next.burn_dose > 0
          {Body.skin_k(next, s), next.burn_dose, Body.life(next, s)}
        end

      assert length(Enum.uniq(results)) == 1
    end
  end

  test "抽热造成冻伤减速，半韧性冲击后只能随时间自然恢复" do
    s = Species.fetch!(:wolf)
    b = Body.new(s)

    {:ok, cold, _} =
      Body.apply_effect(b, s, %{effect_id: 1, life_generation: 1, kind: :heat, heat_j: -600_000})

    frozen = Enum.reduce(1..15, cold, fn _, body -> Body.step_thermo(body, s, 1, @env) end)
    assert Body.movement_factor(frozen, s) < 1

    {:ok, hurt, _} =
      Body.apply_effect(b, s, %{
        effect_id: 2,
        life_generation: 1,
        kind: :impact,
        part: :torso,
        contact_kind: :blunt,
        impact_j: 300
      })

    assert Body.life(hurt, s) == 50
    assert Body.life(Body.step_thermo(hurt, s, 1, %{@env | natural_heal?: true}), s) > 50
    assert {:error, :invalid_dt} = Body.step_thermo(b, s, 0, @env)
  end

  test "冲击部位和接触类型均须合法" do
    s = SceneServer.Mob.Species.fetch!(:wolf)

    effect = %{
      kind: :impact,
      part: :torso,
      contact_kind: :blunt,
      impact_j: 10,
      life_generation: 1,
      effect_id: 9
    }

    for e <- [
          Map.delete(effect, :part),
          Map.delete(effect, :contact_kind),
          %{effect | part: :unknown},
          %{effect | contact_kind: :unknown}
        ] do
      assert {:error, :invalid_effect} = Body.apply_effect(Body.new(s), s, e)
    end
  end
end
