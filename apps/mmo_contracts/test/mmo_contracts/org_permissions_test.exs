defmodule MmoContracts.OrgPermissionsTest do
  @moduledoc """
  只测试：组织原子权限与预设职位的纯契约（`MmoContracts.OrgPermissions`），零数据库依赖。
  """
  use ExUnit.Case, async: true
  @moduletag :t0

  alias MmoContracts.OrgPermissions

  test "包含全部 10 项规范原子权限且去重" do
    all = OrgPermissions.all()

    assert length(all) == 10
    assert Enum.uniq(all) == all

    for perm <- [
          :invite_member,
          :kick_member,
          :manage_roles,
          :set_diplomacy,
          :declare_war,
          :manage_treasury,
          :set_tax,
          :build_on_guild_plot,
          :claim_guild_plot,
          :manage_sov_hub
        ] do
      assert perm in all
      assert OrgPermissions.valid?(perm)
      assert OrgPermissions.valid?(Atom.to_string(perm))
    end

    refute OrgPermissions.valid?(:fly_to_moon)
    refute OrgPermissions.valid?("fly_to_moon")
  end

  test "normalize 校验输入并返回规范化有序原子列表；非法项显式拒绝" do
    assert {:ok, [:build_on_guild_plot, :invite_member]} =
             OrgPermissions.normalize(["invite_member", :build_on_guild_plot, "invite_member"])

    assert {:ok, []} = OrgPermissions.normalize([])

    assert {:error, {:invalid_permissions, ["unknown_perm"]}} =
             OrgPermissions.normalize(["build_on_guild_plot", "unknown_perm"])
  end

  test "预设职位满足权限分层契约：member 默认无建地权，builder 有 build_on_guild_plot，leader 拥有全部权限" do
    presets = OrgPermissions.preset_roles()
    by_key = Map.new(presets, &{&1.system_key, &1})

    assert Map.keys(by_key) |> Enum.sort() == ["builder", "leader", "member", "officer"]
    assert by_key["leader"].priority < by_key["officer"].priority
    assert by_key["officer"].priority < by_key["builder"].priority
    assert by_key["builder"].priority < by_key["member"].priority

    assert Enum.sort(by_key["leader"].permissions) == Enum.sort(OrgPermissions.all())
    assert OrgPermissions.has?(by_key["builder"].permissions, :build_on_guild_plot)
    refute OrgPermissions.has?(by_key["builder"].permissions, :manage_treasury)
    refute OrgPermissions.has?(by_key["member"].permissions, :build_on_guild_plot)
    assert by_key["member"].is_default == true
  end
end
