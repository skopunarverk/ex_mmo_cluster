defmodule SceneServer.Mob.ThreatTest do
  use ExUnit.Case, async: true
  alias SceneServer.Mob.{Threat, Species}
  @a {1, 1, 1}
  @b {2, 1, 1}
  @c {3, 1, 1}

  test "按每个候选的距离先筛后选，近战 115 不被远程 125 遮蔽，等于门槛不切换" do
    s = Species.fetch!(:wolf)
    alive = %{@a => %{distance_m: 1}, @b => %{distance_m: 2}, @c => %{distance_m: 10}}
    t = Threat.add_damage_threat(Threat.new(), @a, 100, {1, 0, 0}, 0)
    current = Threat.tick(t, s, alive, 0, 0.1)

    for {melee, ranged, expected} <- [{115, 125, @b}, {110, 130, @a}, {115, 131, @c}] do
      rivals =
        current
        |> Threat.add_damage_threat(@b, melee, {2, 0, 0}, 1000)
        |> Threat.add_damage_threat(@c, ranged, {10, 0, 0}, 1000)

      early = Threat.tick(rivals, s, alive, 1000, 0.1)
      assert early.current_target == @a
      later = Threat.tick(early, s, alive, 1600, 0.1)
      assert later.current_target == expected
      lost = Threat.tick(later, s, %{{1, 1, 2} => %{distance_m: 1}}, 1700, 0.1)
      refute Threat.engaged?(lost)
      assert lost.current_target == nil
    end
  end

  test "视锥、遮挡、雾及背后噪声影响感知" do
    s = Species.fetch!(:wolf)

    obs = %{
      key: @a,
      pos: {8, 0, 0},
      distance_m: 8,
      noise_level: 0,
      occluded?: false,
      visibility: 1,
      hostile?: true
    }

    sense = fn o ->
      Threat.sense(Threat.new(), s, {0, 0, 0}, 0, %{@a => o}, 0, 0.5) |> Threat.max_awareness()
    end

    assert sense.(obs) > sense.(%{obs | visibility: 0.5})
    assert sense.(%{obs | occluded?: true}) == 0
    behind = %{obs | pos: {-8, 0, 0}}
    assert sense.(behind) == 0
    assert sense.(%{behind | noise_level: 1}) > 0
    assert {:error, :invalid_amount} = Threat.add_damage_threat(Threat.new(), @a, 0, {1, 0, 0}, 0)
  end
end
