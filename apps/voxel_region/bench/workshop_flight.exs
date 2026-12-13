Code.require_file("workshop_design.exs", __DIR__)

defmodule VoxelRegion.WorkshopFlight do
  @moduledoc """
  只测试。固定承载场和有限施法预算下的始发、自由飞行与首次触地。
  输入只有玩家的局部布局，坐标、价格、承载反力、运动和失效均在服务端计算。
  每次复算都是新的试验，完全不读写在线世界。
  """

  alias VoxelRegion.{CoupledAssembly, RigidMotion, WorkshopDesign}
  alias VoxelRegion.Magic.Structure

  @tick_count 24
  @substeps 50
  @dt Structure.tick_ms() / 1000 / @substeps

  @doc "每一帧按时间、世界质心、wxyz 旋转、剩余运转储能（J）排列。"
  def run(request, properties, catalog, opts \\ [])

  def run(%{"mode" => "mechanism"} = request, properties, catalog, _opts) do
    with {:ok, d} <- WorkshopDesign.compile(request, properties, catalog),
         do: VoxelRegion.WorkshopMechanism.run(d, catalog)
  end

  def run(request, properties, catalog, opts) do
    initial_mj = round(catalog.caster.capacity_j * 1000)

    with {:ok, layout, stop} <- controls(request, opts),
         {:ok, design} <- WorkshopDesign.compile(layout, properties, catalog),
         {:ok, supports} <- foundation(properties),
         {:ok, start} <-
           CoupledAssembly.start(design.assembly, design.mounts, supports, catalog, initial_mj) do
      initial = %{
        state: start,
        frames: [frame(start, 0.0)],
        status: nil,
        elapsed: 0.0,
        released_j: 0.0,
        peak_rise_m: 0.0,
        min_clearance_m: 0.0,
        start_j: CoupledAssembly.energy_j(start),
        max_abs_residual_j: 0.0
      }

      result =
        if elem(start.load.force_n, 1) <= 0 do
          %{initial | status: "grounded"}
        else
          simulate(initial, stop)
        end

      end_state = result.state

      {:ok,
       %{
         status: result.status || finish(end_state),
         mass_kg: design.assembly.mass_kg,
         center_m: Tuple.to_list(design.assembly.center_m),
         prefab_id: Base.encode16(design.prefab_id, case: :lower),
         peak_rise_m: result.peak_rise_m,
         min_clearance_m: result.min_clearance_m,
         initial_mj: initial_mj,
         bank_mj: end_state.bank_mj,
         construction_mj: initial_mj - start.bank_mj,
         startup_mj: Enum.sum_by(start.mounts, & &1.startup_mj),
         active_units: length(end_state.mounts),
         max_abs_residual_j: result.max_abs_residual_j,
         heat_j: end_state.heat_j,
         released_j: result.released_j,
         impact_j:
           if(result.status == "landed",
             do: RigidMotion.energy_j(end_state.motion, end_state.body),
             else: 0.0
           ),
         frames: Enum.reverse(result.frames)
       }}
    end
  end

  defp controls(%{"shutdown" => true} = req, _opts) do
    {:ok, Map.delete(req, "shutdown"), div(5000, Structure.tick_ms()) + 1}
  end

  defp controls(%{"shutdown" => false} = req, _opts), do: {:ok, Map.delete(req, "shutdown"), nil}
  defp controls(%{"shutdown" => _}, _opts), do: {:error, :invalid_request}
  defp controls(req, opts), do: {:ok, req, opts[:shutdown_tick]}

  # 校验场铺 8×8 个固定石质支点。位置完全独立于挂点和玩家的构造。
  defp foundation(properties) do
    case properties.materials[11]["density_kg_m3"] do
      kg when is_number(kg) and kg > 0 ->
        {:ok,
         for(
           x <- 0..14//2,
           z <- 0..14//2,
           do: %{position_m: {x + 0.5, -0.8, z + 0.5}, mass_kg: kg}
         )}

      _ ->
        {:error, {:missing_density, 11}}
    end
  end

  defp simulate(initial, stop) do
    Enum.reduce_while(1..@tick_count, initial, fn tick, acc ->
      isolation = if tick == stop, do: Enum.map(acc.state.mounts, & &1.key), else: []
      {s, bill} = CoupledAssembly.tick(acc.state, feed_w: 500, isolate: isolation)
      ready = %{acc | state: s, released_j: acc.released_j + bill.released_j}

      last =
        Enum.reduce_while(1..@substeps, ready, fn i, a ->
          next = move(a, (tick - 1) * @substeps + i)
          if next.status, do: {:halt, next}, else: {:cont, next}
        end)

      # 倾侧使第一步即触地时，未开始运动，保留建场状态并撤销本拍试算。
      case last.status do
        "grounded" -> {:halt, %{initial | status: "grounded"}}
        nil -> {:cont, last}
        _ -> {:halt, last}
      end
    end)
  end

  defp move(acc, index) do
    candidate = CoupledAssembly.advance(acc.state, @dt)

    gap = clearance(candidate)

    {s, t, status} =
      cond do
        gap < 0 and index == 1 ->
          {acc.state, 0.0, "grounded"}

        gap < 0 ->
          {dt, state} = touchdown(acc.state)
          {state, acc.elapsed + dt, "landed"}

        true ->
          {candidate, index * @dt, nil}
      end

    y = elem(s.motion.position_m, 1) - elem(s.body.center_m, 1)
    error = abs(CoupledAssembly.energy_j(s) + s.heat_j + acc.released_j - acc.start_j)
    status = if error > max(0.1, abs(acc.start_j) * 0.0001), do: "limit", else: status

    frames =
      if t > acc.elapsed and (rem(index, 2) == 0 or status != nil),
        do: [frame(s, t) | acc.frames],
        else: acc.frames

    %{
      acc
      | state: s,
        frames: frames,
        status: status,
        elapsed: t,
        peak_rise_m: max(acc.peak_rise_m, y),
        min_clearance_m: min(acc.min_clearance_m, if(gap < 0, do: clearance(s), else: gap)),
        max_abs_residual_j: max(error, acc.max_abs_residual_j)
    }
  end

  # 在发生穿越的一步内求最后一个未穿过地面的时刻，保留触地前的全部动能。
  defp touchdown(s) do
    {time, _, state} =
      Enum.reduce(1..24, {0.0, @dt, s}, fn _, {lo, hi, last} ->
        mid = (lo + hi) / 2
        test = CoupledAssembly.advance(s, mid)
        if clearance(test) >= 0, do: {mid, hi, test}, else: {lo, mid, last}
      end)

    {time, state}
  end

  defp clearance(%{body: body, motion: m}) do
    # 旋转后每个立方体在竖轴的投影半长，取全部实心格最低点。
    {cx, cy, cz} = body.center_m
    h = elem(m.position_m, 1)

    [a, b, c] =
      for axis <- [{1, 0, 0}, {0, 1, 0}, {0, 0, 1}],
          do: elem(RigidMotion.point(m, axis).position_m, 1) - h

    span = (abs(a) + abs(b) + abs(c)) / 2

    Enum.reduce(body.cells, :infinity, fn
      %{size_m: size, position_m: {x, y, z}}, min_y when size > 0 ->
        min(min_y, h + a * (x - cx) + b * (y - cy) + c * (z - cz) - size * span)

      _, min_y ->
        min_y
    end)
  end

  defp finish(s) do
    slow = fn {x, y, z} -> x * x + y * y + z * z < 1.0e-6 end

    if slow.(s.motion.velocity_m_s) and slow.(s.motion.omega_rad_s) and
         slow.(s.load.force_n |> scale(1 / s.body.mass_kg)), do: "settled", else: "flying"
  end

  defp scale({x, y, z}, a), do: {a * x, a * y, a * z}

  defp frame(s, t) do
    {x, y, z} = s.motion.position_m
    {w, a, b, c} = s.motion.rotation
    [t, x, y, z, w, a, b, c, Enum.sum_by(s.mounts, & &1.drive.e_op_mj) / 1000]
  end
end
