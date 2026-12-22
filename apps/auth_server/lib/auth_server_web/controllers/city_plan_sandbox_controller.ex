defmodule AuthServerWeb.CityPlanSandboxController do
  @moduledoc """
  城市规划沙盒工作副本 HTTP 入口（供 Voxim 规划台直连，与 `POST /ingame/voxel/regions?world_id=...` 配合）。

  ## Route map

  - `POST /ingame/city_plan/sandbox/open` — 从活世界切出待建地块副本并注册至 `WorldRegistry`
  - `GET /ingame/city_plan/sandbox/:id` — 查询沙盒状态与基线 `source_seq`
  - `GET /ingame/city_plan/sandbox/:id/changes` — 按 `since_seq` 拉取静置物理/涌现增量脏区与可选局部水尺/光照探针
  - `POST /ingame/city_plan/sandbox/:id/apply` — 增量 Diff 编译并更新沙盒 World，返回 `dirty_regions`
  - `POST /ingame/city_plan/sandbox/:id/validate` — 在真实地块基线上执行纯只读编译校验
  - `POST /ingame/city_plan/sandbox/:id/refresh` — 从活世界刷新外部变化并重演当前规划（409 冲突同步回传已落盘远端外改的 `dirty_regions`）
  - `POST /ingame/city_plan/sandbox/:id/publish` — 导出 VXPL 并经 `World.parcel_install/4` 安装回活世界
  - `DELETE /ingame/city_plan/sandbox/:id` — 关闭沙盒并清理隔离世界与临时目录
  """

  use AuthServerWeb, :controller
  require Logger

  alias MmoContracts.CityPlan
  alias VoxelRegion.CityPlan.Sandbox

  @doc "打开（或复用）城市规划沙盒工作副本。"
  def open(conn, params) do
    with :ok <- ensure_dev_enabled(conn),
         {:ok, source_world} <- resolve_live_world(),
         {:ok, opts} <- parse_open_opts(params, source_world),
         {:ok, summary} <- Sandbox.open(opts) do
      json(conn, serialize_response(summary))
    else
      {:halt, conn} -> conn
      {:error, reason} -> render_error(conn, reason)
    end
  end

  @doc "查询指定沙盒状态摘要。"
  def show(conn, %{"id" => id}) do
    with :ok <- ensure_dev_enabled(conn),
         {:ok, summary} <- Sandbox.status(id) do
      json(conn, serialize_response(summary))
    else
      {:halt, conn} -> conn
      {:error, reason} -> render_error(conn, reason, id)
    end
  end

  @doc "按 `since_seq` 增量拉取静置模拟/涌现的新提交脏区，支持可选 `probe_box` 水尺与属性行观测。"
  def changes(conn, %{"id" => id} = params) do
    with :ok <- ensure_dev_enabled(conn),
         {:ok, since_seq} <- parse_since_seq(params["since_seq"]),
         {:ok, probe_opts} <- parse_probe_box_opt(params["probe_box"]),
         {:ok, result} <- Sandbox.changes_since(id, since_seq, probe_opts) do
      json(conn, serialize_response(result))
    else
      {:halt, conn} -> conn
      {:error, reason} -> render_error(conn, reason, id)
    end
  end

  @doc "提交新版 `CityPlan` JSON，执行最小增量 Diff 落地并返回 `dirty_regions`（支持 `expected_revision` 与 `expected_session_nonce` 核验）。"
  def apply_plan(conn, %{"id" => id} = params) do
    with :ok <- ensure_dev_enabled(conn),
         {:ok, plan} <- parse_plan_param(params),
         {:ok, apply_opts} <- parse_publish_opts(params),
         {:ok, summary} <- Sandbox.apply_plan(id, plan, apply_opts) do
      json(conn, serialize_response(summary))
    else
      {:halt, conn} -> conn
      {:error, reason} -> render_error(conn, reason, id)
    end
  end

  @doc "在沙盒真实场地基线上执行纯只读编译校验（不修改沙盒 World 或修订号）。"
  def validate_plan(conn, %{"id" => id} = params) do
    with :ok <- ensure_dev_enabled(conn),
         {:ok, plan} <- parse_plan_param(params),
         {:ok, report} <- Sandbox.validate_plan(id, plan) do
      json(conn, serialize_response(report))
    else
      {:halt, conn} -> conn
      {:error, reason} -> render_error(conn, reason, nil)
    end
  end

  @doc "从活世界拉取最新地块基线，合并外部变化并重演当前 `CityPlan`。"
  def refresh(conn, %{"id" => id}) do
    with :ok <- ensure_dev_enabled(conn),
         {:ok, summary} <- Sandbox.refresh_from_live(id) do
      json(conn, serialize_response(summary))
    else
      {:halt, conn} -> conn
      {:error, reason} -> render_error(conn, reason, id)
    end
  end

  @doc "将沙盒工作副本导出为 VXPL 并安装回活世界（支持可选 expected_revision 核验）。"
  def publish(conn, %{"id" => id} = params) do
    with :ok <- ensure_dev_enabled(conn),
         {:ok, key} <- parse_publish_key(params),
         {:ok, pub_opts} <- parse_publish_opts(params),
         {:ok, result} <- Sandbox.publish_to_live(id, key, pub_opts) do
      json(conn, serialize_response(result))
    else
      {:halt, conn} -> conn
      {:error, reason} -> render_error(conn, reason, id)
    end
  end

  @doc "关闭沙盒并释放其隔离 World 与临时目录。"
  def delete(conn, %{"id" => id}) do
    with :ok <- ensure_dev_enabled(conn),
         :ok <- Sandbox.close(id) do
      json(conn, %{ok: true, sandbox_id: id})
    else
      {:halt, conn} -> conn
      {:error, reason} -> render_error(conn, reason, id)
    end
  end

  # ---- 参数校验与响应序列化 ----

  defp ensure_dev_enabled(conn) do
    if Application.get_env(:auth_server, :dev_auto_login, false) do
      :ok
    else
      {:halt, conn |> put_status(:forbidden) |> json(%{error: "dev_auto_login_disabled"})}
    end
  end

  defp resolve_live_world do
    scene_id = Application.fetch_env!(:auth_server, :voxel_scene_id)

    case WorldServer.Movement.route(scene_id) do
      {:ok, %{world_ref: world_ref}} -> {:ok, world_ref}
      _ -> {:error, :live_world_unavailable}
    end
  end

  defp parse_open_opts(params, source_world) do
    base_opts = [source_world: source_world]

    base_opts =
      case params["sandbox_id"] do
        id when is_binary(id) and byte_size(id) > 0 -> Keyword.put(base_opts, :sandbox_id, id)
        _ -> base_opts
      end

    cond do
      Map.has_key?(params, "plan") or Map.has_key?(params, "plan_json") ->
        with {:ok, plan} <- parse_plan_param(params),
             {:ok, box_opt} <-
               parse_optional_enclosing_box(params["bounds_macro_xyz"], plan.bounds_macro_xyz) do
          opts = Keyword.put(base_opts, :plan, plan)
          opts = if box_opt, do: Keyword.put(opts, :box, box_opt), else: opts
          {:ok, opts}
        end

      is_list(params["bounds_macro_xyz"]) ->
        with {:ok, box} <- parse_box(params["bounds_macro_xyz"]) do
          {:ok, Keyword.put(base_opts, :box, box)}
        end

      true ->
        {:error, :missing_plan_or_bounds}
    end
  end

  # 客户端 open 同时带余量工作盒与 plan 时，取二者最小外包盒（确保后续移建筑扩界不撞 site_box_too_small）
  defp parse_optional_enclosing_box(nil, _plan_box), do: {:ok, nil}

  defp parse_optional_enclosing_box(raw_box, {{px0, py0, pz0}, {px1, py1, pz1}}) do
    with {:ok, {{bx0, by0, bz0}, {bx1, by1, bz1}}} <- parse_box(raw_box) do
      {:ok,
       {{min(bx0, px0), min(by0, py0), min(bz0, pz0)},
        {max(bx1, px1), max(by1, py1), max(bz1, pz1)}}}
    end
  end

  defp parse_plan_param(%{"plan" => plan_map}) when is_map(plan_map), do: CityPlan.new(plan_map)
  defp parse_plan_param(%{"plan_json" => raw}) when is_binary(raw), do: CityPlan.from_json(raw)
  defp parse_plan_param(_), do: {:error, :missing_plan}

  defp parse_box([[x0, y0, z0], [x1, y1, z1]])
       when is_integer(x0) and is_integer(y0) and is_integer(z0) and
              is_integer(x1) and is_integer(y1) and is_integer(z1) and
              x0 < x1 and y0 < y1 and z0 < z1,
       do: {:ok, {{x0, y0, z0}, {x1, y1, z1}}}

  defp parse_box(_), do: {:error, :invalid_bounds_macro_xyz}

  defp parse_publish_key(%{"key" => key}) when is_binary(key) and byte_size(key) > 0,
    do: {:ok, key}

  defp parse_publish_key(_), do: {:error, :missing_publish_key}

  # HTTP 写边界强制校验 expected_revision 与 expected_session_nonce，杜绝同名重开或无代际旧请求串写（P0-4）
  defp parse_publish_opts(params) do
    with {:ok, rev_opts} <- parse_expected_revision_opt(params),
         {:ok, nonce_opts} <- parse_session_nonce_opt(params) do
      {:ok, rev_opts ++ nonce_opts}
    end
  end

  defp parse_expected_revision_opt(%{"expected_revision" => rev})
       when is_integer(rev) and rev >= 0,
       do: {:ok, [expected_revision: rev]}

  defp parse_expected_revision_opt(_),
    do: {:error, :invalid_expected_revision}

  defp parse_session_nonce_opt(%{"expected_session_nonce" => nonce})
       when is_binary(nonce) and byte_size(nonce) > 0,
       do: {:ok, [expected_session_nonce: nonce]}

  defp parse_session_nonce_opt(_),
    do: {:error, :invalid_expected_session_nonce}

  defp parse_since_seq(nil), do: {:ok, 0}
  defp parse_since_seq(n) when is_integer(n) and n >= 0, do: {:ok, n}

  defp parse_since_seq(raw) when is_binary(raw) do
    case Integer.parse(raw) do
      {n, ""} when n >= 0 -> {:ok, n}
      _ -> {:error, :invalid_since_seq}
    end
  end

  defp parse_since_seq(_), do: {:error, :invalid_since_seq}

  # 支持查询串 probe_box=x0,y0,z0,x1,y1,z1
  defp parse_probe_box_opt(nil), do: {:ok, []}
  defp parse_probe_box_opt(""), do: {:ok, []}

  defp parse_probe_box_opt(raw) when is_binary(raw) do
    parts =
      raw
      |> String.split(",", trim: true)
      |> Enum.map(&Integer.parse/1)

    case parts do
      [{x0, ""}, {y0, ""}, {z0, ""}, {x1, ""}, {y1, ""}, {z1, ""}]
      when x0 < x1 and y0 < y1 and z0 < z1 ->
        {:ok, [probe_box: {{x0, y0, z0}, {x1, y1, z1}}]}

      _ ->
        {:error, :invalid_probe_box}
    end
  end

  defp parse_probe_box_opt(_), do: {:error, :invalid_probe_box}

  defp serialize_response(map) when is_map(map) do
    Map.new(map, fn
      {:bounds_macro_xyz, {{x0, y0, z0}, {x1, y1, z1}}} ->
        {"bounds_macro_xyz", [[x0, y0, z0], [x1, y1, z1]]}

      {:dirty_regions, list} when is_list(list) ->
        {"dirty_regions", Enum.map(list, fn {lvl, {rx, ry, rz}} -> [lvl, rx, ry, rz] end)}

      {:live_receipt, receipt} when is_map(receipt) ->
        base = %{
          "seq" => Map.get(receipt, :seq),
          "cells" => Map.get(receipt, :cells),
          "instances" => Map.get(receipt, :instances),
          "attachments" => Map.get(receipt, :attachments)
        }

        payload =
          case Map.get(receipt, :source_tag) do
            %{sandbox_id: sb, session_nonce: nonce, revision: rev} ->
              Map.put(base, "source_tag", %{
                "sandbox_id" => sb,
                "session_nonce" => nonce,
                "revision" => rev
              })

            _ ->
              base
          end

        {"live_receipt", payload}

      {:skipped_optional, items} when is_list(items) ->
        {"skipped_optional",
         Enum.map(items, fn item ->
           %{"id" => item.id, "reason" => inspect(item.reason)}
         end)}

      {:telemetry, nil} ->
        {"telemetry", nil}

      {:telemetry, tel} when is_map(tel) ->
        {"telemetry", serialize_telemetry(tel)}

      {k, v} ->
        {to_string(k), v}
    end)
  end

  defp serialize_telemetry(tel) do
    Map.new(tel, fn
      {:probe_box, {{x0, y0, z0}, {x1, y1, z1}}} -> {"probe_box", [[x0, y0, z0], [x1, y1, z1]]}
      {k, v} -> {to_string(k), v}
    end)
  end

  defp render_error(conn, reason, sandbox_id \\ nil)

  defp render_error(conn, :unknown_sandbox, _sandbox_id) do
    conn |> put_status(:not_found) |> json(%{error: "unknown_sandbox"})
  end

  defp render_error(conn, :live_world_unavailable, _sandbox_id) do
    conn |> put_status(:service_unavailable) |> json(%{error: "live_world_unavailable"})
  end

  defp render_error(conn, :sandbox_quota_exceeded, _sandbox_id) do
    conn
    |> put_status(:too_many_requests)
    |> json(%{error: "sandbox_quota_exceeded", detail: "active city plan sandbox quota exceeded"})
  end

  defp render_error(conn, {:stale_live_parcel, info}, _sandbox_id) do
    conn
    |> put_status(:conflict)
    |> json(%{
      error: "stale_live_parcel",
      expected: Map.get(info, :expected),
      actual: Map.get(info, :actual),
      current_seq: Map.get(info, :current_seq),
      detail: "活世界目标地块已被外部修改，请先刷新外部地块合并后再发布"
    })
  end

  defp render_error(conn, {:sandbox_in_conflict, detail}, sandbox_id) do
    conn
    |> put_status(:conflict)
    |> json(
      %{error: "sandbox_in_conflict"}
      |> Map.merge(structured_conflict_fields(detail))
      |> Map.merge(attach_conflict_diagnostics(sandbox_id))
    )
  end

  defp render_error(conn, :sandbox_id_already_exists, _sandbox_id) do
    conn
    |> put_status(:conflict)
    |> json(%{
      error: "sandbox_id_already_exists",
      detail: "同名活动沙盒已存在，禁止复用或劫持已有沙盒会话"
    })
  end

  defp render_error(conn, {:sandbox_session_mismatch, info}, _sandbox_id) do
    conn
    |> put_status(:conflict)
    |> json(%{
      error: "sandbox_session_mismatch",
      expected: Map.get(info, :expected),
      actual: Map.get(info, :actual),
      detail: "沙盒会话代际（session_nonce）不匹配，已拒绝过时会话请求"
    })
  end

  defp render_error(conn, {:sandbox_revision_mismatch, info}, _sandbox_id) do
    conn
    |> put_status(:conflict)
    |> json(%{
      error: "sandbox_revision_mismatch",
      expected: Map.get(info, :expected),
      actual: Map.get(info, :actual),
      detail: "沙盒服务端修订号与客户端预期不一致，请先同步最新状态再发布"
    })
  end

  defp render_error(conn, {:publish_key_already_used, key}, _sandbox_id) do
    conn
    |> put_status(:conflict)
    |> json(%{
      error: "publish_key_already_used",
      key: key,
      detail: "发布 key 已被上一修订占用，请使用新修订 key"
    })
  end

  defp render_error(conn, {:external_conflict, detail}, sandbox_id) do
    conn
    |> put_status(:conflict)
    |> json(
      %{error: "external_conflict"}
      |> Map.merge(structured_conflict_fields(detail))
      |> Map.merge(attach_conflict_diagnostics(sandbox_id))
    )
  end

  defp render_error(conn, {:placement_conflict, _pl_id, _cells} = detail, sandbox_id) do
    conn
    |> put_status(:conflict)
    |> json(
      %{error: "placement_conflict"}
      |> Map.merge(structured_conflict_fields(detail))
      |> Map.merge(attach_conflict_diagnostics(sandbox_id))
    )
  end

  defp render_error(conn, reason, _sandbox_id) do
    Logger.warning("city_plan_sandbox_http_error reason=#{inspect(reason)}")

    conn
    |> put_status(:unprocessable_entity)
    |> json(Map.merge(%{error: "city_plan_sandbox_error"}, structured_conflict_fields(reason)))
  end

  defp attach_conflict_diagnostics(nil), do: %{}

  defp attach_conflict_diagnostics(sandbox_id) do
    case Sandbox.conflict_diagnostics(sandbox_id) do
      {:ok, %{dirty_regions: dirty, merged_ext_cells: merged, conflicts: conflicts} = diag} ->
        %{
          sandbox_seq: Map.get(diag, :sandbox_seq, 0),
          source_seq: Map.get(diag, :source_seq, 0),
          dirty_regions: Enum.map(dirty, fn {lvl, {rx, ry, rz}} -> [lvl, rx, ry, rz] end),
          merged_ext_cells: Enum.map(merged, &Tuple.to_list/1),
          conflicts:
            Enum.map(conflicts, fn %{placement_id: pid, conflict_cells: cells} ->
              %{
                placement_id: pid,
                conflict_cells: cells |> Enum.take(32) |> Enum.map(&Tuple.to_list/1)
              }
            end)
        }

      _ ->
        %{}
    end
  end

  defp structured_conflict_fields({:placement_conflict, pl_id, cells}) when is_list(cells) do
    %{
      placement_id: pl_id,
      conflict_cells: cells |> Enum.take(16) |> Enum.map(&Tuple.to_list/1),
      detail: inspect({:placement_conflict, pl_id, Enum.take(cells, 4)})
    }
  end

  defp structured_conflict_fields({:place_prefab_failed, pl_id, reason}) do
    %{placement_id: pl_id, detail: inspect({:place_prefab_failed, pl_id, reason})}
  end

  defp structured_conflict_fields(other) do
    %{detail: inspect(other)}
  end
end
