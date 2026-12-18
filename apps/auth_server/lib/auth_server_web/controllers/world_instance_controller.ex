defmodule AuthServerWeb.WorldInstanceController do
  @moduledoc """
  分类：全局系统功能。动态沙盒世界实例（`WorldServer.WorldManager`）的 HTTP 开发运维控制与观测面（S3）。

  仅在 `config :auth_server, :dev_auto_login` 开启时开放（与 `/ingame/auto_login`、`/ingame/city_plan/sandbox/*`
  同一接纳边界）；未开启时统一返回 403 `dev_auto_login_disabled`。所有外部 JSON 字段严格走白名单解析，
  禁止对不可信字符串调用 `String.to_atom/1`。
  """
  use AuthServerWeb, :controller
  require Logger

  alias MmoContracts.Session.Profile, as: SessionProfile
  alias MmoContracts.WorldProfile
  alias WorldServer.WorldManager

  @storage_modes %{
    "ephemeral" => :ephemeral,
    "snapshot_reset" => :snapshot_reset,
    "persistent" => :persistent
  }

  @body_modes %{
    "full_sim" => :full_sim,
    "simple_hp" => :simple_hp,
    "invulnerable" => :invulnerable
  }

  @supply_modes %{
    "creative_unlimited" => :creative_unlimited,
    "inventory" => :inventory
  }

  @module_bool_map %{
    "thermal" => :thermal,
    "liquid" => :liquid,
    "circuit" => :circuit,
    "magic" => :magic,
    "mechanisms" => :mechanisms,
    "vehicles" => :vehicles,
    "weather" => :weather,
    "mobs" => :mobs,
    "sovereignty" => :sovereignty,
    "economy" => :economy
  }

  @movement_scalar_map %{
    "radius" => :radius,
    "half_height" => :half_height,
    "speed" => :speed,
    "acceleration" => :acceleration,
    "braking" => :braking,
    "air_braking" => :air_braking,
    "friction" => :friction,
    "braking_friction_factor" => :braking_friction_factor,
    "air_control" => :air_control,
    "gravity" => :gravity,
    "jump_speed" => :jump_speed,
    "step_height" => :step_height,
    "snap_distance" => :snap_distance,
    "skin" => :skin,
    "slope_radians" => :slope_radians,
    "mass_kg" => :mass_kg,
    "ground_slide_friction" => :ground_slide_friction,
    "air_drag_coeff" => :air_drag_coeff,
    "max_speed_mps" => :max_speed_mps
  }

  @doc "列出主世界及全部运行中的动态世界实例。"
  def index(conn, _params) do
    with_dev_gate(conn, fn ->
      case safe_manager_call(:index, fn -> manager().observe() end) do
        {:ok, %{instances: instances, count: count}} ->
          json(conn, %{
            main_scene_id: Application.get_env(:auth_server, :voxel_scene_id, 1),
            count: count,
            instances: Enum.map(instances, &serialize_summary/1)
          })

        {:error, reason} ->
          conn |> put_status(error_status(reason)) |> json(%{error: format_reason(reason)})
      end
    end)
  end

  @doc "按 `world_id` 查询单个动态世界实例的观测状态。"
  def show(conn, %{"world_id" => world_id}) do
    with_dev_gate(conn, fn ->
      case safe_manager_call(:show, fn -> manager().observe_world(world_id) end) do
        {:ok, {:ok, summary}} ->
          json(conn, serialize_summary(summary))

        {:ok, {:error, reason}} ->
          conn |> put_status(error_status(reason)) |> json(%{error: format_reason(reason)})

        {:error, reason} ->
          conn |> put_status(error_status(reason)) |> json(%{error: format_reason(reason)})
      end
    end)
  end

  @doc "创建并启动一个新的动态沙盒世界实例（默认 256 m 有界欧式石板广场、隔离账号、无限供料）。"
  def create(conn, params) do
    with_dev_gate(conn, fn ->
      with {:ok, world_id} <- fetch_world_id(params),
           {:ok, overrides} <- parse_sandbox_overrides(params),
           {:ok, profile} <- WorldProfile.sandbox_default(world_id, overrides),
           {:ok, start_opts} <- parse_start_opts(params),
           {:ok, {:ok, summary}} <-
             safe_manager_call(:create, fn -> manager().start_instance(profile, start_opts) end) do
        conn
        |> put_status(:created)
        |> json(serialize_summary(summary))
      else
        {:ok, {:error, reason}} ->
          conn |> put_status(error_status(reason)) |> json(%{error: format_reason(reason)})

        {:error, reason} ->
          conn |> put_status(error_status(reason)) |> json(%{error: format_reason(reason)})
      end
    end)
  end

  @doc "为指定动态世界保存一份一致性文件快照。"
  def snapshot(conn, %{"world_id" => world_id}) do
    with_dev_gate(conn, fn ->
      case safe_manager_call(:snapshot, fn -> manager().save_snapshot(world_id) end) do
        {:ok, {:ok, meta}} ->
          json(conn, %{
            world_id: meta.world_id,
            seq: meta.seq,
            files: meta.files,
            saved_at_us: meta.saved_at_us
          })

        {:ok, {:error, reason}} ->
          conn |> put_status(error_status(reason)) |> json(%{error: format_reason(reason)})

        {:error, reason} ->
          conn |> put_status(error_status(reason)) |> json(%{error: format_reason(reason)})
      end
    end)
  end

  @doc "将指定非 `:persistent` 动态世界重置回快照或初始模板。"
  def reset(conn, %{"world_id" => world_id} = params) do
    with_dev_gate(conn, fn ->
      force? = params["force"] in [true, "true", 1, "1"]

      case safe_manager_call(:reset, fn -> manager().reset_instance(world_id, force: force?) end) do
        {:ok, {:ok, summary}} ->
          json(conn, serialize_summary(summary))

        {:ok, {:error, reason}} ->
          conn |> put_status(error_status(reason)) |> json(%{error: format_reason(reason)})

        {:error, reason} ->
          conn |> put_status(error_status(reason)) |> json(%{error: format_reason(reason)})
      end
    end)
  end

  @doc "停止并回收指定动态世界实例。"
  def delete(conn, %{"world_id" => world_id}) do
    with_dev_gate(conn, fn ->
      case safe_manager_call(:delete, fn -> manager().stop_instance(world_id) end) do
        {:ok, :ok} ->
          json(conn, %{world_id: world_id, stopped: true})

        {:ok, {:error, reason}} ->
          conn |> put_status(error_status(reason)) |> json(%{error: format_reason(reason)})

        {:error, reason} ->
          conn |> put_status(error_status(reason)) |> json(%{error: format_reason(reason)})
      end
    end)
  end

  # ---- 内部解析与格式化

  defp with_dev_gate(conn, fun) do
    if Application.get_env(:auth_server, :dev_auto_login, false) do
      fun.()
    else
      conn
      |> put_status(:forbidden)
      |> json(%{error: "dev_auto_login_disabled"})
    end
  end

  defp manager do
    Application.get_env(:auth_server, :world_manager_module, WorldManager)
  end

  defp fetch_world_id(%{"world_id" => id}) when is_binary(id) and byte_size(id) > 0, do: {:ok, id}
  defp fetch_world_id(_), do: {:error, :invalid_world_id}

  defp parse_start_opts(params) do
    case Map.fetch(params, "scene_id") do
      :error ->
        {:ok, []}

      {:ok, id} when is_integer(id) and id > 0 ->
        {:ok, [scene_id: id]}

      {:ok, _} ->
        {:error, :invalid_scene_id}
    end
  end

  defp parse_sandbox_overrides(params) do
    with {:ok, template} <- parse_template(params),
         {:ok, isolation} <- parse_isolation(params),
         {:ok, modules} <- parse_modules(params),
         {:ok, rules} <- parse_rules(params),
         {:ok, movement} <- parse_movement_profile(params),
         {:ok, quota} <- parse_quota(params) do
      overrides =
        %{}
        |> maybe_put(:template, template)
        |> maybe_put(:isolation, isolation)
        |> maybe_put(:modules, modules)
        |> maybe_put(:rules, rules)
        |> maybe_put(:movement_profile, movement)
        |> maybe_put(:quota, quota)

      {:ok, overrides}
    end
  end

  defp parse_template(params) do
    size = Map.get(params, "size_m")
    depth = Map.get(params, "floor_depth_m")

    cond do
      size == nil and depth == nil ->
        {:ok, nil}

      (size == nil or is_integer(size)) and (depth == nil or is_integer(depth)) ->
        flat = %{size_m: size || 256}
        flat = if depth != nil, do: Map.put(flat, :floor_depth_m, depth), else: flat
        {:ok, {:flat, flat}}

      true ->
        {:error, :invalid_template}
    end
  end

  defp parse_isolation(params) do
    case Map.fetch(params, "storage_mode") do
      :error ->
        {:ok, nil}

      {:ok, raw} ->
        case Map.fetch(@storage_modes, raw) do
          {:ok, mode} -> {:ok, %{storage_mode: mode}}
          :error -> {:error, {:invalid_isolation, :storage_mode}}
        end
    end
  end

  defp parse_modules(params) do
    with {:ok, raw_mods} <- parse_module_bools(Map.get(params, "modules")),
         {:ok, body_mode} <- parse_body_mode(Map.get(params, "body_mode")) do
      merged =
        (raw_mods || %{})
        |> maybe_put(:body_mode, body_mode)

      {:ok, if(map_size(merged) == 0, do: nil, else: merged)}
    end
  end

  defp parse_module_bools(nil), do: {:ok, nil}

  defp parse_module_bools(map) when is_map(map) do
    Enum.reduce_while(map, {:ok, %{}}, fn {k, v}, {:ok, acc} ->
      case {Map.fetch(@module_bool_map, k), is_boolean(v)} do
        {{:ok, atom_key}, true} -> {:cont, {:ok, Map.put(acc, atom_key, v)}}
        _ -> {:halt, {:error, {:invalid_module_flag, k}}}
      end
    end)
  end

  defp parse_module_bools(_), do: {:error, :invalid_modules}

  defp parse_body_mode(nil), do: {:ok, nil}

  defp parse_body_mode(raw) do
    case Map.fetch(@body_modes, raw) do
      {:ok, mode} -> {:ok, mode}
      :error -> {:error, {:invalid_module_flag, :body_mode}}
    end
  end

  defp parse_rules(params) do
    case Map.fetch(params, "supply_mode") do
      :error ->
        {:ok, nil}

      {:ok, raw} ->
        case Map.fetch(@supply_modes, raw) do
          {:ok, mode} -> {:ok, %{supply_mode: mode}}
          :error -> {:error, {:invalid_rule, :supply_mode}}
        end
    end
  end

  defp parse_movement_profile(params) do
    case Map.get(params, "movement_profile") do
      nil ->
        {:ok, nil}

      map when is_map(map) ->
        with {:ok, parsed} <-
               Enum.reduce_while(map, {:ok, %{}}, fn {k, v}, {:ok, acc} ->
                 case {Map.fetch(@movement_scalar_map, k), is_number(v)} do
                   {{:ok, atom_key}, true} -> {:cont, {:ok, Map.put(acc, atom_key, v / 1)}}
                   _ -> {:halt, {:error, :invalid_movement_profile}}
                 end
               end) do
          {:ok, SessionProfile.default(parsed)}
        end

      _ ->
        {:error, :invalid_movement_profile}
    end
  end

  defp parse_quota(params) do
    case Map.fetch(params, "idle_ttl_s") do
      :error ->
        {:ok, nil}

      {:ok, ttl} when is_integer(ttl) and ttl > 0 ->
        {:ok, %{idle_ttl_s: ttl}}

      {:ok, _} ->
        {:error, {:invalid_quota, :idle_ttl_s}}
    end
  end

  defp serialize_summary(summary) do
    %{
      world_id: summary.world_id,
      kind: Atom.to_string(summary.kind),
      scene_id: summary.scene_id,
      scene_epoch: summary.scene_epoch,
      storage_mode: Atom.to_string(summary.storage_mode),
      account_isolation: Atom.to_string(summary.account_isolation),
      profile_revision: summary.profile_revision,
      seq: summary.seq,
      resident_pages: summary.resident_pages,
      online_players: summary.online_players,
      idle_ms: summary.idle_ms,
      snapshot_saved: summary.snapshot_saved?,
      started_at_ms: summary.started_at_ms
    }
  end

  defp safe_manager_call(action, fun) do
    {:ok, fun.()}
  catch
    :exit, {:timeout, _} ->
      Logger.warning(%{event: :world_manager_timeout, action: action})
      {:error, :world_manager_timeout}

    :exit, reason ->
      Logger.warning(%{event: :world_manager_unavailable, action: action, reason: inspect(reason)})
      {:error, :world_manager_unavailable}
  end

  defp error_status(:unknown_world), do: :not_found
  defp error_status(:already_started), do: :conflict
  defp error_status(:world_already_registered), do: :conflict
  defp error_status(:scene_id_in_use), do: :conflict
  defp error_status(:players_online), do: :conflict
  defp error_status(:reset_forbidden_for_persistent_world), do: :unprocessable_entity
  defp error_status(:world_manager_timeout), do: :gateway_timeout
  defp error_status(:world_manager_unavailable), do: :service_unavailable
  defp error_status(_), do: :bad_request

  defp format_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp format_reason({tag, detail}) when is_atom(tag) and is_atom(detail), do: "#{tag}:#{detail}"
  defp format_reason({tag, detail}) when is_atom(tag) and is_binary(detail), do: "#{tag}:#{detail}"
  defp format_reason({tag, _}) when is_atom(tag), do: Atom.to_string(tag)
  defp format_reason({tag, _, _}) when is_atom(tag), do: Atom.to_string(tag)
  defp format_reason(_), do: "invalid_request"

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, val), do: Map.put(map, key, val)
end
