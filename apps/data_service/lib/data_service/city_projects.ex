defmodule DataService.CityProjects do
  @moduledoc """
  全局系统功能：已批准城市建设计划（`WorldServer.CityProject`）的 PostgreSQL 持久存储。

  只保存冻结的批准计划定义（`project_id`, `plan_rev`, `plan_id`, `display_name`, `bounds_macro_xyz`,
  `phases`, `units`）；项目施工完成进度不在此处保存，继续由 `VoxelRegion.World.city_unit_receipts/3`
  单一事实源实时派生，保证冷重启后零双真值、零丢失。
  """
  use MmoContracts.StateClassed, class: :durable_authoritative

  alias DataService.Repo

  @doc "按 `project_id` 幂等写入（覆盖）一份已批准的城建项目定义。"
  @spec put(map()) :: :ok
  def put(
        %{
          project_id: project_id,
          plan_rev: plan_rev,
          plan_id: plan_id,
          display_name: display_name
        } = project
      )
      when is_binary(project_id) and is_integer(plan_rev) and plan_rev > 0 do
    now = DateTime.utc_now()
    payload = :erlang.term_to_binary(project, [:compressed])

    Ecto.Adapters.SQL.query!(
      Repo,
      """
      INSERT INTO city_projects (project_id, plan_rev, plan_id, display_name, payload, inserted_at, updated_at)
      VALUES ($1, $2, $3, $4, $5, $6, $6)
      ON CONFLICT (project_id)
      DO UPDATE SET
        plan_rev = EXCLUDED.plan_rev,
        plan_id = EXCLUDED.plan_id,
        display_name = EXCLUDED.display_name,
        payload = EXCLUDED.payload,
        updated_at = EXCLUDED.updated_at
      """,
      [project_id, plan_rev, plan_id, display_name, payload, now]
    )

    :ok
  end

  @doc "按 `project_id` 读取单条已批准项目定义；不存在返回 `nil`。"
  @spec get(String.t()) :: map() | nil
  def get(project_id) when is_binary(project_id) do
    case Ecto.Adapters.SQL.query!(
           Repo,
           "SELECT payload FROM city_projects WHERE project_id = $1",
           [project_id]
         ).rows do
      [[payload]] -> :erlang.binary_to_term(payload)
      [] -> nil
    end
  end

  @doc "加载全部已批准的城市建设计划（启动恢复与运维诊断用）。"
  @spec list_all() :: [map()]
  def list_all do
    Ecto.Adapters.SQL.query!(
      Repo,
      "SELECT payload FROM city_projects ORDER BY project_id ASC",
      []
    ).rows
    |> Enum.map(fn [payload] -> :erlang.binary_to_term(payload) end)
  end

  @doc "按 `project_id` 删除已批准项目定义。"
  @spec delete(String.t()) :: :ok
  def delete(project_id) when is_binary(project_id) do
    Ecto.Adapters.SQL.query!(
      Repo,
      "DELETE FROM city_projects WHERE project_id = $1",
      [project_id]
    )

    :ok
  end
end
