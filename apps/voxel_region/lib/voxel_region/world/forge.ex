defmodule VoxelRegion.World.Forge do
  @moduledoc """
  铜镐单件热锻。World 持有按上坯顺序排列的在场工件；热拍内温度随原生域推进，
  只有热事务成功后才交付进度。结束后由原制作事务一次性消费完成结果。
  """
  require Logger
  alias VoxelRegion.{Circuit, Damage, ThermalDomain, ThermalGeometry}
  alias VoxelRegion.Magic.Semblance
  alias VoxelRegion.World.Canonical

  @copper 24
  @width 0.5

  @doc "只有铜镐头走实际热接触，其他配方仍按目录读条。"
  def windup(%{design: %{code: "copper_pick"}, slots: [{"head", @copper}]}), do: :forge
  def windup(plan), do: plan.design.craft_s

  @doc "按角色和区域只读投影最后一次成功热提交，不暴露动作键或进程。"
  def snapshot(jobs, characters, in_box) do
    for j <- jobs, j.cid in characters, in_box.(j.cell), do: reading(j)
  end

  defp reading(j) do
    %{
      cid: j.cid,
      cell: j.cell,
      item_id: j.item,
      temperature_kelvin: j.temp,
      min_kelvin: j.limit,
      work_ms: j.work,
      required_ms: j.required
    }
  end

  @doc "接纳一件工件，复用制作入口的选材、空间和核心身份。"
  def start(state, key, actor, plan) do
    with :forge <- windup(plan),
         true <- plan.count == 1 || {:error, :invalid_count},
         cell = Damage.macro(plan.target),
         false <- Enum.any?(state.forges, &(&1.cell == cell or &1.key == key)) do
      mat = state.properties.materials[@copper]
      host = state.properties.materials[plan.target.material]
      volume = hd(plan.design.slots).units / Canonical.liquid_capacity(state)
      area = @width * @width
      body = %{shape: 1, half: {@width / 2, volume / (2 * area), @width / 2}}
      k = mat["thermal_conductivity"] * 1.0
      config = state.thermal.config

      emissivity =
        if VoxelRegion.ThermalRadiation.enabled?(config), do: config["emissivity"], else: 0.0

      {_, sky} = Semblance.radiation(body, emissivity, area)
      ambient = Canonical.ambient_at(state, cell) * 1.0

      job = %{
        key: key,
        player: actor.player,
        monitor: Process.monitor(actor.player),
        cid: actor.cid,
        cell: cell,
        target: plan.target,
        item: plan.design.item_id,
        body: body,
        k: k,
        capacity: mat["heat_capacity_per_macro"] * volume,
        sky: sky,
        area: area,
        g: Semblance.conductance(body, 1, k, host["thermal_conductivity"], 0.5, area),
        temp: ambient,
        ambient: ambient,
        limit: plan.design.station.min_kelvin,
        work: 0,
        required: round(plan.design.craft_s * 1000)
      }

      Logger.info(
        "voxel_forge event=start cid=#{job.cid} cell=#{inspect(cell)} key=#{inspect(key)}"
      )

      {:ok, %{state | forges: state.forges ++ [job]}}
    else
      {:error, _} = error -> error
      true -> {:error, :station_busy}
      _ -> {:error, :invalid_item}
    end
  end

  @doc "把未能完成的热锻原因交给原动作。"
  def reject(player, key, reason) do
    Logger.warning("voxel_forge event=rejected key=#{inspect(key)} reason=#{inspect(reason)}")
    send(player, {:forge_ready, key, {:error, reason}})
  end

  @doc "撤掉原动作，包括热拍内部尚未提交的接触。"
  def cancel(state, key) do
    {removed, keep} = Enum.split_with(state.forges, &(&1.key == key))
    for j <- removed, do: Process.demonitor(j.monitor, [:flush])
    state = %{state | forges: keep}

    if state.thermal_run do
      update_in(state.thermal_run.forges, &Enum.reject(&1, fn j -> j.key == key end))
    else
      state
    end
  end

  @doc "角色进程退出，回收它持有的台位。"
  def down(state, pid),
    do:
      Enum.reduce(state.forges, state, fn j, s ->
        if j.player == pid, do: cancel(s, j.key), else: s
      end)

  @doc "热模拟无法继续时结束在场工件。"
  def stop_all(state, reason) do
    Enum.reduce(state.forges, state, fn j, s ->
      if j.work < j.required, do: reject(j.player, j.key, reason)
      cancel(s, j.key)
    end)
  end

  @doc "提交只取走已完成的动作。过早或重复提交没有发件权。"
  def take_ready(state, nil), do: {nil, state}

  def take_ready(state, key) do
    case Enum.find(state.forges, &(&1.key == key and &1.work >= &1.required)) do
      nil -> {nil, state}
      job -> {job, cancel(state, key)}
    end
  end

  @doc "热锻只交付给同一角色、原台、原产品一次。"
  def authorize(job, plan, actor) do
    cond do
      windup(plan) != :forge ->
        :ok

      job == nil or job.cid != actor.cid or job.player != actor.player or
        job.item != plan.design.item_id or plan.count != 1 ->
        {:error, :forge_required}

      not Canonical.same_target?(job.target, plan.target) ->
        {:error, :invalid_station}

      true ->
        :ok
    end
  end

  @doc "按上坯顺序将有效接触追加到结构、身体之后。"
  def terms([], _, _, radiation), do: {[], [], [], [], radiation}

  def terms(jobs, domain, first, {pairs, sky}) do
    positions = ThermalDomain.positions(domain, Enum.map(jobs, &ThermalGeometry.key(&1.target)))

    contacts =
      for j <- jobs,
          k = ThermalGeometry.key(j.target),
          pos = positions[k],
          Canonical.same_target?(domain.table[k].target, j.target),
          do: {j, pos}

    nodes = for {j, _} <- contacts, do: Semblance.node(j.body, j.temp, j.capacity, j.k, j.area)
    edges = for {{j, pos}, i} <- Enum.with_index(contacts, first), do: {pos, i, j.g}
    open = for {{j, _}, i} <- Enum.with_index(contacts, first), j.sky > 0, do: {i, j.sky}
    {contacts, nodes, edges, for({j, _} <- contacts, do: j.ambient), {pairs, open ++ sky}}
  end

  @doc "原生内核子步只推进温度与净显热，不计锤数。"
  def exchange(contacts, results) do
    Enum.zip(contacts, results)
    |> Enum.map_reduce(0.0, fn {{j, _}, {t, _, _}}, q ->
      {%{j | temp: t}, q + j.capacity * (t - j.temp)}
    end)
  end

  @doc "以成功提交的半秒区间结算。失去原宿主时退台，不转接替换物。"
  def committed(state, [], _) when state.forges == [], do: state

  def committed(state, stepped, ms) do
    temps = Map.new(stepped, &{&1.key, &1.temp})

    jobs =
      Enum.flat_map(state.forges, fn j ->
        cond do
          j.work >= j.required ->
            [j]

          not Map.has_key?(temps, j.key) ->
            Process.demonitor(j.monitor, [:flush])
            reject(j.player, j.key, :invalid_station)
            []

          true ->
            t = temps[j.key]

            work =
              if j.temp >= j.limit and t >= j.limit,
                do: min(j.work + ms, j.required),
                else: j.work

            next = %{j | temp: t, work: work}

            # 同一热拍的最后一条进度先于放行。资产成功仍由制作回执裁定。
            station = Circuit.temperature(state.damage, state.thermal.config, j.target)
            send(j.player, {:forge_progress, j.key, reading(next), station, state.seq})

            if work >= j.required do
              Logger.info(
                "voxel_forge event=ready cid=#{j.cid} key=#{inspect(j.key)} cell=#{inspect(j.cell)} blank_k=#{t} work_ms=#{work} seq=#{state.seq}"
              )

              send(j.player, {:forge_ready, j.key, :ok})
            end

            [next]
        end
      end)

    %{state | forges: jobs}
  end
end
