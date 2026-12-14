defmodule VoxelRegion.WorkshopMechanism do
  @moduledoc "只测试。多部件工作台的有界 JSON 接纳、热拍控制与回放采样。"
  alias VoxelRegion.{CoupledMechanism, MechanismContact, MechanismPower, Prefab, PrefabMechanism}
  alias VoxelRegion.Magic.Structure
  @steps 400
  @ms Structure.tick_ms()
  @dt @ms / 1000 / @steps

  @doc "核对完整请求，一次编译所有实体，保留传入的部件及驱动顺序。"
  def compile(
        %{
          "mode" => "mechanism",
          "revision" => rev,
          "scale" => scale,
          "parts" => ps,
          "mounts" => ms
        } = r,
        properties,
        catalog
      )
      when is_integer(rev) and rev > 0 and scale in ["micro", "macro"] and is_list(ps) and
             is_list(ms) do
    check(
      Map.keys(r) -- ~w(mode revision scale parts mounts ticks events feed_w drag_per_s) == [],
      :invalid_request
    )

    drag = Map.get(r, "drag_per_s", 0)
    check(is_number(drag) and drag >= 0 and drag <= 10, :invalid_controls)
    ticks = Map.get(r, "ticks", 24)
    feed = Map.get(r, "feed_w", trunc(catalog.caster.max_power_w))
    events = Map.get(r, "events", [])

    check(
      ticks in 1..60 and is_integer(feed) and feed >= 0 and is_list(events) and
        length(events) <= ticks,
      :invalid_controls
    )

    check(
      length(ps) in 1..8 and length(ms) <= catalog.quotas.structures_per_caster,
      :invalid_size
    )

    kind = if scale == "micro", do: :micro, else: :macro
    parts = Enum.map(ps, &part(&1, kind))
    cells = Enum.flat_map(parts, & &1.blocks)
    check(length(cells) <= 128, :invalid_size)
    draft = Map.put(Prefab.Draft.new(), if(kind == :macro, do: :macro_cells, else: :cells), cells)
    mounts = Enum.map(ms, &mount(&1, kind))
    ids = Enum.map(mounts, & &1.id)
    controls = Map.new(events, &event(&1, ids, parts, ticks))
    check(map_size(controls) == length(events), :duplicate_tick)

    with {:ok, id, compiled} <- Prefab.compile(Prefab.encode(draft), %{}),
         {:ok, bodies} <- PrefabMechanism.build(compiled, properties, parts) do
      {:ok,
       %{
         parts: bodies,
         order: Enum.map(parts, & &1.id),
         mounts: mounts,
         prefab_id: id,
         scale: scale,
         ticks: ticks,
         feed: feed,
         drag: drag,
         events: controls
       }}
    end
  catch
    {:invalid, reason} -> {:error, reason}
  end

  def compile(_, _, _), do: {:error, :invalid_request}

  defp check(true, _), do: :ok
  defp check(false, reason), do: throw({:invalid, reason})
  defp id?(s), do: is_binary(s) and byte_size(s) in 1..32
  defp coord([x, y, z]) when x in 0..127 and y in 0..127 and z in 0..127, do: {x, y, z}
  defp coord(_), do: throw({:invalid, :invalid_cell})

  defp vector([x, y, z], limit)
       when is_number(x) and is_number(y) and is_number(z) and abs(x) <= limit and abs(y) <= limit and
              abs(z) <= limit,
       do: {x, y, z}

  defp vector(_, _), do: throw({:invalid, :invalid_vector})

  defp part(%{"id" => id, "cells" => cells, "role" => role} = p, kind) do
    loads = Map.get(p, "loads", [])

    check(
      id?(id) and role in ["fixed", "dynamic"] and is_list(cells) and is_list(loads) and
        length(loads) <= 8 and Map.keys(p) -- ~w(id role cells loads) == [],
      :invalid_part
    )

    blocks =
      Enum.map(cells, fn
        [x, y, z, material] when material in [11, 19, 25, 27] -> {coord([x, y, z]), material}
        _ -> throw({:invalid, :invalid_cell})
      end)

    points =
      Enum.map(loads, fn
        [x, y, z, m] when is_number(m) and m > 0 and m <= 100_000 ->
          %{position_m: vector([x, y, z], 128), mass_kg: m}

        _ ->
          throw({:invalid, :invalid_load})
      end)

    %{
      id: id,
      role: if(role == "fixed", do: :fixed, else: :dynamic),
      cells: Enum.map(blocks, &{kind, elem(&1, 0)}),
      blocks: blocks,
      loads: points
    }
  end

  defp part(_, _), do: throw({:invalid, :invalid_part})

  defp mount(%{"id" => id, "part" => part, "cell" => p, "energy_j" => energy} = m, kind)
       when map_size(m) == 5 do
    check(id?(id) and id?(part), :invalid_mount)

    program =
      case m do
        %{"coupling" => [q, b, r]} ->
          {:coupling, [q_j_kg: q, b_per_s: b, radius_m: r, energy_j: energy]}

        %{"glow_w" => w} ->
          {:glow, w, energy}

        _ ->
          throw({:invalid, :invalid_mount})
      end

    %{id: id, part: part, cell: {kind, coord(p)}, program: program}
  end

  defp mount(_, _), do: throw({:invalid, :invalid_mount})

  defp event(%{"tick" => tick} = e, ids, parts, ticks) do
    check(
      tick in 1..ticks and Map.keys(e) -- ~w(tick feed_w broken isolate restart kick) == [],
      :invalid_event
    )

    controls =
      Enum.reduce(e, %{}, fn
        {"tick", _}, acc ->
          acc

        {"feed_w", w}, acc when is_integer(w) and w >= 0 ->
          Map.put(acc, :feed_w, w)

        {"kick", [part, v, w]}, acc ->
          check(Enum.any?(parts, &(&1.id == part and &1.role == :dynamic)), :not_dynamic)
          Map.put(acc, :kick, {part, vector(v, 5), vector(w, 10)})

        {key, list}, acc when key in ["broken", "isolate", "restart"] and is_list(list) ->
          check(list -- ids == [], :unknown_drive)
          Map.put(acc, String.to_existing_atom(key), list)

        _, _ ->
          throw({:invalid, :invalid_event})
      end)

    {tick, controls}
  end

  defp event(_, _, _, _), do: throw({:invalid, :invalid_event})

  @doc "按时间顺序执行输入，每 25 ms 留下一帧，各驱动以最近一拍的实付光能报告功率。"
  def run(d, catalog) do
    with {:ok, s} <-
           CoupledMechanism.start(
             d.parts,
             d.mounts,
             [],
             catalog,
             round(catalog.caster.capacity_j * 1000)
           ) do
      init = {s, [frame(s, 0)], %{feed_w: d.feed, broken: []}}

      Enum.reduce_while(1..d.ticks, init, fn tick, {s, frames, prev} ->
        event = Map.get(d.events, tick, %{})
        controls = Map.merge(prev, Map.take(event, [:feed_w, :broken]))
        opts = Map.merge(controls, Map.take(event, [:isolate, :restart]))

        with {:ok, s} <- kick(s, event),
             {:ok, s} <- CoupledMechanism.tick(s, Map.to_list(opts)) do
          {s, frames} =
            Enum.reduce(1..@steps, {s, frames}, fn i, {s, acc} ->
              s =
                if d.drag == 0,
                  do: CoupledMechanism.advance(s, @dt),
                  else: CoupledMechanism.advance(s, @dt, d.drag)
              t = (tick - 1) * @ms + div(i * @ms, @steps)
              {s, if(rem(i, div(@steps, 20)) == 0, do: [frame(s, t) | acc], else: acc)}
            end)

          {:cont, {s, frames, controls}}
        else
          error -> {:halt, error}
        end
      end)
      |> case do
        {s, frames, _} -> {:ok, result(d, s, Enum.reverse(frames))}
        error -> error
      end
    end
  rescue
    ArithmeticError -> {:error, :integration_limit}
    ArgumentError -> {:error, :invalid_physics}
  end

  defp kick(s, %{kick: {part, v, w}}), do: CoupledMechanism.kick(s, part, v, w)
  defp kick(s, _), do: {:ok, s}

  defp frame(s, t) do
    parts =
      for id <- s.dynamic do
        m = s.motions[id]
        {gap, _} = MechanismContact.clearance(s.parts[id].body, m, s.fixed)

        Map.merge(reading(s, id), %{
          id: id,
          clearance_m: gap,
          pose: Tuple.to_list(m.position_m) ++ Tuple.to_list(m.rotation),
          seated: s.seats[id] != nil
        })
      end

    lights = for m <- s.mounts, m.spell.drive.glow_capable, into: %{}, do: {m.id, m.light_w}
    Map.merge(reading(s, :all), %{time_ms: t, parts: parts, lights: lights})
  end

  defp reading(s, id) do
    ms = Enum.filter(s.mounts, &(id == :all or &1.part == id))

    %{
      energy_j: Enum.sum_by(ms, fn m -> if m.drive, do: m.drive.e_op_mj, else: 0 end) / 1000,
      active_units: Enum.count(ms, & &1.drive),
      light_w: Enum.sum_by(ms, & &1.light_w)
    }
  end

  defp result(d, s, frames) do
    parts =
      for id <- d.order do
        %{role: role, body: b} = d.parts[id]

        cells =
          for %{key: {_, p}, size_m: size, material_id: mat} <- b.cells,
              size > 0,
              do: Tuple.to_list(p) ++ [mat]

        %{
          id: id,
          role: role,
          mass_kg: b.mass_kg,
          center_m: Tuple.to_list(b.center_m),
          cells: cells
        }
      end

    drives =
      for m <- s.mounts do
        d = m.spell.drive

        %{
          id: m.id,
          part: m.part,
          cell: Tuple.to_list(elem(m.cell, 1)),
          kind: if(d.glow_capable, do: "glow", else: "coupling"),
          quote_mj: m.spell.quote.total_mj,
          e_min_mj: d.e_min_mj,
          phi_cap_w: d.phi_cap_w,
          e_op_mj: if(m.drive, do: m.drive.e_op_mj, else: 0),
          reserve_j: m.reserve_j
        }
      end

    summary =
      Map.take(s, [
        :heat_j,
        :impact_j,
        :impulse_work_j,
        :field_j,
        :max_abs_residual_j,
        :max_impulse_error_ns,
        :max_angular_error_nms
      ])

    status = if Enum.all?(s.dynamic, &s.seats[&1]), do: "seated", else: "free"

    MechanismPower.summary(s)
    |> Map.merge(summary)
    |> Map.merge(reading(s, :all))
    |> Map.merge(%{
      mode: "mechanism",
      scale: d.scale,
      parts: parts,
      frames: frames,
      drives: drives,
      status: status,
      prefab_id: Base.encode16(d.prefab_id, case: :lower)
    })
  end
end
