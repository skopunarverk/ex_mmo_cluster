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
        impact_j: s.toughness_j
      })

    # Hill 曲线在有效能量等于 E50（toughness_j）时饱和度 0.5，单次深度 0.49 → 生命 51。
    assert Body.life(hurt, s) == 51
    assert Body.life(Body.step_thermo(hurt, s, 1, %{@env | natural_heal?: true}), s) > 51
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

  test "人怪共用 Hill 机械外伤曲线，青岚标准工具 1614.43 J 不会一击打满野怪外伤" do
    catalog =
      Path.expand("../../../../../deploy/mobs/qinglan/territories.json", __DIR__)
      |> SceneServer.Mob.Territories.load_file!()
      |> SceneServer.Mob.Territories.species_catalog()

    hit = fn i ->
      %{
        effect_id: i,
        life_generation: 1,
        kind: :impact,
        part: :torso,
        contact_kind: :blunt,
        impact_j: 1614.43
      }
    end

    # 标准 1614.43 J 钝击基准：史莱姆 4 段、灰狼 5 段、野猪 7 段、绯翼幼龙 22 段。
    for {id, expected_hits} <- [
          {"azure_slime", 4},
          {:wolf, 5},
          {:boar, 7},
          {"ember_drake", 22}
        ] do
      s = Species.fetch!(catalog, id)

      {final, count} =
        Enum.reduce_while(1..30, {Body.new(s), 0}, fn i, {b, _} ->
          {:ok, next, _} = Body.apply_effect(b, s, hit.(i))

          if next.status == :dead do
            {:halt, {next, i}}
          else
            {:cont, {next, i}}
          end
        end)

      assert final.status == :dead, "#{id} should die within 30 hits"
      assert count == expected_hits, "#{id} expected #{expected_hits} hits, got #{count}"
    end

    # 苍蓝史莱姆不再携带无真实水量的 aqua_spit，只保留近身轻碰与长前摇短弧扑击。
    slime = Species.fetch!(catalog, "azure_slime")
    refute Map.has_key?(slime.attacks, "aqua_spit")
    assert %{windup_ms: 700, recovery_ms: 900} = slime.attacks["spring_pounce"]
  end
end
