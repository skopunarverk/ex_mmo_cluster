defmodule SceneServer.Atmosphere do
  @moduledoc "场景空气湿度的共同物理量与观察点的光学凝结雾。不会写入天气、水量或热量。"

  @doc "水面 Magnus 饱和水汽压（Alduchov & Eskridge 1996），开尔文输入、千帕输出。"
  def saturation_kpa(k) do
    c = k - 273.15
    0.61094 * :math.exp(17.625 * c / (c + 243.04))
  end

  @doc "由环境水汽分压超过冷端饱和压的比例及距离权重取最强贡献。极端温度仅限光学标定范围。"
  def condensation(sources, %{air_temperature_c: air, relative_humidity: rh}) do
    saturation = saturation_kpa(min(60.0, max(-40.0, air)) + 273.15)

    Enum.reduce(sources, 0.0, fn {temperature_k, weight}, strongest ->
      cold = saturation_kpa(min(333.15, max(233.15, temperature_k)))
      max(strongest, (rh - cold / saturation) * weight)
    end)
  end
end
