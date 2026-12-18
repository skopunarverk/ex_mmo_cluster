defmodule SceneServer.Body.BurnMonotonicTest do
  use ExUnit.Case, async: true

  alias SceneServer.Body

  @c 273.15

  test "烧伤慢性压低深度按 1/2/3 度严格单调递增（5% / 10% / 15%）" do
    d1 = Body.chronic_depth(:burn, 1)
    d2 = Body.chronic_depth(:burn, 2)
    d3 = Body.chronic_depth(:burn, 3)

    assert_in_delta d1, 0.05, 1.0e-9
    assert_in_delta d2, 0.10, 1.0e-9
    assert_in_delta d3, 0.15, 1.0e-9
    assert d1 < d2 and d2 < d3

    # 压满急性期后循环与相干度系数随之单调下降
    f1 = Body.coherence_factor(%{Body.new() | burn_dose_s: 1.0, burn_age_s: 30.0})
    f2 = Body.coherence_factor(%{Body.new() | burn_dose_s: 2.5, burn_age_s: 30.0})
    f3 = Body.coherence_factor(%{Body.new() | burn_dose_s: 5.0, burn_age_s: 30.0})
    assert_in_delta f1, 0.95, 1.0e-9
    assert_in_delta f2, 0.90, 1.0e-9
    assert_in_delta f3, 0.85, 1.0e-9
  end

  test "组织温度 44°C / 60°C 区间划分与单向上跨提醒（降温与同区不重复触发）" do
    normal = %{Body.new() | tissue_k: 43.9 + @c}
    onset_low = %{Body.new() | tissue_k: 44.0 + @c}
    onset_high = %{Body.new() | tissue_k: 59.9 + @c}
    scalding = %{Body.new() | tissue_k: 60.0 + @c}

    assert Body.tissue_heat_zone(normal) == :normal
    assert Body.tissue_heat_zone(onset_low) == :burn_onset
    assert Body.tissue_heat_zone(onset_high) == :burn_onset
    assert Body.tissue_heat_zone(scalding) == :scalding

    assert Body.heat_crossing(normal, onset_low) == :burn_onset
    assert Body.heat_crossing(onset_low, onset_high) == nil
    assert Body.heat_crossing(onset_high, scalding) == :scalding
    assert Body.heat_crossing(normal, scalding) == :scalding
    assert Body.heat_crossing(scalding, onset_low) == nil
    assert Body.heat_crossing(onset_low, normal) == nil
  end
end
