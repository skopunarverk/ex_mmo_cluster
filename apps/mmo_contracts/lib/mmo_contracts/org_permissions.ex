defmodule MmoContracts.OrgPermissions do
  @moduledoc """
  全局系统功能：玩家公会原子权限与预设职位的唯一契约定义（SSOT，零数据库依赖）。

  依据：`docs/10-active/cross-cutting/2026-12-14-nation-sovereignty-and-guild-structure-design.md` §4.2。
  `DataService.Orgs`（持久化）、`SceneServer.Movement.Player`（会话上下文）与 `VoxelRegion.Access`（写权裁决）
  共同消费本模块，避免在各处复制权限名称与默认职位表。
  """

  @type permission ::
          :invite_member
          | :kick_member
          | :manage_roles
          | :set_diplomacy
          | :declare_war
          | :manage_treasury
          | :set_tax
          | :build_on_guild_plot
          | :claim_guild_plot
          | :manage_sov_hub

  @all_permissions [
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
  ]

  import Bitwise
  @bits Enum.with_index(@all_permissions, fn p, i -> {p, 1 <<< i} end)
  @max_mask (1 <<< length(@all_permissions)) - 1

  @doc "按冻结顺序打包规范权限集合。"
  @spec to_mask([permission()] | MapSet.t(permission())) :: 0..1023
  def to_mask(perms) do
    for {p, bit} <- @bits, has?(perms, p), reduce: 0 do
      mask -> mask ||| bit
    end
  end

  @doc "拒绝未知位，按位序还原权限。"
  @spec from_mask(term()) :: {:ok, [permission()]} | {:error, :invalid_permission_mask}
  def from_mask(mask) when mask in 0..@max_mask,
    do: {:ok, for({p, bit} <- @bits, (mask &&& bit) != 0, do: p)}

  def from_mask(_), do: {:error, :invalid_permission_mask}

  @string_to_atom Map.new(@all_permissions, fn perm -> {Atom.to_string(perm), perm} end)

  @doc "全部 10 项规范原子权限列表。"
  @spec all() :: [permission()]
  def all, do: @all_permissions

  @doc "判定给定原子或字符串是否属于已冻结的原子权限集合。"
  @spec valid?(term()) :: boolean()
  def valid?(perm) when is_atom(perm), do: perm in @all_permissions
  def valid?(perm) when is_binary(perm), do: Map.has_key?(@string_to_atom, perm)
  def valid?(_), do: false

  @doc """
  校验并规范化权限列表（接受原子或字符串，去重并按字典序排序）。
  包含未知权限时显式返回 `{:error, {:invalid_permissions, invalid}}`。
  """
  @spec normalize(Enumerable.t()) ::
          {:ok, [permission()]} | {:error, {:invalid_permissions, [term()]}}
  def normalize(perms) when is_list(perms) do
    {valid, invalid} =
      Enum.reduce(perms, {[], []}, fn item, {ok_acc, bad_acc} ->
        case to_permission(item) do
          {:ok, perm} -> {[perm | ok_acc], bad_acc}
          :error -> {ok_acc, [item | bad_acc]}
        end
      end)

    case invalid do
      [] -> {:ok, valid |> Enum.uniq() |> Enum.sort()}
      bad -> {:error, {:invalid_permissions, Enum.reverse(bad)}}
    end
  end

  def normalize(other), do: {:error, {:invalid_permissions, [other]}}

  @doc "将已规范的原子权限列表转为可落库的字符串数组。"
  @spec to_strings([permission()]) :: [String.t()]
  def to_strings(perms) when is_list(perms), do: Enum.map(perms, &Atom.to_string/1)

  @doc "检查权限集合（列表或 MapSet）是否包含指定原子权限。"
  @spec has?([permission()] | MapSet.t(permission()) | nil, permission()) :: boolean()
  def has?(nil, _perm), do: false

  def has?(%MapSet{} = perms, perm) when is_atom(perm), do: MapSet.member?(perms, perm)

  def has?(perms, perm) when is_list(perms) and is_atom(perm) do
    Enum.any?(perms, fn
      ^perm -> true
      s when is_binary(s) -> Map.get(@string_to_atom, s) == perm
      _ -> false
    end)
  end

  @doc """
  新建玩家公会时自动初始化的 4 个预设职位（按 `priority` 升序，数值越小权限级别越高）：
  - `leader`（会长）：全权限；
  - `officer`（管理）：常规治理、金库、税率与公会地块权；
  - `builder`（工匠）：公会地块建造权（`build_on_guild_plot`）；
  - `member`（成员，默认职位）：无公会地块写权，需显式授权。
  """
  @spec preset_roles() :: [map()]
  def preset_roles do
    [
      %{
        system_key: "leader",
        name: "会长",
        priority: 0,
        is_default: false,
        permissions: Enum.sort(@all_permissions)
      },
      %{
        system_key: "officer",
        name: "管理",
        priority: 10,
        is_default: false,
        permissions:
          Enum.sort([
            :invite_member,
            :kick_member,
            :manage_roles,
            :set_diplomacy,
            :declare_war,
            :manage_treasury,
            :set_tax,
            :build_on_guild_plot,
            :claim_guild_plot
          ])
      },
      %{
        system_key: "builder",
        name: "工匠",
        priority: 50,
        is_default: false,
        permissions: [:build_on_guild_plot]
      },
      %{
        system_key: "member",
        name: "成员",
        priority: 100,
        is_default: true,
        permissions: []
      }
    ]
  end

  defp to_permission(perm) when is_atom(perm) do
    if perm in @all_permissions, do: {:ok, perm}, else: :error
  end

  defp to_permission(perm) when is_binary(perm) do
    case Map.fetch(@string_to_atom, perm) do
      {:ok, atom} -> {:ok, atom}
      :error -> :error
    end
  end

  defp to_permission(_), do: :error
end
