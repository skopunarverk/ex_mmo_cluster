defmodule VoxelRegion.MomentumMagicWiringBatch1cTest do
  @moduledoc """
  只测试：动量 × 魔法接线切片 1C（C5 E3 能量扣账/冷端负热不产正功/提交后再派发 + D2-A 存活护盾遮挡 E3 爆风）的最小证伪测试。
  """
  use ExUnit.Case, async: false
  @moduletag :t0

  alias VoxelRegion.Magic.{Catalog, Cost, Momentum, Program, Structure}
  alias VoxelRegion.Magic.Program.Glyph
  alias VoxelRegion.World.Structures

  @site %{
    ambient_k: 293.15,
    formation_distance_m: 0.0,
    emissivity: 0.9,
    exchange_w_per_m2_k: 10.0
  }

  defmodule InMemoryLog do
    def append(pid, journal) do
      send(pid, {:log_appended, journal})
      :ok
    end
  end

  defmodule FakeBurstBackend do
    def burst_candidates(:static) do
      case :persistent_term.get({__MODULE__, :config}, nil) do
        %{candidates: cands} -> cands
        _ -> []
      end
    end

    def deliver(hit) do
      case :persistent_term.get({__MODULE__, :config}, nil) do
        %{notify: pid, results: results} ->
          send(pid, {:e3_delivered, hit.target.id, hit})
          Map.get(results, hit.target.id, {:ok, %{apply_tick: 1}})

        _ ->
          {:ok, %{apply_tick: 1}}
      end
    end
  end

  setup_all do
    catalog = Catalog.load(Catalog.published_path())
    %{catalog: catalog}
  end

  setup do
    on_exit(fn -> :persistent_term.erase({FakeBurstBackend, :config}) end)
    :ok
  end

  defp preset!(catalog, id) do
    preset = Enum.find(catalog.presets, &(&1.id == id)) || raise("missing preset #{id}")
    {:ok, prog} = Program.diagnose_ir(preset.program, catalog)
    quote = Cost.quote_structure(prog, catalog, @site)
    {prog, hd(prog.groups), quote}
  end

  defp minimal_world(catalog, structures, opts \\ []) do
    created_mj = Structures.stored_mj(structures)

    default_air =
      for x <- 0..20,
          y <- 0..10,
          z <- 0..20,
          into: %{},
          do: {{x, y, z}, VoxelRegion.RefinedSlots.empty()}

    air_payload = %MmoContracts.Voxel.Payload{cells: :binary.copy(<<0::16>>, 66 * 66 * 66)}

    %{
      seq: Keyword.get(opts, :seq, 500),
      cv: Keyword.get(opts, :cv, 1),
      magic: catalog,
      projectile_backend: Keyword.get(opts, :projectile_backend, FakeBurstBackend),
      log: {InMemoryLog, self()},
      attachment_serial: 0,
      entries: %{},
      entry_regions: %{},
      subs: %{},
      thermal_timer: nil,
      clock: {VoxelRegion.World.Clock, nil},
      server_clock: {MmoContracts.ServerTime, nil},
      page_load: VoxelRegion.World.PageLoad.new(),
      page_store: VoxelRegion.World.PageCut.new(nil, []),
      resident: :all,
      input_ready: :queue.new(),
      input_current: nil,
      input_scheduled: false,
      residency: VoxelRegion.World.Residency.new([]),
      thermal_work: VoxelRegion.ThermalWork.new(),
      thermal_run: nil,
      thermal_due: nil,
      liquid_due: nil,
      liquid_task: nil,
      liquid_dirty: MapSet.new(),
      liquid_active: MapSet.new(),
      liquid_bounds: nil,
      liquid_falls: %{},
      simulation_windows: %{},
      mechanisms: %{},
      movable_parts: %{},
      equipped_loadouts: %{},
      prefab_licenses: %{},
      service_anchors: %{},
      beacons: %{},
      bodies: %{},
      forges: [],
      protection: VoxelRegion.Protection.new(),
      properties: nil,
      damage: %{},
      refined: default_air,
      refined_owners: %{},
      macro_owners: %{},
      attachments: %{},
      attachment_regions: %{},
      aid_regions: %{},
      instances: %{},
      prefabs: %{},
      liquid_units: %{},
      overlay: %{},
      overlay_regions: %{},
      region_bases: %{},
      decoded: %{{0, {0, 0, 0}} => air_payload},
      snapshots: MapSet.new(),
      payloads: %{{0, {0, 0, 0}} => <<>>},
      cache: VoxelRegion.World.Cache.new(1024 * 1024),
      pages: VoxelRegion.World.Pages.new(),
      resident_pages: MapSet.new([{0, {0, 0, 0}}]),
      epochs: %{},
      placed_by: %{},
      attachment_owners: %{},
      served_headers: %{},
      liquid_adopted: %{},
      structure: %{},
      structure_pages: %{},
      canopy: %{},
      food_receipts: %{},
      anima: %{},
      pending_casts: %{},
      climate_zones: [],
      shard_bounds: nil,
      canonical_deltas: [],
      canonical_subs: %{},
      canonical_feeds: %{},
      published_contact_solids: %{},
      source: VoxelRegion.FileStore,
      source_state: %{},
      material_units_per_micro: 4096,
      thermal: %{
        config: %{"ambient_kelvin" => 293.15},
        climate_zones: [],
        sources: %{},
        commit_tick: 0,
        structures: structures,
        structure_created_mj: created_mj,
        active: false,
        elapsed_s: 0.0,
        supplied_j: 0.0,
        environment_j: 0.0
      }
    }
    |> VoxelRegion.World.Canonical.index_refined()
    |> VoxelRegion.World.Canonical.index_macro_owners()
    |> VoxelRegion.World.Canonical.index_liquid()
    |> VoxelRegion.World.Canonical.index_attachments()
  end

  defp make_entry(catalog, group, quote, id, launch, caster \\ 10) do
    body =
      Structures.body(
        group,
        catalog,
        %{cid: caster, controller: :player},
        launch,
        1_000_000,
        {{0.0, 0.0, 0.0}, {100.0, 100.0, 100.0}}
      )

    s =
      Structure.new(id, group, quote, 0)
      |> Structures.bind_hinge(body, launch)

    Structures.entry(s, body, quote)
  end

  defp assert_ledger_closed(thermal) do
    created = Map.get(thermal, :structure_created_mj, 0)
    heat_in = Map.get(thermal, :structure_heat_in_mj, 0)
    gravity_in = Map.get(thermal, :structure_gravity_work_mj, 0)
    light = Map.get(thermal, :structure_light_mj, 0)
    rad = Map.get(thermal, :anima_radiated_mj, 0)
    leak = Map.get(thermal, :structure_leak_heat_mj, 0)
    released = Map.get(thermal, :structure_released_mj, 0)
    body = Map.get(thermal, :structure_body_mj, 0)
    mech = Map.get(thermal, :structure_mech_work_mj, 0)
    stored = Structures.stored_mj(Map.get(thermal, :structures, %{}))

    assert created + heat_in + gravity_in == light + rad + leak + released + body + mech + stored,
           "账目未闭合: in=#{created + heat_in + gravity_in} out=#{light + rad + leak + released + body + mech} stored=#{stored}"
  end

  test "C5: 爆发终止从正释放能量预留 η_mech 避免双重造能，冷端负热不放大正功，且拒绝退回辐射而 retry 不退", %{
    catalog: catalog
  } do
    # 1. 火球释放（正释放能 > 25 kJ）：必须在终止入账时一次性预留 mech_budget_mj 到 structure_mech_work_mj，
    #    热/辐射减除同等额度，整笔账严格闭合！
    {_p, fb_group, fb_quote} = preset!(catalog, "fireball")

    launch = %{
      origin: {9.5, 5.0, 5.0},
      velocity: {0.0, 0.0, 0.0},
      flight_s: 0.0,
      rest: {9.5, 5.0, 5.0},
      contact: nil,
      direction: {1.0, 0.0, 0.0}
    }

    fb_entry = make_entry(catalog, fb_group, fb_quote, {10, 0}, launch)
    pos_energy = fb_entry.structure.e_op_mj + max(0, fb_entry.structure.e_th_mj)
    expected_mech = round(pos_energy * Momentum.eta_mech())
    assert expected_mech > 0

    :persistent_term.put({FakeBurstBackend, :config}, %{
      notify: self(),
      candidates: [],
      results: %{}
    })

    state = minimal_world(catalog, %{{10, 0} => fb_entry})
    {ended, _extra} = Structures.dissipate(state, {10, 0}, :test_burst)

    # 终止瞬间即从热/辐射中扣除 expected_mech 预留到 structure_mech_work_mj，且账目严格闭合
    assert ended.thermal.structure_mech_work_mj == expected_mech
    assert_ledger_closed(ended.thermal)

    # 2. 冷端负热结构（e_op=10 kJ, e_th=-40 kJ）：正释放能 10 kJ < 25 kJ 门槛，不得用 abs(e_th) 虚构 7.5 kJ 正机械功！
    cold_s = %{
      fb_entry.structure
      | e_op_mj: 10_000_000,
        e_th_mj: -40_000_000,
        kinetic_mj: 0,
        pending_leak_mj: 0
    }

    cold_entry = %{fb_entry | structure: cold_s}
    cold_state = minimal_world(catalog, %{{11, 0} => put_in(cold_entry.structure.id, {11, 0})})
    {cold_ended, _} = Structures.dissipate(cold_state, {11, 0}, :cold_burst)

    assert Map.get(cold_ended.thermal, :structure_mech_work_mj, 0) == 0
    assert_ledger_closed(cold_ended.thermal)

    # 3. C5 (#02): 人物直接命中（hit_body + deliver）不得吞掉 E3 预算，且负热份额下整账严格闭合！
    direct_s = %{
      fb_entry.structure
      | e_op_mj: 40_000_000,
        e_th_mj: 0,
        kinetic_mj: 0,
        pending_leak_mj: 0
    }

    direct_entry = %{fb_entry | structure: direct_s}

    direct_state =
      minimal_world(catalog, %{{12, 0} => put_in(direct_entry.structure.id, {12, 0})})

    body_hit = %{
      actor: %{cid: 10, identity: nil, life_generation: 1, position: {9.5, 5.0, 5.0}},
      target: %{
        id: 20,
        identity: %{scene_id: 1, session_epoch: 1},
        life_generation: 1,
        position: {9.5, 5.0, 5.0},
        velocity: {0.0, 0.0, 0.0},
        tissue_k: 310.0,
        tissue_c_j_per_k: 2000.0,
        profile: %{mass_kg: 74.4, radius: 0.35, half_height: 0.9}
      },
      impact_time_us: 1_100_000,
      sampled_us: 1_100_000
    }

    {frozen_pos, _} = Structures.hit_body(direct_state, {12, 0}, 0.0, {9.5, 5.0, 5.0}, body_hit)
    {deliv_pos, _, true} = Structures.deliver(frozen_pos, {12, 0}, {:ok, %{apply_tick: 1}})
    assert deliv_pos.thermal.structure_mech_work_mj == round(40_000_000 * Momentum.eta_mech())
    assert_ledger_closed(deliv_pos.thermal)

    # 负热份额（e_op=40 kJ, e_th=-10 kJ，总存量 30 kJ）：接纳后仍保留 6 kJ 冲击波且整账严格闭合（不凭空多 10 kJ）
    neg_s = %{
      fb_entry.structure
      | e_op_mj: 40_000_000,
        e_th_mj: -10_000_000,
        kinetic_mj: 0,
        pending_leak_mj: 0
    }

    neg_entry = %{fb_entry | structure: neg_s}
    neg_state = minimal_world(catalog, %{{13, 0} => put_in(neg_entry.structure.id, {13, 0})})
    {frozen_neg, _} = Structures.hit_body(neg_state, {13, 0}, 0.0, {9.5, 5.0, 5.0}, body_hit)
    {deliv_neg, _, true} = Structures.deliver(frozen_neg, {13, 0}, {:ok, %{apply_tick: 1}})
    assert deliv_neg.thermal.structure_mech_work_mj == round(40_000_000 * Momentum.eta_mech())
    assert_ledger_closed(deliv_neg.thermal)
  end

  test "D2-A: 爆心与目标间存在存活 cpl.contact 护盾时遮挡 E3 冲击波，盾前目标仍受冲击", %{
    catalog: catalog
  } do
    {_p, fb_group, fb_quote} = preset!(catalog, "fireball")

    fb_launch = %{
      origin: {9.5, 5.0, 5.0},
      velocity: {0.0, 0.0, 0.0},
      flight_s: 0.0,
      rest: {9.5, 5.0, 5.0},
      contact: nil,
      direction: {1.0, 0.0, 0.0}
    }

    fb_entry = make_entry(catalog, fb_group, fb_quote, {20, 0}, fb_launch, 10)

    # 存活护盾立在 x=10.0（半厚 0.03, 高 1.1, 宽 0.8），挡在爆心 (9.5,5,5) 与盾后目标 (11.5,5,5) 之间
    {_ps, sh_group, sh_quote} = preset!(catalog, "contact_shield")

    sh_launch = %{
      origin: {10.0, 5.0, 5.0},
      velocity: {0.0, 0.0, 0.0},
      flight_s: 0.0,
      rest: {10.0, 5.0, 5.0},
      contact: nil,
      direction: {1.0, 0.0, 0.0}
    }

    sh_entry = make_entry(catalog, sh_group, sh_quote, {21, 0}, sh_launch, 20)

    behind_shield = %{
      id: 101,
      identity: %{scene_id: 1, session_epoch: 1},
      life_generation: 1,
      position: {11.5, 5.0, 5.0},
      velocity: {0.0, 0.0, 0.0},
      profile: %{radius: 0.35, half_height: 0.9, mass_kg: 74.4},
      scope: {{0.0, 0.0, 0.0}, {100.0, 100.0, 100.0}}
    }

    in_front = %{
      id: 102,
      identity: %{scene_id: 1, session_epoch: 1},
      life_generation: 1,
      position: {8.0, 5.0, 5.0},
      velocity: {0.0, 0.0, 0.0},
      profile: %{radius: 0.35, half_height: 0.9, mass_kg: 74.4},
      scope: {{0.0, 0.0, 0.0}, {100.0, 100.0, 100.0}}
    }

    :persistent_term.put({FakeBurstBackend, :config}, %{
      notify: self(),
      candidates: [behind_shield, in_front],
      results: %{102 => {:ok, %{apply_tick: 1}}}
    })

    state = minimal_world(catalog, %{{20, 0} => fb_entry, {21, 0} => sh_entry})
    {ended, _extra} = Structures.dissipate(state, {20, 0}, :shield_occlude)

    # 收到包含存活护盾快照的 E3 候选消息
    assert_receive {:burst_shockwave_candidates, {20, 0}, burst, 10, scope, mech_budget_mj,
                    shield_obstacles, candidates},
                   500

    assert mech_budget_mj > 0
    assert length(shield_obstacles) == 1

    # 交由 World.handle_info 同一裁决逻辑处理
    {:noreply, after_e3} =
      VoxelRegion.World.handle_info(
        {:burst_shockwave_candidates, {20, 0}, burst, 10, scope, mech_budget_mj, shield_obstacles,
         candidates},
        ended
      )

    # 盾前目标 102 必须收到冲击波；盾后目标 101 必须被存活护盾遮挡不收冲击波
    assert_receive {:e3_delivered, 102, _hit}, 500
    refute_receive {:e3_delivered, 101, _hit}, 100

    # 收到接纳回执后，未分配额退回辐射账并落盘，总账严格闭合
    assert_receive {:burst_shockwave_result, {20, 0}, 102, e_mj, {:ok, %{apply_tick: 1}}}, 500
    assert_receive {:log_appended, fallback_journal}, 500
    assert fallback_journal.thermal.structure_mech_work_mj == e_mj

    {:noreply, final_state} =
      VoxelRegion.World.handle_info(
        {:burst_shockwave_result, {20, 0}, 102, e_mj, {:ok, %{apply_tick: 1}}},
        after_e3
      )

    assert final_state.thermal.structure_mech_work_mj == e_mj
    assert_ledger_closed(final_state.thermal)

    # C5b (#13): 验证显式拒绝退回辐射账并落盘、不重复计入 delivered_j，且 {:retry, :target_unavailable} 不重复退账
    assert final_state.thermal.burst_mech_delivered_j == e_mj / 1000
    state_retry = put_in(after_e3.thermal.structure_mech_work_mj, e_mj)
    rad_before_retry = Map.get(state_retry.thermal, :anima_radiated_mj, 0)
    deliv_before_reject = Map.get(state_retry.thermal, :burst_mech_delivered_j, 0.0)

    {:noreply, after_retry} =
      VoxelRegion.World.handle_info(
        {:burst_shockwave_result, {20, 0}, 102, e_mj, {:retry, :target_unavailable}},
        state_retry
      )

    assert after_retry.thermal.structure_mech_work_mj == e_mj
    assert Map.get(after_retry.thermal, :anima_radiated_mj, 0) == rad_before_retry
    refute_receive {:log_appended, _}, 50

    {:noreply, after_reject} =
      VoxelRegion.World.handle_info(
        {:burst_shockwave_result, {20, 0}, 102, e_mj, {:error, :stale_life}},
        state_retry
      )

    assert after_reject.thermal.structure_mech_work_mj == 0
    assert Map.get(after_reject.thermal, :anima_radiated_mj, 0) == rad_before_retry + e_mj
    assert Map.get(after_reject.thermal, :burst_mech_delivered_j, 0.0) == deliv_before_reject
    assert_receive {:log_appended, reject_journal}, 500
    assert reject_journal.thermal.structure_mech_work_mj == 0
    assert reject_journal.thermal.anima_radiated_mj == rad_before_retry + e_mj
  end

  test "C8 (#11) & D2-A (#12): 远程释放前已到做功导致衰竭直接终止不报 :not_running；旋转薄门空角不误挡 E3 爆风", %{
    catalog: catalog
  } do
    # 1. C8 (#11): 已有待结算做功 work_mj 超过结构全部 e_op_mj，调用 apply_caster_adjust("release")
    #    必须先消费待结算载荷并直接产出终止结果（不返回 {:error, :not_running} 且账目闭合）
    {_p, sh_group, sh_quote} = preset!(catalog, "contact_shield")

    sh_launch = %{
      origin: {5.0, 5.0, 5.0},
      velocity: {0.0, 0.0, 0.0},
      flight_s: 0.0,
      rest: {5.0, 5.0, 5.0},
      contact: nil,
      direction: {1.0, 0.0, 0.0}
    }

    sh_entry = make_entry(catalog, sh_group, sh_quote, {40, 0}, sh_launch, 10)
    sh_entry = put_in(sh_entry.structure.e_op_mj, 50_000)
    state = minimal_world(catalog, %{{40, 0} => sh_entry})

    {state, true} =
      Structures.record_contact_load(state, 99, %{
        {40, 0} => %{
          impulse_ns: 0.0,
          support_ticks: 0,
          max_approach_mps: 0.0,
          hit_count: 0,
          weight_n: 0.0,
          work_mj: 50_000
        }
      })

    release_glyph = %Glyph{index: 0, id: "act.adjust", params: %{"target_op" => "release"}}

    assert {:ok, after_rel, rel_extra, e3_job} =
             Structures.apply_caster_adjust(state, {40, 0}, 10, release_glyph, catalog,
               defer_e3: true
             )

    assert is_function(e3_job, 0)
    refute Map.has_key?(after_rel.thermal.structures, {40, 0})
    assert Map.has_key?(rel_extra.structures, {40, 0})
    assert_ledger_closed(after_rel.thermal)

    # 2. D2-A (#12): 45° 旋转薄门（half={0.03, 1.0, 1.0}）在局部系求交，穿过其世界 AABB 空角但未碰门板的射线不得误判遮挡
    rot_45 = {{0.0, 1.0, 0.0}, :math.pi() / 4.0}
    center = {10.0, 5.0, 5.0}
    half = {0.03, 1.0, 1.0}

    # 穿过世界 AABB 角点 (10.5, 5.0, 4.5) 但远离旋转 45° 后沿 (1,0,1) 延展的门板平面
    assert VoxelRegion.Magic.Semblance.segment_obb_interval(
             {10.5, 5.0, 3.5},
             {10.5, 5.0, 4.5},
             center,
             half,
             rot_45
           ) == nil

    # 直接横穿旋转 45° 门板中心则必须命中
    assert VoxelRegion.Magic.Semblance.segment_obb_interval(
             {9.0, 5.0, 5.0},
             {11.0, 5.0, 5.0},
             center,
             half,
             rot_45
           ) != nil
  end

  test "C5a: apply_caster_adjust 远程释放支持延迟派发 E3，避免在 commit_settlement 落盘前提前派发", %{
    catalog: catalog
  } do
    {_p, fb_group, fb_quote} = preset!(catalog, "fireball")

    launch = %{
      origin: {9.5, 5.0, 5.0},
      velocity: {0.0, 0.0, 0.0},
      flight_s: 0.0,
      rest: {9.5, 5.0, 5.0},
      contact: nil,
      direction: {1.0, 0.0, 0.0}
    }

    fb_entry = make_entry(catalog, fb_group, fb_quote, {30, 0}, launch, 10)
    state = minimal_world(catalog, %{{30, 0} => fb_entry})

    :persistent_term.put({FakeBurstBackend, :config}, %{
      notify: self(),
      candidates: [],
      results: %{}
    })

    release_glyph = %Glyph{index: 0, id: "act.adjust", params: %{"target_op" => "release"}}

    assert {:ok, _adjusted, _extra, e3_job} =
             Structures.apply_caster_adjust(state, {30, 0}, 10, release_glyph, catalog,
               defer_e3: true
             )

    assert is_function(e3_job, 0)
    # 尚未提交落盘，不得提前收到 E3 候选消息
    refute_receive {:burst_shockwave_candidates, {30, 0}, _, _, _, _, _, _}, 100

    # 提交成功后手动触发延迟派发才真正派发
    :ok = e3_job.()
    assert_receive {:burst_shockwave_candidates, {30, 0}, _, 10, _, _, _, _}, 500
  end
end
