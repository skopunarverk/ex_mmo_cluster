defmodule MmoContracts.SovereigntyTest do
  @moduledoc """
  只测试（Sov-3 纯契约）：32 m 行政网格换算、`LandPolicy` 建地政策裁决、
  跨主权/跨安全等级边界拒绝与公会圈地权限校验。零数据库、零进程依赖。
  """
  use ExUnit.Case, async: true
  @moduletag :t0

  alias MmoContracts.Sovereignty

  test "32 m 行政网格换算对负坐标使用 floor_div，矩形覆盖格精确去重" do
    assert Sovereignty.cell_size_m() == 32
    assert Sovereignty.cell_of(0, 0) == {0, 0}
    assert Sovereignty.cell_of(31, 31) == {0, 0}
    assert Sovereignty.cell_of(32, 0) == {1, 0}
    assert Sovereignty.cell_of(-1, -1) == {-1, -1}
    assert Sovereignty.cell_of(-32, -32) == {-1, -1}
    assert Sovereignty.cell_of(-33, 0) == {-2, 0}

    assert Sovereignty.cells_in_rect({-2, 0}, {33, 31}) == [{-1, 0}, {0, 0}, {1, 0}]
  end

  test "城区与战区禁止自由圈地；郊野允许自由认领；跨主权或跨安全等级矩形被显式拒绝" do
    city = %{
      zone_id: 1,
      sovereign_id: 10,
      security_tier: :city,
      land_policy: Sovereignty.default_land_policy(:city, 10)
    }

    high_sec = %{
      zone_id: 2,
      sovereign_id: 10,
      security_tier: :high_sec,
      land_policy: Sovereignty.default_land_policy(:high_sec, 10)
    }

    warzone = %{
      zone_id: 3,
      sovereign_id: 10,
      security_tier: :warzone,
      land_policy: Sovereignty.default_land_policy(:warzone, 10)
    }

    actor = %{cid: 101, guild_id: 20, nation_id: 10, guild_permissions: [:claim_guild_plot]}

    assert {:error, :claim_policy_denied} =
             Sovereignty.evaluate_claim([city], actor, {{0, 0}, {15, 15}}, :character)

    assert {:error, :claim_policy_denied} =
             Sovereignty.evaluate_claim([warzone], actor, {{0, 0}, {15, 15}}, :character)

    assert :ok =
             Sovereignty.evaluate_claim([high_sec], actor, {{100, 100}, {115, 115}}, :character)

    # 跨不同安全等级（城区 + 高安）必须拒绝
    assert {:error, :claim_crosses_sovereignty_boundary} =
             Sovereignty.evaluate_claim([city, high_sec], actor, {{20, 0}, {40, 10}}, :character)
  end

  test "零安联盟主权区限制本盟成员、禁建圆盘与公会圈地权限校验" do
    null_alliance = %{
      zone_id: 4,
      sovereign_id: 99,
      security_tier: :null_sec,
      land_policy:
        Sovereignty.default_land_policy(:null_sec, 99)
        |> Map.put(:forbidden_radius_m, 50)
    }

    ally_builder = %{
      cid: 1,
      guild_id: 7,
      nation_id: 99,
      guild_permissions: [:build_on_guild_plot]
    }

    ally_officer = %{
      cid: 2,
      guild_id: 7,
      nation_id: 99,
      guild_permissions: [:claim_guild_plot]
    }

    outsider = %{cid: 3, guild_id: 8, nation_id: 10, guild_permissions: [:claim_guild_plot]}

    # 非本盟成员在 alliance_only 零安主权区被拒
    assert {:error, :sovereign_membership_required} =
             Sovereignty.evaluate_claim(
               [null_alliance],
               outsider,
               {{100, 100}, {120, 120}},
               :character
             )

    # 触及核心禁建圆盘被拒
    assert {:error, :claim_forbidden_zone} =
             Sovereignty.evaluate_claim(
               [null_alliance],
               ally_officer,
               {{10, 10}, {60, 60}},
               :character
             )

    # 无 claim_guild_plot 权限不能以公会名义圈地；有权限则放行
    assert {:error, :guild_claim_permission_required} =
             Sovereignty.evaluate_claim(
               [null_alliance],
               ally_builder,
               {{100, 100}, {120, 120}},
               :guild
             )

    assert :ok =
             Sovereignty.evaluate_claim(
               [null_alliance],
               ally_officer,
               {{100, 100}, {120, 120}},
               :guild
             )
  end
end
