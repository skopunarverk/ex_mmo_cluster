Code.require_file("../bench/workshop_flight.exs", __DIR__)

defmodule VoxelRegion.MechanismAutoTrimTest do
  use ExUnit.Case, async: true
  @moduletag :t0
  alias VoxelRegion.{WorkshopMechanism, MechanismAutoTrim, Damage, Prefab}
  alias VoxelRegion.Magic.CouplingProgram

  setup_all do
    props =
      Damage.load(
        hd(
          Path.wildcard(
            "../../../Voxim/Content/Voxel/Properties/Playable/Published/d895178a*.json"
          )
        )
      )

    %{props: props, c: CouplingProgram.catalog()}
  end

  defp design(ctx, name) do
    json = File.read!("bench/workshop_#{name}.json") |> Jason.decode!()
    {:ok, d} = WorkshopMechanism.compile(json, ctx.props, ctx.c)

    intents =
      for m <- d.mounts do
        kind =
          case m.program do
            {:glow, _, _} ->
              :glow

            {:coupling, o} ->
              cond do
                o[:q_j_kg] < 0 -> :suspend
                o[:q_j_kg] > 0 -> :levitate
                true -> :damp
              end
          end

        Map.put(Map.delete(m, :program), :kind, kind)
      end

    {d, intents}
  end

  test "两种几何只提供意图，量化结果直接交给高级模式复核", ctx do
    for name <- ["streetlamp", "chandelier"] do
      {d, intents} = design(ctx, name)
      assert {:ok, r} = MechanismAutoTrim.solve(d.parts, intents, ctx.c)
      assert r.status == :stable
      assert Enum.map(r.solved_mounts, &Map.delete(&1, :auto_trimmed)) == d.mounts
      assert length(r.pivots) == if(name == "streetlamp", do: 6, else: 5)
      assert Enum.all?(r.pivots, &(&1 > 0))
      assert {:ok, checked} = MechanismAutoTrim.analyze(d.parts, r.solved_mounts, ctx.c)
      assert checked.construction_mj == r.construction_mj
    end
  end

  test "v5 完整定义保留分区", ctx do
    {d, _} = design(ctx, "chandelier")
    cells = for {_, p} <- d.parts, c <- p.body.cells, do: {elem(c.key, 1), c.material_id}

    parts =
      for id <- d.order,
          do: %{id: id, role: d.parts[id].role, cells: Enum.map(d.parts[id].body.cells, & &1.key)}

    bytes =
      Prefab.encode(%{children: [], cells: cells, mechanism: %{parts: parts, mounts: d.mounts}})

    assert <<"VXPD", 5::32-little, _::binary>> = bytes
    assert {:ok, draft} = Prefab.decode(bytes)
    assert Prefab.encode(draft) == bytes
  end

  alias VoxelRegion.{CoupledMechanism, MechanismPower, MechanismContact, WorkshopFlight}

  defp advance(s, n, watts \\ 1_000_000) do
    Enum.reduce(1..n, s, fn _, s ->
      {:ok, s} = CoupledMechanism.tick(s, feed_w: watts)
      Enum.reduce(1..400, s, fn _, s -> CoupledMechanism.advance(s, 0.00125, 0.8) end)
    end)
  end

  defp y(s), do: elem(s.motions["body"].position_m, 1)
  defp x(s), do: elem(s.motions["body"].position_m, 0)

  defp check(s, label) do
    summary = MechanismPower.summary(s)

    IO.inspect(
      {label, s.motions["body"], summary, s.max_abs_residual_j, s.max_impulse_error_ns,
       s.max_angular_error_nms},
      limit: :infinity
    )

    assert summary.bank_residual_mj == 0 and summary.drive_residual_mj == 0
    assert s.max_impulse_error_ns < 1.0e-7 and s.max_angular_error_nms < 1.0e-6
    assert s.max_abs_residual_j < 0.002
  end

  test "单点吊挂回正、阻尼、伸长、过载坠落与留存结算", ctx do
    {d, intents} = design(ctx, "chandelier")
    {:ok, r} = MechanismAutoTrim.solve(d.parts, intents, ctx.c)
    IO.inspect(Map.delete(r, :stiffness), label: "chandelier")
    assert r.free_yaw and r.max_extra_load_kg > 1
    assert_in_delta r.max_pull_n, 101.262981, 1.0e-6
    assert_in_delta r.breaking_load_kg, 10.322424, 1.0e-6
    assert_in_delta Enum.at(Enum.at(r.stiffness, 4), 4), 0.0, 1.0e-7
    [stem, light] = r.solved_mounts
    {:coupling, opts} = stem.program
    large = %{stem | program: {:coupling, Keyword.merge(opts, q_j_kg: -32768)}}

    assert {:error, :insufficient_capacity} =
             MechanismAutoTrim.analyze(d.parts, [large, light], ctx.c)

    {:ok, s} = CoupledMechanism.start(d.parts, r.solved_mounts, [], ctx.c, 5_000_000_000)
    assert_in_delta hd(s.mounts).reserve_j, 8.26 * (6 * 750 + 2650) / 512, 1.0e-8
    m = s.motions["body"]
    tilted = %{m | rotation: {:math.cos(0.05), 0, 0, :math.sin(0.05)}}

    assert elem(
             CoupledMechanism.evaluate(s, Map.put(s.motions, "body", tilted)).loads["body"].torque_nm,
             2
           ) < 0

    stable = advance(s, 4)
    assert_in_delta y(stable), y(s), 0.0001
    assert List.last(stable.mounts).light_w == 100
    {:ok, pushed} = CoupledMechanism.kick(stable, "body", {0.18, 0, 0}, {0, 0, 0})
    swing = advance(pushed, 1)
    assert abs(x(swing) - x(s)) > 0.005 and abs(elem(swing.motions["body"].rotation, 3)) > 0.001
    rest = advance(swing, 29)
    assert_in_delta x(rest), x(s), 0.0002
    assert rest.impact_j == 0 and rest.heat_j > 0
    check(swing, "swing")
    check(rest, "rest")
    {:ok, loaded} = CoupledMechanism.set_load(stable, "body", 0.6)
    stretched = advance(loaded, 10)
    assert y(stretched) < y(stable) - 0.01 and stretched.seats["body"] == nil
    check(stretched, "stretch")
    {:ok, empty} = CoupledMechanism.set_load(stretched, "body", 0)
    assert_in_delta y(advance(empty, 10)), y(stable), 0.0001
    {:ok, over} = CoupledMechanism.set_load(stable, "body", 10)
    fallen = advance(over, 6)
    assert fallen.seats["body"].id == :ground

    assert {gap, :ground} =
             MechanismContact.clearance(
               fallen.parts["body"].body,
               fallen.motions["body"],
               fallen.fixed
             )

    assert abs(gap) < 1.0e-8
    check(fallen, "over")
    {:ok, pulled} = CoupledMechanism.kick(stable, "body", {0, -3.0, 0}, {0, 0, 0})
    broken = advance(pulled, 5)
    assert broken.seats["body"].id == :ground
    check(broken, "pull")
    cut = advance(stable, 1, 0)
    assert hd(cut.mounts).drive != nil
    off = advance(cut, 22, 0)
    assert off.seats["body"].id == :ground

    assert off.power.released_j > 0 and
             Enum.all?(off.mounts, &(&1.reserve_j == 0 and &1.drive == nil and &1.light_w == 0))

    check(off, "cut")
    {:ok, recovered} = CoupledMechanism.tick(off, feed_w: 1_000_000, restart: ["stem", "light"])
    assert List.last(recovered.mounts).light_w == 100
    assert recovered.power.construction_mj == 2 * r.construction_mj
    assert recovered.seats["body"].id == :ground
    check(recovered, "restore")
    # 在吸引范围内立即撤场、重建；允许按原始位置重新起摆。
    {:ok, isolated} = CoupledMechanism.tick(stable, isolate: ["stem", "light"])
    {:ok, relit} = CoupledMechanism.tick(isolated, feed_w: 1_000_000, restart: ["stem", "light"])
    held = advance(relit, 4)
    assert held.seats["body"] == nil and List.last(held.mounts).light_w == 100
    assert_in_delta y(held), y(stable), 0.0001
    check(held, "within_reach")
  end

  test "离线请求使用同一目录与真实驱动", ctx do
    for name <- ["streetlamp", "chandelier"] do
      json = File.read!("bench/workshop_#{name}.json") |> Jason.decode!()
      assert {:ok, o} = WorkshopFlight.run(json, ctx.props, ctx.c)
      assert o.light_w == 100 and o.drive_residual_mj == 0 and o.bank_residual_mj == 0
      assert o.max_abs_residual_j < 0.001

      IO.inspect(
        Map.take(o, [:max_abs_residual_j, :max_impulse_error_ns, :max_angular_error_nms]),
        label: name
      )

      {d, intents} = design(ctx, name)
      {:ok, r} = MechanismAutoTrim.solve(d.parts, intents, ctx.c)
      IO.inspect(Map.delete(r, :stiffness), label: name)
    end
  end

  test "高级模式拒绝超精度、超载及单柱横向失稳", ctx do
    {d, _} = design(ctx, "chandelier")
    [stem, light] = d.mounts

    for {q, reason} <- [{-2, :overloaded}, {-8.2601, {:invalid_parameter, :q_j_kg}}] do
      changed = %{
        stem
        | program: {:coupling, [q_j_kg: q, radius_m: 0.65, b_per_s: 18, energy_j: 8000]}
      }

      assert {:error, ^reason} = MechanismAutoTrim.analyze(d.parts, [changed, light], ctx.c)
    end

    groups = [{"post", :fixed, 0..11}, {"head", :dynamic, 14..15}]

    specs =
      for {id, role, ys} <- groups,
          do: %{id: id, role: role, cells: for(y <- ys, do: {:micro, {0, y, 0}})}

    cells = for p <- specs, {_, key} <- p.cells, do: {key, 11}
    {:ok, _, geometry} = Prefab.compile(Prefab.encode(%{children: [], cells: cells}), %{})
    {:ok, parts} = VoxelRegion.PrefabMechanism.build(geometry, ctx.props, specs)

    intent = %{
      id: "push",
      part: "post",
      cell: {:micro, {0, 11, 0}},
      kind: :levitate,
      radius_m: 0.49
    }

    assert {:error, :laterally_unstable} = MechanismAutoTrim.solve(parts, [intent], ctx.c)

    assert {:error, :laterally_unstable} =
             MechanismAutoTrim.solve(parts, [Map.delete(intent, :radius_m)], ctx.c)

    assert {:error, :out_of_range} =
             MechanismAutoTrim.solve(parts, [%{intent | radius_m: 0.2}], ctx.c)
  end
end
