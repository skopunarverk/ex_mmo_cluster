defmodule VoxelRegion.World.ReactionSupply do
  @moduledoc """
  全局系统功能：把材料定义的反应需求接到接触面和短程通路。
  同一批受料观察同一份几何，按调用顺序共享递减的库存。结果交给热提交一次落盘。
  """
  alias VoxelRegion.{
    Combustion,
    Damage,
    Passage,
    Protection,
    ThermalGeometry,
    Transform
  }

  alias VoxelRegion.World.{Canonical, Pages, PassageGeometry}

  @micro VoxelRegion.Spatial.micro_resolution()
  @budget 4
  @loss_per_cost 0.05

  # 工具查询的只读说明，普通热提交不计算方向码和附加消耗基点。
  @status %{
    heat: 0,
    direct: 1,
    passage: 2,
    unlit: 3,
    reserved: 4,
    short: 5,
    disconnected: 6,
    unknown: 7,
    partial: 8,
    direct_short: 9
  }

  @doc """
  在准星实际命中的可转化材料上试算单格需求。与结算共用查路、预留和扣量判定，
  不要求已达温，丢弃所有试算扣量。只有请求者的回复携带结果。
  """
  def preview(%{thermal: nil} = state, target), do: {target, state}

  def preview(state, %{granularity: g} = target) when g in [0, 2] do
    material = state.properties.materials[target.material]

    if Transform.enabled?(material) do
      # 工具返回构件耐久身份。微格的热身份独立，以命中坐标和出生代查表。
      row = if g == 2, do: %{target | granularity: 1}, else: target
      thermal = Map.get(state.damage, Damage.key(row), %{})

      temperature =
        Map.get_lazy(thermal, :temperature_kelvin, fn ->
          Canonical.ambient_at(state, Damage.macro(row))
        end)

      {result, state, {status, route}} = draw(state, row, material, volume(state, row), :preview)

      extra =
        case result do
          {:ok, _, _, paid, loss} when status == :passage -> round(10_000 * loss / (paid - loss))
          _ -> 0
        end

      preview = %{
        status: Map.fetch!(@status, status),
        temperature_kelvin: temperature,
        extra_bp: extra,
        steps: steps(row, route)
      }

      {Map.put(target, :reaction_preview, preview), state}
    else
      {target, state}
    end
  end

  def preview(state, target), do: {target, state}

  defp volume(state, row),
    do: Damage.volume(row.granularity) * Canonical.finite_volume(state, row)

  defp steps(_, nil), do: []

  defp steps(row, %{path: path, endpoint: endpoint}) do
    origin = PassageGeometry.origin(row)

    Enum.zip_with([origin | path], path ++ [endpoint], fn {x, y, z}, {a, b, c} ->
      case {a - x, b - y, c - z} do
        {1, 0, 0} -> 1
        {-1, 0, 0} -> 2
        {0, 1, 0} -> 3
        {0, -1, 0} -> 4
        {0, 0, 1} -> 5
        {0, 0, -1} -> 6
      end
    end)
  end

  @doc "按热提交的稳定键序拟定完整反应。返回已支付的受料、供料末态与临时世界，未足量的需求不扣账。"
  def plan(state, due) do
    {ready, {carried, state}} =
      Enum.flat_map_reduce(due, {%{}, state}, fn {_, row}, {carried, s} ->
        volume = volume(s, row)
        {result, s, _} = draw(s, row, s.properties.materials[row.material], volume, :commit)

        case result do
          :insufficient ->
            {[], {carried, s}}

          {:ok, taken, initialized, paid, loss} ->
            payments = Map.new(taken, &{Damage.key(&1), &1})
            ready = %{row: row, volume: volume, initialized: initialized, paid: paid, loss: loss}

            {[ready],
             {Map.merge(carried, payments), %{s | damage: Map.merge(s.damage, payments)}}}
        end
      end)

    {ready, carried, state}
  end

  defp draw(state, row, %{"transform_reductant_material_id" => id} = material, volume, mode) do
    need = Transform.reductant_j(material, volume, state.properties.materials[id])
    {targets, state} = contacts(state, row, &(&1 == id))

    case targets do
      :unknown ->
        {:insufficient, state, {:unknown, nil}}

      _ ->
        case contact_rows(state, targets) do
          [] ->
            through_passage(state, row, id, need, mode)

          rows ->
            result = direct(rows, need)
            status = if result == :insufficient, do: :direct_short, else: :direct
            {result, state, {status, nil}}
        end
    end
  end

  # 只声明温度的转化不做任何空间查询。
  defp draw(state, _, _, _, _), do: {{:ok, [], 0.0, 0.0, 0.0}, state, {:heat, nil}}

  defp contact_rows(state, targets) do
    for {key, target} <- Enum.sort(targets),
        row = Map.get_lazy(state.damage, key, fn -> Canonical.property_state(state, target) end),
        row.hp > 0 and not Combustion.exhausted?(row) do
      material = state.properties.materials[target.material]
      capacity = Combustion.capacity_j(material, Canonical.combustion_volume(state, target))
      {not Map.has_key?(row, :remaining_fuel_j), Map.put_new(row, :remaining_fuel_j, capacity)}
    end
  end

  # 贴面供给可使用未燃材料，只为实际支取的行初始化余额。贴面不足时保留原配料。
  defp direct(rows, need) do
    with {:ok, taken} <- Transform.draw(Enum.map(rows, &elem(&1, 1)), need) do
      drawn = MapSet.new(taken, &Damage.key/1)

      initialized =
        for {true, row} <- rows, MapSet.member?(drawn, Damage.key(row)), reduce: 0.0 do
          sum -> sum + row.remaining_fuel_j
        end

      {:ok, taken, initialized, need, 0.0}
    end
  end

  # 已派生的燃烧索引为空时，不为每个热格重复探路。尚未派生的 nil 仍按占用查询。
  defp through_passage(%{thermal_work: %{burning: burning}} = state, _, _, _, :commit)
       when map_size(burning) == 0, do: {:insufficient, state, {:disconnected, nil}}

  defp through_passage(state, row, id, need, mode) do
    origin = PassageGeometry.origin(row)
    key = Damage.key(row)

    with {{:solid, target}, state} <- PassageGeometry.sample(origin, row, state),
         {^key, state} <- {Damage.key(target), state} do
      {routes, ctx} = routes(origin, state, row, id, mode)
      {offers, {state, {reason, first}}} = Enum.flat_map_reduce(routes, ctx, &offer/2)

      case Transform.draw_priced(offers, need) do
        {:ok, taken, paid} -> {{:ok, taken, 0.0, paid, paid - need}, state, {:passage, first}}
        :insufficient -> {:insufficient, state, {reason, first}}
      end
    else
      {:wall, state} -> {:insufficient, state, {:partial, nil}}
      {_, state} -> {:insufficient, state, {:unknown, nil}}
    end
  end

  defp routes(origin, state, row, id, :commit) do
    {routes, state} = Passage.routes(origin, @budget, state, &port(&1, &2, row, id))
    {routes, {state, {:disconnected, nil}}}
  end

  # 试算同时标记可达的未燃来源。保留末步的精确接触点，微格到宏格的多个接触面
  # 仍按同一供料身份只取最优路线。未知格不能充当围墙或透露其后的来源。
  defp routes(origin, state, row, id, :preview) do
    {routes, ctx} =
      Passage.routes(origin, @budget, {state, {:disconnected, nil}}, fn point, {s, hint} ->
        case PassageGeometry.sample(point, row, s) do
          {{:solid, %{material: ^id} = target}, s} ->
            {{:port, {Damage.key(target), point}}, {s, hint}}

          {{:solid, _}, s} ->
            {:wall, {s, hint}}

          {:unknown, s} ->
            {:unknown, {s, {:unknown, nil}}}

          {kind, s} ->
            {kind, {s, hint}}
        end
      end)

    unique =
      routes
      |> Enum.uniq_by(&elem(&1.key, 0))
      |> Enum.map(fn %{key: {key, endpoint}} = route ->
        Map.merge(route, %{key: key, endpoint: endpoint})
      end)

    {unique, ctx}
  end

  defp port(point, state, row, id) do
    case PassageGeometry.sample(point, row, state) do
      {{:solid, %{material: ^id} = target}, state} ->
        key = Damage.key(target)

        case state.damage[key] do
          %{burning: true, hp: hp, remaining_fuel_j: fuel} when hp > 0 and fuel > 0 ->
            {{:port, key}, state}

          _ ->
            {:wall, state}
        end

      {{:solid, _}, state} ->
        {:wall, state}

      other ->
        other
    end
  end

  # 保留与匹配受料贴面的来源，哪怕受料尚冷。反查与正查共用实占用采样。
  defp offer(%{key: key} = route, {state, {_, first} = hint} = ctx) do
    source = state.damage[key]

    cond do
      source && (source.hp <= 0 or Combustion.exhausted?(source)) ->
        {[], ctx}

      source == nil or not Map.get(source, :burning, false) ->
        {[], {state, if(first, do: hint, else: {:unlit, route})}}

      true ->
        active_offer(route, source, state, hint)
    end
  end

  defp active_offer(route, source, state, {reason, first} = hint) do
    materials = state.properties.materials

    {reserved, state} =
      contacts(
        state,
        source,
        &(materials[&1]["transform_reductant_material_id"] == source.material)
      )

    cond do
      reserved == %{} ->
        first_active = if reason == :short, do: first, else: route
        {[{source, 1.0 + route.cost * @loss_per_cost}], {state, {:short, first_active}}}

      first ->
        {[], {state, hint}}

      reserved == :unknown ->
        {[], {state, {:unknown, nil}}}

      true ->
        {[], {state, {:reserved, route}}}
    end
  end

  # 侧面只采样实际有料的层。下方取紧贴底面的那一层，上方要求本格满到顶层。
  defp contacts(state, row, matches?) do
    cell = Damage.macro(row)

    {_, faces} =
      Enum.find(ThermalGeometry.faces(cell, state.refined), &(elem(&1, 0) == row.micro))

    y = elem(row.micro, 1)
    rows = if row.granularity == 0, do: filled_rows(state, cell), else: @micro

    points =
      for {point, axis, _} <- faces,
          dy = elem(point, 1) - y,
          if(axis == 1, do: dy < 0 or rows == @micro, else: dy < rows),
          do: if(axis == 1 and dy < 0, do: put_elem(point, 1, y - 1), else: point)

    Enum.reduce_while(points, {%{}, state}, fn point, {found, s} ->
      neighbor = Damage.macro(%{micro: point})

      with true <- Pages.resident?(s, {0, Canonical.region_of(neighbor)}),
           {:ok, target, s} <- Canonical.fetch_target_at(point, s) do
        if target && matches?.(target.material) &&
             Protection.same_holder?(s.protection, cell, neighbor) do
          target = if target.granularity == 2, do: %{target | granularity: 1}, else: target
          {:cont, {Map.put(found, Damage.key(target), target), s}}
        else
          {:cont, {found, s}}
        end
      else
        false -> {:halt, {:unknown, s}}
        {:error, _, s} -> {:halt, {:unknown, s}}
      end
    end)
  end

  defp filled_rows(state, cell) do
    case Map.fetch(state.liquid_units, cell) do
      {:ok, q} ->
        div(q * @micro + Canonical.liquid_capacity(state) - 1, Canonical.liquid_capacity(state))

      :error ->
        @micro
    end
  end
end
