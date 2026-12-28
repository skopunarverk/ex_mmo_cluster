defmodule MmoContracts.WorldProfileTest do
  @moduledoc """
  契约：验证 `MmoContracts.WorldProfile` 的预设构造、信任边界一次校验（依赖图、账本硬隔离、
  未知键拒绝、非法标量拒绝）以及运行期热调参只允许修改热字段并递增版本号。
  层次：纯算法与契约测试（`@moduletag :t0`），不启动任何进程或数据库。
  """

  use ExUnit.Case, async: true

  @moduletag :t0

  alias MmoContracts.{Session, WorldProfile}

  defp sample_movement_profile(overrides) do
    base = %Session.Profile{
      radius: 0.4,
      half_height: 0.9,
      speed: 5.5,
      acceleration: 20.0,
      braking: 20.0,
      air_braking: 2.0,
      friction: 8.0,
      braking_friction_factor: 1.0,
      air_control: 0.35,
      gravity: 9.81,
      jump_speed: 6.0,
      step_height: 0.5,
      snap_distance: 0.25,
      skin: 0.02,
      slope_radians: 0.85,
      mass_kg: 70.0,
      ground_slide_friction: 0.6,
      air_drag_coeff: 0.02,
      max_speed_mps: 30.0,
      fixed_hz: 60
    }

    struct!(base, overrides)
  end

  describe "presets" do
    test "mmo_default/0 构造主世界完整 MMO 预设并通过校验" do
      assert {:ok, profile} = WorldProfile.mmo_default()
      assert profile.world_id == "main"
      assert profile.kind == :mmo
      assert profile.profile_revision == 0
      assert WorldProfile.module_enabled?(profile, :thermal)
      assert WorldProfile.module_enabled?(profile, :sovereignty)
      assert WorldProfile.module_enabled?(profile, :economy)
      assert WorldProfile.module_enabled?(profile, :mobs)
      assert WorldProfile.body_mode(profile) == :full_sim
      refute WorldProfile.creative_supply?(profile)
      refute WorldProfile.isolated_account?(profile)
      assert profile.quota.idle_ttl_s == :infinity
    end

    test "sandbox_default/2 剥离 MMO 社会包袱并启用隔离与无限供料" do
      assert {:ok, profile} = WorldProfile.sandbox_default("sbx_alpha")
      assert profile.world_id == "sbx_alpha"
      assert profile.kind == :sandbox
      assert profile.template == {:flat, %{size_m: 256}}
      refute WorldProfile.module_enabled?(profile, :sovereignty)
      refute WorldProfile.module_enabled?(profile, :economy)
      refute WorldProfile.module_enabled?(profile, :mobs)
      refute WorldProfile.module_enabled?(profile, :weather)
      assert WorldProfile.module_enabled?(profile, :thermal)
      assert WorldProfile.module_enabled?(profile, :liquid)
      assert WorldProfile.module_enabled?(profile, :mechanisms)
      assert WorldProfile.module_enabled?(profile, :vehicles)
      assert WorldProfile.body_mode(profile) == :invulnerable
      assert WorldProfile.creative_supply?(profile)
      assert WorldProfile.isolated_account?(profile)
      assert profile.rules.inventory_entry_policy == :empty
      assert profile.isolation.storage_mode == :snapshot_reset
      assert is_integer(profile.quota.idle_ttl_s) and profile.quota.idle_ttl_s > 0
    end
  end

  describe "trust boundary validation" do
    test "显式拒绝模块依赖缺失（magic/circuit 依赖 thermal，pvp:sovereignty 依赖 sovereignty）" do
      assert {:error, {:missing_dependency, :magic, :thermal}} =
               WorldProfile.sandbox_default("sbx_no_thermal_magic", %{
                 modules: %{thermal: false, circuit: false, magic: true}
               })

      assert {:error, {:missing_dependency, :circuit, :thermal}} =
               WorldProfile.sandbox_default("sbx_no_thermal_circuit", %{
                 modules: %{thermal: false, magic: false, circuit: true}
               })

      assert {:error, {:missing_dependency, :pvp_sovereignty, :sovereignty}} =
               WorldProfile.sandbox_default("sbx_pvp_sov", %{
                 rules: %{pvp: :sovereignty}
               })
    end

    test "显式拒绝创意模式或非持久存储绑定主世界共享账本" do
      assert {:error, :creative_requires_isolated_account} =
               WorldProfile.mmo_default(%{
                 rules: %{supply_mode: :creative_unlimited}
               })

      assert {:error, :non_persistent_requires_isolated_account} =
               WorldProfile.mmo_default(%{
                 isolation: %{storage_mode: :ephemeral}
               })

      assert {:error, :non_persistent_requires_isolated_account} =
               WorldProfile.mmo_default(%{
                 isolation: %{storage_mode: :snapshot_reset}
               })
    end

    test "显式拒绝非法 world_id（空串、单点/路径穿越、过长）与非法模板" do
      assert {:error, :invalid_world_id} = WorldProfile.sandbox_default("")
      assert {:error, :invalid_world_id} = WorldProfile.sandbox_default(".")
      assert {:error, :invalid_world_id} = WorldProfile.sandbox_default(".hidden")
      assert {:error, :invalid_world_id} = WorldProfile.sandbox_default("../escape")
      assert {:error, :invalid_world_id} = WorldProfile.sandbox_default("a/b")
      assert {:error, :invalid_world_id} = WorldProfile.sandbox_default(String.duplicate("x", 65))

      assert {:error, :invalid_template} =
               WorldProfile.sandbox_default("sbx_zero_flat", %{template: {:flat, %{size_m: 0}}})

      assert {:error, :invalid_template} =
               WorldProfile.sandbox_default("sbx_bad_slice", %{
                 template: {:slice_from, "main", {{10, 0, 0}, {5, 10, 10}}}
               })
    end

    test "显式拒绝拼写错误或未知配置键（fail-closed）" do
      assert {:error, {:unknown_keys, :modules, [:thremal]}} =
               WorldProfile.sandbox_default("sbx_typo", %{
                 modules: %{thremal: false}
               })

      assert {:error, {:unknown_keys, :rules, [:god_mode]}} =
               WorldProfile.sandbox_default("sbx_typo_rule", %{
                 rules: %{god_mode: true}
               })
    end

    test "显式拒绝未开放的入场背包策略、未实现的地形编辑权限与非法数值标量" do
      assert {:error, {:unsupported_inventory_entry_policy, :readonly_mirror}} =
               WorldProfile.sandbox_default("sbx_mirror", %{
                 rules: %{inventory_entry_policy: :readonly_mirror}
               })

      assert {:error, {:unsupported_terrain_edit, :owner_only}} =
               WorldProfile.sandbox_default("sbx_owner_only", %{
                 rules: %{terrain_edit: :owner_only}
               })

      assert {:error, {:unsupported_terrain_edit, :allowlist}} =
               WorldProfile.sandbox_default("sbx_allowlist", %{
                 rules: %{terrain_edit: :allowlist}
               })

      assert {:error, {:invalid_rule, :terrain_edit}} =
               WorldProfile.sandbox_default("sbx_bad_edit", %{
                 rules: %{terrain_edit: :bogus}
               })

      assert {:error, {:invalid_sim_param, :structure_hp_scale}} =
               WorldProfile.sandbox_default("sbx_bad_scale", %{
                 sim_params: %{structure_hp_scale: 0.0}
               })

      assert {:error, {:invalid_quota, :idle_ttl_s}} =
               WorldProfile.sandbox_default("sbx_bad_ttl", %{
                 quota: %{idle_ttl_s: 0}
               })
    end

    test "flat_l0_box 与平地配额校验对深地基（floor_depth_m=64，3 层 Y）保持唯一公式一致" do
      assert {{-1, -2, -1}, {1, 1, 1}} = WorldProfile.flat_l0_box(128, 64)

      # 128 m × 3 层 Y = 2*3*2 = 12 个 L0 区域；配额 11 时必须被拒，配额 12 时放行
      assert {:error, :flat_exceeds_resident_quota} =
               WorldProfile.sandbox_default("sbx_deep_over", %{
                 template: {:flat, %{size_m: 128, floor_depth_m: 64}},
                 quota: %{max_resident_regions: 11}
               })

      assert {:ok, _} =
               WorldProfile.sandbox_default("sbx_deep_fit", %{
                 template: {:flat, %{size_m: 128, floor_depth_m: 64}},
                 quota: %{max_resident_regions: 12}
               })
    end

    test "支持自定义合法 movement_profile 并拒绝非法物理标量" do
      lunar = sample_movement_profile(%{gravity: 1.62, jump_speed: 8.5})

      assert {:ok, profile} =
               WorldProfile.sandbox_default("sbx_moon", %{movement_profile: lunar})

      assert profile.movement_profile.gravity == 1.62

      bad_gravity = sample_movement_profile(%{gravity: -1.0})

      assert {:error, :invalid_movement_profile} =
               WorldProfile.sandbox_default("sbx_bad_moon", %{movement_profile: bad_gravity})

      bad_speed = sample_movement_profile(%{max_speed_mps: 3.0})

      assert {:error, :invalid_movement_profile} =
               WorldProfile.sandbox_default("sbx_bad_max_speed", %{movement_profile: bad_speed})

      bad_slope = sample_movement_profile(%{slope_radians: :math.pi() / 2})

      assert {:error, :invalid_movement_profile} =
               WorldProfile.sandbox_default("sbx_bad_slope", %{movement_profile: bad_slope})
    end
  end

  describe "runtime updates" do
    test "允许热调 rules / movement_profile / sim_params 并递增 profile_revision；空更新不递增" do
      {:ok, profile} = WorldProfile.sandbox_default("sbx_live")
      assert {:ok, ^profile} = WorldProfile.apply_runtime_update(profile, %{})
      lunar = sample_movement_profile(%{gravity: 1.62})

      assert {:ok, updated} =
               WorldProfile.apply_runtime_update(profile, %{
                 rules: %{terrain_edit: :disabled, friendly_fire: true},
                 movement_profile: lunar,
                 sim_params: %{damage_scale: 0.0}
               })

      assert updated.profile_revision == 1
      assert updated.rules.terrain_edit == :disabled
      assert updated.rules.friendly_fire == true
      assert updated.movement_profile.gravity == 1.62
      assert updated.sim_params.damage_scale == 0.0
    end

    test "拒绝在运行期热改启动期冻结字段" do
      {:ok, profile} = WorldProfile.sandbox_default("sbx_frozen")

      assert {:error, {:frozen_field, :modules}} =
               WorldProfile.apply_runtime_update(profile, %{modules: %{mobs: true}})

      assert {:error, {:frozen_field, :isolation}} =
               WorldProfile.apply_runtime_update(profile, %{
                 isolation: %{account_isolation: :shared_mmo}
               })

      assert {:error, {:frozen_field, :world_id}} =
               WorldProfile.apply_runtime_update(profile, %{world_id: "main"})
    end

    test "运行期热调同样强制执行跨段安全不变量" do
      {:ok, main} = WorldProfile.mmo_default()

      assert {:error, :creative_requires_isolated_account} =
               WorldProfile.apply_runtime_update(main, %{
                 rules: %{supply_mode: :creative_unlimited}
               })
    end

    test "flat 模板校验尺寸偶性、范围、底深与驻留配额边界" do
      assert {:error, :invalid_template} =
               WorldProfile.sandbox_default("sbx_odd", %{template: {:flat, %{size_m: 15}}})

      assert {:error, :invalid_template} =
               WorldProfile.sandbox_default("sbx_tiny", %{template: {:flat, %{size_m: 8}}})

      assert {:error, :invalid_template} =
               WorldProfile.sandbox_default("sbx_huge", %{template: {:flat, %{size_m: 4096}}})

      assert {:error, :invalid_template} =
               WorldProfile.sandbox_default("sbx_bad_depth", %{
                 template: {:flat, %{size_m: 64, floor_depth_m: 0}}
               })

      assert {:error, :flat_exceeds_resident_quota} =
               WorldProfile.sandbox_default("sbx_over_quota", %{
                 template: {:flat, %{size_m: 1024}},
                 quota: %{max_resident_regions: 256}
               })

      assert {:ok, _} =
               WorldProfile.sandbox_default("sbx_min", %{
                 template: {:flat, %{size_m: 16, floor_depth_m: 4}}
               })
    end
  end

  @tag :tmp_dir
  test "城市模板只接受存在的部署路径和常驻共享 MMO", %{tmp_dir: dir} do
    params = %{
      bundle_dir: dir,
      fine32_path: __ENV__.file,
      display_name: "City",
      subtitle: "Port",
      badge: "Fine32"
    }

    attrs = %{world_id: "city", template: {:city_bundle, params}}
    assert {:ok, %{quota: %{idle_ttl_s: :infinity}}} = WorldProfile.mmo_default(attrs)

    assert {:ok, _} =
             WorldProfile.mmo_default(%{
               attrs
               | template: {:city_bundle, %{params | fine32_path: nil}}
             })

    for invalid <- [
          %{bundle_dir: dir <> "/.."},
          %{fine32_path: dir},
          %{bundle_dir: dir <> "/absent"},
          %{badge: ""},
          %{extra: 1}
        ] do
      assert {:error, :invalid_template} =
               WorldProfile.mmo_default(%{
                 attrs
                 | template: {:city_bundle, Map.merge(params, invalid)}
               })
    end

    for invalid <- [
          %{kind: :sandbox},
          %{isolation: %{account_isolation: :isolated}},
          %{quota: %{idle_ttl_s: 3}}
        ] do
      assert {:error, :invalid_city_profile} = WorldProfile.mmo_default(Map.merge(attrs, invalid))
    end
  end
end
