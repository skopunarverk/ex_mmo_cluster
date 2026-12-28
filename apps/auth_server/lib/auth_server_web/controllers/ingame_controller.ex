defmodule AuthServerWeb.IngameController do
  @moduledoc """
  Voxim 客户端的 HTTP 入口：登录签发令牌、批量 region 载荷、世界属性目录与已发布 prefab 列表。

  ## Route map

  - `POST /ingame/auto_login` -> `auto_login/2`（`dev_auto_login` 开启时）
  - `POST /ingame/voxel/regions` -> `voxel_regions/2`（Voxim R6，二进制批量 region 载荷）
  - `POST /ingame/voxel/prefabs` -> `voxel_prefabs/2`（Voxim D3-2，运行时发布的 prefab 列表）
  - `POST /playtest/{login,regions,prefabs,properties}` -> 邀请码身份的同一组入口
  """

  use AuthServerWeb, :controller
  require Logger

  alias WorldServer.WorldManager

  @doc "正式账号与显式开启的开发入口共享同一份在线目录。"
  def worlds(conn, _) do
    with :ok <- catalog_access(conn) do
      json(conn, %{
        default_world_id: VoxelRegion.WorldRegistry.default_world_id(),
        worlds: WorldManager.catalog_entries()
      })
    end
  end

  @doc "只提供已授权路由对应的不可变视觉包。"
  def fine32(conn, _) do
    conn = fetch_query_params(conn)

    with :ok <- catalog_access(conn),
         id when is_binary(id) and id != "" <- conn.query_params["world_id"],
         {:ok, ref} <- resolve_world_ref(conn),
         {:ok, {_, %{world_ref: ^ref, fine32: %{path: path, version: version, bytes: size}}}} <-
           WorldManager.lookup_route_by_world(id),
         true <- File.regular?(path) do
      tag = ~s("#{version}")
      conn = conn |> put_resp_header("etag", tag) |> put_resp_header("x-fine32-version", version)

      if Enum.any?(get_req_header(conn, "if-none-match"), &(&1 in [version, tag])) do
        send_resp(conn, 304, "")
      else
        conn
        |> put_resp_header("x-fine32-bytes", Integer.to_string(size))
        |> put_resp_content_type("application/octet-stream", nil)
        |> send_file(200, path)
      end
    else
      %Plug.Conn{} = denied -> denied
      {:error, :unknown_world} -> conn |> put_status(404) |> json(%{error: "unknown_world"})
      _ -> conn |> put_status(404) |> json(%{error: "fine32_unavailable"})
    end
  end

  defp catalog_access(%{assigns: %{account_context: _}}), do: :ok

  defp catalog_access(conn) do
    if Application.get_env(:auth_server, :dev_auto_login, false),
      do: :ok,
      else: conn |> put_status(403) |> json(%{error: "dev_auto_login_disabled"})
  end

  @doc "账号访问凭据已由 AccountAccess 校验，资源仍来自同一世界 owner。"
  def game_regions(%{assigns: %{account_context: _}} = conn, _), do: do_voxel_regions(conn)
  @doc "已认证账号读取同一正式 prefab 列表。"
  def game_prefabs(%{assigns: %{account_context: _}} = conn, _), do: do_voxel_prefabs(conn)

  @doc """
  Demo JSON auto-login. Upserts account+character then returns a signed token.

  响应 `%{token, cid, username}`；`cid` 是十进制字符串（与正式票据同一契约）。`/playtest/login` 共用同一响应。

  Gated by `config :auth_server, :dev_auto_login`. Responds 403 when disabled.
  """
  def auto_login(conn, params) do
    if Application.get_env(:auth_server, :dev_auto_login, false) do
      do_auto_login(conn, params)
    else
      conn
      |> put_status(:forbidden)
      |> json(%{error: "dev_auto_login_disabled"})
    end
  end

  @doc "使用接纳边界确认的邀请码身份登录，忽略请求中的自报昵称。"
  def playtest_login(%{assigns: %{playtest_username: username}} = conn, _params),
    do: do_auto_login(conn, %{"username" => username})

  @doc "已确认的受邀客户端读取权威 region；不依赖开发免密入口开关。"
  def playtest_regions(%{assigns: %{playtest_username: _}} = conn, _params),
    do: do_voxel_regions(conn)

  @doc "已确认的受邀客户端读取运行时发布的 prefab 列表。"
  def playtest_prefabs(%{assigns: %{playtest_username: _}} = conn, _params),
    do: do_voxel_prefabs(conn)

  @doc """
  Voxim R6：批量 region 载荷拉取（`application/octet-stream` 进出；线格式见 `MmoContracts.Voxel.Codec`）。

  后端是 `VoxelRegion.World`（烘焙文件 ⊕ overlay 日志，`VOXEL_REGION_ROOT`）；与其它 `/voxel/*` 一样只在 `dev_auto_login` 下开放。
  """
  def voxel_regions(conn, _params) do
    if Application.get_env(:auth_server, :dev_auto_login, false) do
      do_voxel_regions(conn)
    else
      conn
      |> put_status(:forbidden)
      |> json(%{error: "dev_auto_login_disabled"})
    end
  end

  defp do_auto_login(conn, params) do
    username = params["username"] |> normalize_username()

    cond do
      username == nil ->
        conn
        |> put_status(:bad_request)
        |> json(%{error: "invalid_username"})

      true ->
        case AuthServer.Accounts.upsert_dev(username) do
          {:ok, %{account: account, character: character}} ->
            token =
              username
              |> AuthServer.AuthWorker.build_session_claims(
                source: "ingame_auto_login",
                account_id: account.id,
                cid: character.id
              )
              |> AuthServer.AuthWorker.issue_token()

            # cid 与正式票据（Identity.game_ticket/3）同一契约：十进制字符串。雪花 id 超过 2^53，
            # 发 JSON 数字会被客户端读成 double 舍入，入场时 Gate 报 cid_mismatch。
            json(conn, %{token: token, cid: Integer.to_string(character.id), username: username})

          {:error, reason} ->
            Logger.warning("auto_login failed for #{username}: #{inspect(reason)}")

            conn
            |> put_status(:service_unavailable)
            |> json(%{error: "auto_login_failed"})
        end
    end
  end

  def voxel_prefabs(conn, _params) do
    if Application.get_env(:auth_server, :dev_auto_login, false) do
      do_voxel_prefabs(conn)
    else
      conn
      |> put_status(:forbidden)
      |> json(%{error: "dev_auto_login_disabled"})
    end
  end

  @doc "账号鉴权后的世界属性目录。"
  def game_properties(%{assigns: %{account_context: _}} = conn, _), do: do_voxel_properties(conn)

  @doc "邀请测试玩家的世界属性目录。"
  def playtest_properties(%{assigns: %{playtest_username: _}} = conn, _),
    do: do_voxel_properties(conn)

  @doc "仅开发自动登录开启时提供世界属性目录。"
  def voxel_properties(conn, _) do
    if Application.get_env(:auth_server, :dev_auto_login, false),
      do: do_voxel_properties(conn),
      else: conn |> put_status(:forbidden) |> json(%{error: "dev_auto_login_disabled"})
  end

  defp do_voxel_properties(conn) do
    with {:ok, world_ref} <- resolve_world_ref(conn),
         {:ok, bytes} <- VoxelRegion.World.property_catalog_bytes(world_ref) do
      digest = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

      conn
      |> put_resp_content_type("application/octet-stream", nil)
      |> put_resp_header("x-property-catalog-sha256", digest)
      |> send_resp(200, bytes)
    else
      {:error, :unknown_world} ->
        conn |> put_status(:not_found) |> json(%{error: "unknown_world"})

      {:error, reason} ->
        properties_unavailable(conn, reason)
    end
  catch
    :exit, reason -> properties_unavailable(conn, reason)
  end

  defp properties_unavailable(conn, reason) do
    Logger.warning(%{
      event: :voxel_properties_unavailable,
      world_id: conn.query_params["world_id"],
      reason: reason
    })

    conn |> put_status(:service_unavailable) |> json(%{error: "voxel_properties_unavailable"})
  end

  defp do_voxel_prefabs(conn) do
    result =
      with {:ok, world_ref} <- resolve_world_ref(conn) do
        VoxelRegion.World.published_prefabs(world_ref)
      end

    case result do
      rows when is_list(rows) ->
        conn
        |> put_resp_content_type("application/octet-stream")
        |> send_resp(200, MmoContracts.Voxel.Codec.encode_prefab_list(rows))

      {:error, :unknown_world} ->
        conn
        |> put_status(:not_found)
        |> json(%{error: "unknown_world"})

      {:error, reason} ->
        prefabs_unavailable(conn, reason)
    end
  catch
    :exit, reason -> prefabs_unavailable(conn, reason)
  end

  defp prefabs_unavailable(conn, reason) do
    Logger.warning(%{
      event: :voxel_prefabs_unavailable,
      world_id: conn.query_params["world_id"],
      reason: reason
    })

    conn
    |> put_status(:service_unavailable)
    |> json(%{error: "voxel_prefabs_unavailable"})
  end

  defp do_voxel_regions(conn) do
    {:ok, body, conn} = Plug.Conn.read_body(conn, length: 16_000_000, read_length: 1_000_000)

    world_id = conn.query_params["world_id"]
    main = VoxelRegion.WorldRegistry.default_world_id()

    result =
      case VoxelRegion.ShardRouter.configured() do
        %{} = router when world_id in [nil, "", main] ->
          VoxelRegion.ShardRouter.serve(router, body)

        _ ->
          with {:ok, world_ref} <- resolve_world_ref(conn) do
            VoxelRegion.World.serve(world_ref, body)
          end
      end

    case result do
      {:ok, reply} ->
        conn
        |> put_resp_content_type("application/octet-stream")
        |> send_resp(200, reply)

      {:error, :invalid_request} ->
        send_resp(conn, 400, "invalid_request")

      {:error, :unknown_world} ->
        conn
        |> put_status(:not_found)
        |> json(%{error: "unknown_world"})

      _ ->
        conn
        |> put_status(:service_unavailable)
        |> json(%{error: "voxel_region_root_unavailable"})
    end
  catch
    :exit, _reason ->
      conn
      |> put_status(:service_unavailable)
      |> json(%{error: "voxel_region_root_unavailable"})
  end

  # 多体素域路由：显式携带 `world_id` 时按 `WorldRegistry` 寻址（如浮空岛 `"galaxia"` 或动态沙盒）；
  # 非 dev_auto_login 生产入口只放行主世界与共享主世界账号域（含 `:mmo` 与 `:floating_island`），
  # 防止 `:isolated` 隔离沙盒被生产端点越权读取。
  defp resolve_world_ref(conn) do
    conn = Plug.Conn.fetch_query_params(conn)

    case Map.get(conn.query_params, "world_id") do
      world_id when is_binary(world_id) and byte_size(world_id) > 0 ->
        with {:ok, world_ref} <- VoxelRegion.WorldRegistry.fetch(world_id),
             :ok <- authorize_world_read(world_ref) do
          {:ok, world_ref}
        end

      _ ->
        scene_id = Application.fetch_env!(:auth_server, :voxel_scene_id)

        with {:ok, %{world_ref: world_ref}} <- WorldServer.Movement.route(scene_id) do
          {:ok, world_ref}
        end
    end
  end

  defp authorize_world_read(world_ref) do
    if Application.get_env(:auth_server, :dev_auto_login, false) do
      :ok
    else
      case VoxelRegion.World.world_profile(world_ref) do
        nil -> :ok
        %MmoContracts.WorldProfile{isolation: %{account_isolation: :shared_mmo}} -> :ok
        _ -> {:error, :unknown_world}
      end
    end
  end

  defp normalize_username(value) when is_binary(value) do
    trimmed = String.trim(value)

    cond do
      trimmed == "" -> nil
      String.length(trimmed) > 32 -> nil
      true -> trimmed
    end
  end

  defp normalize_username(_), do: nil
end
