defmodule VoxelRegion.VerticalMotion do
  @moduledoc """
  竖直导轨上的单自由度离散梯度步进。Y 向上，使用 m、s、kg、N、J。

  外部恒力和重力由调用端合计为向下的 down_n。场只读同一时刻的固定环境，
  按高度和速度给出总竖向力、势能和阻尼热功率。零速时场力等于势能的负梯度，
  速度引起的附加力与速度的乘积等于负热功率。一步内质量和场参数固定。
  """

  @type response :: %{force_n: number(), potential_j: number(), heat_w: number()}

  @type sampler :: (number(), number() -> response())

  @doc """
  从 {高度, 速度} 推进 dt_s，返回 {新高度, 新速度, 本步阻尼热量}。
  隐式中点速度以固定点迭代求取，步长过大无法收敛时显式失败。
  """
  @spec step({number(), number()}, number(), number(), number(), sampler) ::
          {float(), float(), float()}
  def step({y, v}, mass_kg, down_n, dt_s, sample)
      when is_number(mass_kg) and mass_kg > 0 and is_number(dt_s) and dt_s > 0 do
    u0 = sample.(y, 0.0).potential_j
    half_step = dt_s / (2 * mass_kg)

    result =
      Enum.reduce_while(1..32, v, fn _, mid_v ->
        dy = dt_s * mid_v
        mid_y = y + dy / 2
        moving = sample.(mid_y, mid_v)

        # 保守力用两端势差，耗散力取中点。短位移用中点力避免相近数相减。
        force =
          if abs(dy) < 1.0e-6 do
            moving.force_n
          else
            conservative = (u0 - sample.(y + dy, 0.0).potential_j) / dy
            conservative + (moving.force_n - sample.(mid_y, 0.0).force_n)
          end

        next = v + half_step * (force - down_n)

        if abs(next - mid_v) <= 1.0e-11 do
          {:halt, {y + dy, 2.0 * mid_v - v, dt_s * moving.heat_w}}
        else
          {:cont, next}
        end
      end)

    case result do
      {_, _, _} -> result
      _ -> raise ArithmeticError, "竖直步进未收敛，需缩短时间步"
    end
  end

  def step(_, _, _, _, _), do: raise(ArgumentError, "质量与时间步长必须为正")
end
