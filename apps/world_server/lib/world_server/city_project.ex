defmodule WorldServer.CityProject do
  @moduledoc """
  分类：全局系统功能（城市规划出口 B · 线上建城项目权威批准修订与分期单元归属）。

  决策稿：`docs/10-active/cross-cutting/2026-12-10-city-planner-architecture-design.md` §6.3、§8 P4。

  核心边界与正交不变量：
  1. **唯一施工资格归属**：本服务唯一持有已批准的 `{project_id, plan_rev}` 及其经
     `VoxelRegion.CityPlan.Compiler` + `VoxelRegion.CityPlan.Units` 冻结的规范施工单元表与分期顺序；
  2. **防冒充完工**：角色（玩家或 NPC）只能提交施工键 `{project_id, plan_rev, unit_id}`，
     不得附带自定义编辑或任意预制件定义；服务端按该键查出唯一规范操作与分期资格后，
     直接转交 `VoxelRegion.World.city_unit_intent/4` 在现有角色权限、射程与真实库存边界内一次性结算；
  3. **零双真值 / 零崩溃撕裂**：本服务不保存可漂移的“本地已完成集合”；项目进度与当前解锁分期
     纯粹从 `VoxelRegion.World.city_unit_receipts/3` 持久化回执实时派生，冷重启后天然零丢失、零错位。
  """

  use GenServer
  require Logger

  alias DataService.CityProjects
  alias MmoContracts.CityPlan
  alias VoxelRegion.CityPlan.{Compiler, Units}
  alias VoxelRegion.World

  defstruct projects: %{}, persist: false

  @type project_summary :: %{
          project_id: String.t(),
          plan_rev: pos_integer(),
          plan_id: String.t(),
          display_name: String.t(),
          phases: [Units.phase_spec()],
          total_units: non_neg_integer()
        }

  @doc "启动城市建设权威项目服务。"
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))
  end

  @doc """
  批准并冻结一份城市规划修订，产出规范施工单元表并登记到 `project_id`。

  支持两种编译输入：
  - 默认：从 `world` 经 `World.parcel_export/2` 与 `World.prefab_geometry/2` 取冻结场地切点与引用定义闭包并编译；
  - `opts[:compiled]`：调用方已用同一基面预先编译好的 `Compiler.compiled()`（例如测试或作者审核流）。
  """
  @spec approve_project(
          GenServer.server(),
          String.t(),
          pos_integer(),
          CityPlan.t(),
          GenServer.server(),
          keyword()
        ) :: {:ok, project_summary()} | {:error, term()}
  def approve_project(
        server \\ __MODULE__,
        project_id,
        plan_rev,
        %CityPlan{} = plan,
        world,
        opts \\ []
      )
      when is_binary(project_id) and byte_size(project_id) > 0 and
             is_integer(plan_rev) and plan_rev > 0 do
    with {:ok, compiled} <- resolve_compiled(plan, world, opts),
         {:ok, build_plan} <- Units.from_compiled(compiled, plan, opts) do
      project = %{
        project_id: project_id,
        plan_rev: plan_rev,
        plan_id: plan.plan_id,
        display_name: plan.display_name,
        bounds_macro_xyz: plan.bounds_macro_xyz,
        phases: build_plan.phases,
        units: build_plan.units
      }

      GenServer.call(server, {:put_project, project})
    end
  end

  @doc "查询已批准项目定义（不含可变进度，进度请用 `status/3` 从 World 回执派生）。"
  @spec get_project(GenServer.server(), String.t()) :: {:ok, map()} | {:error, :project_not_found}
  def get_project(server \\ __MODULE__, project_id) do
    GenServer.call(server, {:get_project, project_id})
  end

  @doc """
  查询项目当前权威进度与可施工单元清单。

  完成状态、已解锁分期与剩余单元**纯粹从 `VoxelRegion.World.city_unit_receipts/3` 派生**，不持有影子状态。
  """
  @spec status(GenServer.server(), String.t(), GenServer.server()) ::
          {:ok, map()} | {:error, :project_not_found}
  def status(server \\ __MODULE__, project_id, world) do
    with {:ok, project} <- get_project(server, project_id) do
      receipts = World.city_unit_receipts(world, project_id, project.plan_rev)
      {:ok, derive_status(project, receipts)}
    end
  end

  @doc """
  角色（玩家与 NPC 唯一共用入口）按施工键 `{project_id, plan_rev, unit_id}` 执行规范施工单元。

  执行顺序：
  1. 核验 `project_id` 存在、`plan_rev` 与批准修订一致、`unit_id` 属于规范单元表；
  2. 读取 `World` 持久回执：若本单元已完工直接幂等返回原回执；否则核验该单元所属分期已解锁（所有前置分期 100% 有回执）；
  3. 将服务端冻结的规范 `unit` 转交 `VoxelRegion.World.city_unit_intent/4` 按角色权限、射程与真实材料扣款原子提交。
  """
  @spec execute_unit(
          GenServer.server(),
          GenServer.server(),
          map(),
          {String.t(), pos_integer(), String.t()}
        ) :: {:ok, map()} | {:error, term()}
  def execute_unit(server \\ __MODULE__, world, actor, key)

  def execute_unit(server, world, actor, {project_id, plan_rev, unit_id} = key)
      when is_binary(project_id) and is_integer(plan_rev) and is_binary(unit_id) do
    with {:ok, project} <- get_project(server, project_id),
         :ok <- check_revision(project, plan_rev),
         {:ok, unit} <- fetch_unit(project, unit_id) do
      receipts = World.city_unit_receipts(world, project_id, plan_rev)

      case Map.fetch(receipts, unit_id) do
        {:ok, existing_receipt} ->
          {:ok, existing_receipt}

        :error ->
          derived = derive_status(project, receipts)

          if unit.phase_id in derived.unlocked_phases do
            World.city_unit_intent(world, actor, key, unit)
          else
            {:error, {:phase_locked, unit.phase_id, derived.active_phase}}
          end
      end
    end
  end

  def execute_unit(_server, _world, _actor, _invalid_key), do: {:error, :invalid_construction_key}

  # ---- GenServer 回调 ----

  @impl true
  def init(opts) do
    persist = Keyword.get(opts, :persist, repo_running?())

    projects =
      if persist do
        try do
          CityProjects.list_all()
          |> Map.new(&{&1.project_id, &1})
        rescue
          err ->
            Logger.warning("city_project_load_skipped reason=#{Exception.message(err)}")
            %{}
        end
      else
        %{}
      end

    {:ok, %__MODULE__{projects: projects, persist: persist}}
  end

  @impl true
  def handle_call({:put_project, project}, _from, state) do
    if state.persist do
      :ok = CityProjects.put(project)
    end

    summary = %{
      project_id: project.project_id,
      plan_rev: project.plan_rev,
      plan_id: project.plan_id,
      display_name: project.display_name,
      phases: project.phases,
      total_units: map_size(project.units)
    }

    Logger.info(
      "city_project_approved project_id=#{project.project_id} plan_rev=#{project.plan_rev} " <>
        "plan_id=#{project.plan_id} phases=#{length(project.phases)} units=#{summary.total_units}"
    )

    {:reply, {:ok, summary},
     %{state | projects: Map.put(state.projects, project.project_id, project)}}
  end

  def handle_call({:get_project, project_id}, _from, state) do
    case Map.fetch(state.projects, project_id) do
      {:ok, project} -> {:reply, {:ok, project}, state}
      :error -> {:reply, {:error, :project_not_found}, state}
    end
  end

  defp repo_running? do
    Process.whereis(DataService.Repo) != nil
  end

  # ---- 内部纯派生与校验 ----

  defp resolve_compiled(plan, world, opts) do
    case Keyword.fetch(opts, :compiled) do
      {:ok, compiled} ->
        {:ok, compiled}

      :error ->
        with {:ok, parcel} <- World.parcel_export(world, plan.bounds_macro_xyz),
             {:ok, catalog} <- load_referenced_catalog(world, plan) do
          site = Compiler.site_from_parcel(parcel)
          Compiler.compile(plan, site, catalog)
        end
    end
  end

  defp load_referenced_catalog(world, plan) do
    ids =
      plan.placements
      |> Enum.map(& &1.prefab_id)
      |> Enum.uniq()

    Enum.reduce_while(ids, {:ok, %{}}, fn hex, {:ok, acc} ->
      case Base.decode16(hex, case: :mixed) do
        {:ok, id_bin} ->
          case World.prefab_geometry(world, id_bin) do
            {:ok, geom} -> {:cont, {:ok, Map.put(acc, id_bin, geom)}}
            {:error, :not_found} -> {:cont, {:ok, acc}}
            {:error, reason} -> {:halt, {:error, reason}}
          end

        :error ->
          {:halt, {:error, {:invalid_definition_id, hex}}}
      end
    end)
  end

  defp check_revision(%{plan_rev: expected}, actual) when expected == actual, do: :ok

  defp check_revision(%{plan_rev: expected}, actual),
    do: {:error, {:plan_rev_mismatch, expected, actual}}

  defp fetch_unit(%{units: units}, unit_id) do
    case Map.fetch(units, unit_id) do
      {:ok, unit} -> {:ok, unit}
      :error -> {:error, :unit_not_found}
    end
  end

  defp derive_status(project, receipts) do
    completed_ids =
      project.units
      |> Map.keys()
      |> Enum.filter(&Map.has_key?(receipts, &1))
      |> MapSet.new()

    {unlocked_rev, active_phase} =
      Enum.reduce_while(project.phases, {[], :completed}, fn phase, {unlocked, _active} ->
        phase_done? = Enum.all?(phase.unit_ids, &MapSet.member?(completed_ids, &1))

        if phase_done? do
          {:cont, {[phase.id | unlocked], :completed}}
        else
          {:halt, {[phase.id | unlocked], phase.id}}
        end
      end)

    unlocked_phases = Enum.reverse(unlocked_rev)
    unlocked_set = MapSet.new(unlocked_phases)

    available_units =
      project.phases
      |> Enum.filter(&MapSet.member?(unlocked_set, &1.id))
      |> Enum.flat_map(& &1.unit_ids)
      |> Enum.reject(&MapSet.member?(completed_ids, &1))
      |> Enum.map(&Map.fetch!(project.units, &1))

    total = map_size(project.units)
    completed = MapSet.size(completed_ids)

    %{
      project_id: project.project_id,
      plan_rev: project.plan_rev,
      plan_id: project.plan_id,
      display_name: project.display_name,
      active_phase: active_phase,
      unlocked_phases: unlocked_phases,
      completed_unit_ids: completed_ids |> MapSet.to_list() |> Enum.sort(),
      available_units: available_units,
      receipts: Map.take(receipts, Map.keys(project.units)),
      progress: %{
        completed: completed,
        total: total,
        percent: if(total == 0, do: 100.0, else: Float.round(completed * 100.0 / total, 1))
      }
    }
  end
end
