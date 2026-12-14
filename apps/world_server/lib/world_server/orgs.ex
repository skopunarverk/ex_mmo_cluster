defmodule WorldServer.Orgs do
  @moduledoc """
  全局系统功能：组织与公会职位变更的跨服编排入口（Sov-1）。

  职责与边界：
  - 将写操作委托给唯一持久真值 `DataService.Orgs`；
  - 写入成功后立刻经 `WorldServer.Session.lookup_owners/2` 查出受影响在线角色的 `SceneServer.Movement.Player` 进程，
    热推送最新 `profile`（含 `guild_permissions`），维护“在线权限/立场即时生效、不依赖重登”的自维护不变量（设计稿 §3.3 T1）；
  - 不维护第二份在线进程表，也不在 `DataService` 反向依赖 `SceneServer`。
  """
  require Logger

  alias DataService.Orgs, as: OrgStore
  alias SceneServer.Movement.Player
  alias WorldServer.Session

  @doc "让角色加入组织并同步刷新其在线会话档案。"
  @spec join(pos_integer(), pos_integer(), keyword()) :: {:ok, struct(), map()} | {:error, term()}
  def join(cid, org_id, opts \\ []) do
    with {:ok, character} <- OrgStore.join(cid, org_id, Keyword.take(opts, [:role])) do
      sync = sync_online_members([cid], opts)
      {:ok, character, sync}
    end
  end

  @doc "让角色离开公会并同步刷新其在线会话档案。"
  @spec leave_guild(pos_integer(), keyword()) :: {:ok, struct(), map()} | {:error, term()}
  def leave_guild(cid, opts \\ []) do
    with {:ok, character} <- OrgStore.leave_guild(cid) do
      sync = sync_online_members([cid], opts)
      {:ok, character, sync}
    end
  end

  @doc "授予公会成员新职位，并立刻热刷新其在线会话权限。"
  @spec assign_role(pos_integer(), pos_integer(), pos_integer() | String.t(), keyword()) ::
          {:ok, map(), map()} | {:error, term()}
  def assign_role(org_id, cid, role_ref, opts \\ []) do
    with {:ok, assigned} <- OrgStore.assign_role(org_id, cid, role_ref) do
      sync = sync_online_members([cid], opts)
      {:ok, assigned, sync}
    end
  end

  @doc "更新公会职位原子权限，并向持有该职位的全部在线成员广播热刷新。"
  @spec update_role_permissions(
          pos_integer(),
          [MmoContracts.OrgPermissions.permission() | String.t()],
          keyword()
        ) :: {:ok, map(), map()} | {:error, term()}
  def update_role_permissions(role_id, permissions, opts \\ []) do
    with {:ok, role} <- OrgStore.update_role_permissions(role_id, permissions) do
      cids = OrgStore.role_member_cids(role_id)
      sync = sync_online_members(cids, opts)
      {:ok, role, sync}
    end
  end

  @doc "由执政公会创建玩家联盟，并立刻向该公会全部在线成员热推送最新顶层主权档案。"
  @spec create_alliance(String.t(), pos_integer(), keyword()) ::
          {:ok, struct(), map()} | {:error, term()}
  def create_alliance(name, executor_guild_id, opts \\ []) do
    with {:ok, alliance} <- OrgStore.create_alliance(name, executor_guild_id) do
      cids = OrgStore.member_cids(executor_guild_id)
      sync = sync_online_members(cids, opts)
      {:ok, alliance, sync}
    end
  end

  @doc "变更公会效忠的国家/联盟或退回自由中立，并立刻向该公会全部在线成员热推送最新档案。"
  @spec set_guild_sovereign(pos_integer(), pos_integer() | nil, keyword()) ::
          {:ok, struct(), map()} | {:error, term()}
  def set_guild_sovereign(guild_id, sovereign_id, opts \\ []) do
    with {:ok, guild} <- OrgStore.set_guild_sovereign(guild_id, sovereign_id) do
      cids = OrgStore.member_cids(guild_id)
      sync = sync_online_members(cids, opts)
      {:ok, guild, sync}
    end
  end

  @doc """
  向给定角色 ID 列表中的在线会话热推送最新阵营与权限档案。
  返回 `%{synced: [cid], offline: [cid], failed: [{cid, reason}]}`。
  """
  @spec sync_online_members([pos_integer()], keyword()) :: %{
          synced: [pos_integer()],
          offline: [pos_integer()],
          failed: [{pos_integer(), term()}]
        }
  def sync_online_members(cids, opts \\ []) when is_list(cids) do
    uniq_cids = cids |> Enum.filter(&(is_integer(&1) and &1 > 0)) |> Enum.uniq()

    if uniq_cids == [] do
      %{synced: [], offline: [], failed: []}
    else
      lookup_owners =
        Keyword.get(opts, :lookup_owners_fn, fn ids ->
          session_server = Keyword.get(opts, :session_server, Session)
          Session.lookup_owners(session_server, ids)
        end)

      refresh =
        Keyword.get(opts, :refresh_fn, fn pid, profile ->
          Player.refresh_org_profile(pid, profile)
        end)

      owners = lookup_owners.(uniq_cids)

      result =
        Enum.reduce(uniq_cids, %{synced: [], offline: [], failed: []}, fn cid, acc ->
          case Map.get(owners, cid) do
            %{pid: pid} when is_pid(pid) ->
              case OrgStore.profile_by_cid(cid) do
                nil ->
                  %{acc | failed: [{cid, :character_not_found} | acc.failed]}

                profile ->
                  case safe_refresh(refresh, pid, profile) do
                    :ok -> %{acc | synced: [cid | acc.synced]}
                    {:error, reason} -> %{acc | failed: [{cid, reason} | acc.failed]}
                  end
              end

            _ ->
              %{acc | offline: [cid | acc.offline]}
          end
        end)

      summary = %{
        synced: Enum.reverse(result.synced),
        offline: Enum.reverse(result.offline),
        failed: Enum.reverse(result.failed)
      }

      if summary.synced != [] or summary.failed != [] do
        Logger.info(
          "world_org_profile_synced synced=#{inspect(summary.synced, charlists: :as_lists)} offline=#{inspect(summary.offline, charlists: :as_lists)} failed=#{inspect(summary.failed, charlists: :as_lists)}"
        )
      end

      summary
    end
  end

  defp safe_refresh(refresh, pid, profile) do
    refresh.(pid, profile)
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end
end
