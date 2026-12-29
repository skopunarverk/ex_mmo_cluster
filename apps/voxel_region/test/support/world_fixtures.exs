defmodule VoxelRegion.TestSupport do
  @moduledoc "只测试：World 的数据源、角色和文件日志夹具，不依赖兄弟测试的加载顺序。"
  alias MmoContracts.Voxel.{Payload, Codec}
  alias VoxelRegion.OverlayLog

  @doc "文件世界独占角色账本，避免其他用例启动 Repo 后把施法收支转到共享 PG 角色。"
  def isolated_profile do
    {:ok, profile} =
      MmoContracts.WorldProfile.mmo_default(%{isolation: %{account_isolation: :isolated}})

    profile
  end

  @doc "只测试：以调用进程为来源，把宏格半开 XYZ 范围登记为覆盖它的 L0 模拟窗口；World 重启后须重新登记。"
  def activate_simulation(world, macro_box),
    do: VoxelRegion.World.set_simulation_windows(world, [tiles(macro_box)])

  @doc "只测试：宏格半开 XYZ 范围 → 覆盖它的 tile（L0 region）半开范围；`simulation_snapshot` 的 box 以 tile 计。"
  def tiles({lo, {hx, hy, hz}}) do
    alias VoxelRegion.World.Canonical
    {rx, ry, rz} = Canonical.region_of({hx - 1, hy - 1, hz - 1})
    {Canonical.region_of(lo), {rx + 1, ry + 1, rz + 1}}
  end

  @doc "只测试：从公共确认投影读取宏格身份，再经正式生产意图提交。"
  def confirmed_production_intent(world, actor, %{action: 2, coord: {x, y, z} = cell} = request) do
    request =
      if Map.has_key?(request, :target) do
        request
      else
        snapshot =
          VoxelRegion.World.simulation_snapshot(world, [], tiles({cell, {x + 1, y + 1, z + 1}}))

        micro = VoxelRegion.Prefab.micro_coord(cell, 0)
        row = Enum.find(snapshot.property_states, &(&1.micro == micro and &1.granularity == 0))

        material =
          VoxelRegion.World.material_snapshot(world, [], [cell]).probe_occupancy
          |> hd()
          |> Map.fetch!(:material)

        target = %{
          micro: micro,
          granularity: 0,
          material: material,
          incarnation: Map.get(snapshot.epochs, cell, 0),
          owner: if(row, do: row.owner, else: {0, 0})
        }

        Map.put(request, :target, target)
      end

    VoxelRegion.World.production_intent(world, actor, request)
  end

  def confirmed_production_intent(world, actor, request),
    do: VoxelRegion.World.production_intent(world, actor, request)

  @doc "验证发布源文件与补齐默认物品后的有效字节，返回运行时 CAS 摘要。"
  def catalog_digest(path) do
    catalog = VoxelRegion.Damage.load(path)
    source = File.read!(path)
    true = catalog.source_digest == :crypto.hash(:sha256, source)
    true = catalog.digest == :crypto.hash(:sha256, catalog.raw_bytes)
    data = Jason.decode!(source)
    effective = Jason.decode!(catalog.raw_bytes)
    true = is_list(effective["items"])
    true = Map.delete(effective, "items") == Map.delete(data, "items")
    if Map.has_key?(data, "items"), do: true = source == catalog.raw_bytes
    catalog.digest
  end

  @doc "物理基准按旧版源身份记录。先逐行验证现行目录身份，再仅还原该字段。"
  def historical_row(%{digest: digest} = row, {digest, source}), do: %{row | digest: source}

  @doc "独立订阅者只转发带进程身份的原消息，不复制 World 状态。"
  def reader do
    parent = self()
    pid = spawn_link(fn -> forward(parent) end)
    ExUnit.Callbacks.on_exit(fn -> send(pid, :stop) end)
    pid
  end

  defp forward(parent) do
    receive do
      :stop ->
        :ok

      msg ->
        send(parent, {self(), msg})
        forward(parent)
    end
  end

  @doc "等待 World 确认退订，再结束测试读者。"
  def stop_reader(world, reader) do
    ref = make_ref()
    :ok = VoxelRegion.World.unsubscribe_canonical(world, reader, self(), ref)

    receive do
      {:unsubscribed_canonical, ^ref} -> send(reader, :stop)
    after
      5000 -> raise "退订超时"
    end
  end

  defmodule LegacySave do
    @moduledoc """
    只测试：制造 M2a 之前的旧格式存档（单笔整世界检查点、无页表），验证冷启动经迁移路径识别旧格式。
    检查点正文由保留的旧检查点函数（离线粗层重建仍用）从 World 当前状态生成；删掉页表后重启即走“无前缀 → 全量回放”。
    """
    alias VoxelRegion.World.Log

    @doc "World 当前状态的旧格式检查点事务。"
    def checkpoint(%{} = state),
      do: state |> Log.checkpoint_input() |> Log.build_checkpoint() |> Map.fetch!(:transaction)

    def checkpoint(world), do: checkpoint(:sys.get_state(world))

    @doc "把旧格式检查点写成文件后端的整份存档：替换检查点、清掉日志帧与页表（World 须已停）。"
    def install(path, txn) do
      File.rm(path)
      File.rm(Path.join(Path.dirname(path), "pages.etf"))
      :ok = VoxelRegion.OverlayLog.File.checkpoint(path, txn)
    end
  end

  defmodule Source do
    def open(opts),
      do:
        {:ok,
         %{
           root: Keyword.fetch!(opts, :root),
           observer: Keyword.fetch!(opts, :observer),
           read_gate: opts[:read_gate]
         }}

    def content_version(_), do: 123
    def world_dir(s), do: s.root
    def generated(_), do: 0

    def ensure(s, level, region) do
      send(s.observer, {:prepared, level, region})
      :ok
    end

    def read(s, level, region) do
      if gate = Map.get(s, :read_gate) do
        if level == 0 and region == {10, 0, 0} and :atomics.compare_exchange(gate, 1, 0, 1) == :ok do
          send(s.observer, {:frozen_read, self(), region})

          receive do
            :continue_region_read -> :ok
          after
            10_000 -> raise "冻结读未释放"
          end
        end

        send(s.observer, {:source_read, self(), region})
      else
        if level == 0 and region in [{10, 0, 0}, {11, 0, 0}] do
          send(s.observer, {:region_read_started, self(), region})

          receive do
            :continue_region_read -> :ok
          after
            1_000 -> :ok
          end
        end
      end

      p = %Payload{level: level, region: region, cells: :binary.copy(<<0, 0>>, 66 * 66 * 66)}
      bytes = Payload.encode(p, %{}, 0, 123)
      {:ok, h} = Codec.decode_payload_header(bytes)
      {:ok, bytes, h}
    end
  end

  defmodule Actor do
    use GenServer
    def start_link(state), do: GenServer.start_link(__MODULE__, state)

    def init(state),
      do:
        {:ok,
         state
         |> Map.put_new(:life_generation, 1)
         |> Map.put_new(:disconnect_gen, 0)
         |> Map.put_new(:coherence_factor, 1.0)
         |> Map.put(:caster_recipient, {state.gate, state.identity})}

    def tool_context(player, id), do: GenServer.call(player, {:tool_context, id})
    # 只测试：模拟角色复活，原会话内生命代次递增。
    def handle_call({:reconnect, fresh}, _, state),
      do: {:reply, :ok, %{state | identity: fresh, caster_recipient: {state.gate, fresh}}}

    def handle_call(:next_life, _, state),
      do: {:reply, :ok, Map.update(state, :life_generation, 1, &(&1 + 1))}

    def handle_call(:volley_key, _, state), do: {:reply, state.volley_key, state}
    def handle_call(:watch_cast, _, state), do: {:reply, :ok, Map.put(state, :watch_cast, true)}
    def handle_call(:hold_pose, _, state), do: {:reply, :ok, Map.put(state, :hold_pose, true)}

    def handle_call({:island, result}, _, state),
      do: {:reply, :ok, Map.put(state, :island, result)}

    def handle_call({VoxelRegion.World.Supply, id}, _, %{identity: id} = state),
      do: {:reply, {:ok, state}, state}

    def handle_call({VoxelRegion.World.Supply, _}, _, state),
      do: {:reply, {:error, :invalid_state}, state}

    def handle_call({:tool_context, id}, _, %{identity: id} = state),
      do: {:reply, {:ok, Map.put(state, :player, self())}, state}

    def handle_call({:tool_context, _}, _, state), do: {:reply, {:error, :invalid_state}, state}

    def handle_call({:coherence, factor}, _, state),
      do: {:reply, :ok, %{state | coherence_factor: factor}}

    def handle_call({:position, position, eye}, _, state),
      do: {:reply, :ok, %{state | position: position, eye: eye}}

    def handle_call({:eye, eye}, _, state), do: {:reply, :ok, %{state | eye: eye}}

    # 角色移动（眼与脚一起变）：之后的授权 / 检查快照按新姿态求射线、脚下与施法域。
    def handle_call({:pose, eye, feet}, _, state),
      do: {:reply, :ok, %{state | eye: eye, feet: feet}}

    def handle_call(:seal, _, state), do: {:reply, :ok, %{state | identity: :sealed}}

    # 魔法 v2 切片 7：以本进程（会话 owner 替身）经公共 API 推送施法者在场，World 监视的就是它。
    def handle_call({:presence, world, status}, _, state) do
      VoxelRegion.World.caster_presence(world, state.cid, status)
      {:reply, :ok, state}
    end

    # World 单元测试显式提供授权；不模拟角色前摇 owner。
    def handle_info({:volley_origin, key, nil}, %{volley_key: key} = state) do
      if state[:hold_pose], do: send(state.gate, {:volley_cleared, key})
      {:noreply, %{state | volley_key: nil}}
    end

    def handle_info({:volley_origin, _, nil}, state), do: {:noreply, state}

    def handle_info({:volley_origin, key, _, _}, state),
      do: {:noreply, Map.put(state, :volley_key, key)}

    def handle_info({:volley_pose, world, cid, token, id, key}, state) do
      reply = pose(state, id, key)

      if state[:hold_pose] do
        send(state.gate, {:pose_started, token})

        receive do
          {:release_pose, ^token} -> :ok
        after
          5000 -> raise "未放行姿态回包"
        end
      end

      send(world, {:volley_pose_reply, cid, token, reply})
      {:noreply, state}
    end

    def handle_info({:cast_prepared, key, _}, state) do
      if state[:watch_cast], do: send(state.gate, {:cast_ready, key})
      {:noreply, state}
    end

    # 干预剂量通知（魔法 v2 切片 6）：只转给初始状态里登记的 `observer`（测试进程），不模拟 Player 的打断。
    def handle_info({:windup_disrupted, _, _} = message, state) do
      if observer = state[:observer], do: send(observer, message)
      {:noreply, state}
    end

    defp pose(%{identity: id, volley_key: key} = state, id, key) do
      actor = Map.merge(state, %{player: self(), action_key: key})

      case state[:island] do
        {:error, _} = error -> error
        nil -> {:ok, actor}
        foot -> {:ok, Map.put(actor, :floating_island_foot, foot)}
      end
    end

    defp pose(_, _, _), do: {:error, :invalid_state}
  end

  defmodule Log do
    defdelegate open(path, cv), to: OverlayLog.File
    defdelegate replay(path), to: OverlayLog.File
    defdelegate prefix(path), to: OverlayLog.File
    defdelegate clear_unpublished(path, prefix), to: OverlayLog.File
    defdelegate write_pages(path, cut, rows), to: OverlayLog.File
    defdelegate publish(path, cut, rows, globals), to: OverlayLog.File
    defdelegate load(path), to: OverlayLog.File
    defdelegate load_head(path, code), to: OverlayLog.File
    defdelegate read_pages(path, keys, fragments), to: OverlayLog.File
    defdelegate locate(path, ids), to: OverlayLog.File
    defdelegate page_keys(path), to: OverlayLog.File
    defdelegate collect(path, prefix, limit), to: OverlayLog.File

    def checkpoint(path, txn) do
      File.write!(path <> ".checkpoint_calls", "1", [:append])
      OverlayLog.File.checkpoint(path, txn)
    end

    def append(path, txn) do
      cond do
        File.exists?(path <> ".reject") ->
          {:error, :test_disk_failure}

        # 只测试：模拟角色资产版本校验回滚，拒绝笔不追加正文。
        File.exists?(path <> ".stale_once") ->
          File.rm!(path <> ".stale_once")
          {:error, :stale_character_material}

        true ->
          OverlayLog.File.append(path, txn)
      end
    end
  end

  @doc """
  只测试：已到达的显式模拟步均已处理完——无装页任务（挂闸输入随任务运输）、无排队 ready 输入、无进行中的热提交。
  直接投递 `:thermal_commit`／`:liquid_commit` 后据此等待，不以 `thermal_run == nil` 单项推断（挂闸期间 run 尚未开始）。
  """
  def simulation_settled?(world) do
    state = :sys.get_state(world)

    state.thermal_run == nil and map_size(state.page_load.tasks) == 0 and
      :queue.is_empty(state.input_ready)
  end

  @doc """
  只测试：投射物拍（魔法 v2 切片 5）已处理完——没有在途采样任务、过闸的输入队列为空、没有装页任务。测试直接投递
  `:projectile_tick` 后据此等待（任务结果经页闸回到 World，不能只看投递是否返回）。
  """
  def projectiles_settled?(world) do
    state = :sys.get_state(world)

    state.projectile_task == nil and state.input_current == nil and
      :queue.is_empty(state.input_ready) and
      map_size(state.page_load.tasks) == 0
  end

  @doc "只测试：消费限定窗口/角色的只读契约；键表仅便于按目标身份断言，不读取进程 state。"
  def observe(world, characters, box) do
    snapshot = VoxelRegion.World.simulation_snapshot(world, characters, box)

    %{
      seq: snapshot.seq,
      damage: Map.new(snapshot.property_states, &{VoxelRegion.Damage.key(&1), &1}),
      thermal: snapshot.thermal_accounting,
      liquid_units: snapshot.liquid_quantities,
      phase_inventory: snapshot.phase_inventory,
      epochs: snapshot.epochs,
      property_digest: snapshot.property_context.digest,
      material_balances:
        Map.new(snapshot.material_balances, &{{&1.character, &1.material}, &1.units}),
      structures: Map.get(snapshot, :structures, %{}),
      casts: Map.get(snapshot, :casts, %{})
    }
  end

  @doc """
  只测试：施放意图的正式入口。施放（action 1）通过立即校验后进入前摇，调用在结算后才返回；测试不等墙钟——
  待施放记录出现在观察快照后，直接投递它的到期消息（同直接投递 `:thermal_commit`），立即拒绝与报价直接返回。
  """
  def spell(world, actor, request, release_direction \\ nil) do
    task = Task.async(fn -> VoxelRegion.World.spell_intent(world, actor, request) end)
    release = if release_direction, do: %{request | direction: release_direction}, else: request
    settle(world, actor, release, task)
  end

  defp settle(world, actor, request, task) do
    cid = actor.cid

    with nil <- Task.yield(task, 5) do
      case observe(world, [cid], caster_tiles(actor)).casts do
        %{^cid => %{t0_us: _}} ->
          {:ok, current} = actor.refresh.(actor.player, actor.identity)

          send(
            world,
            {:authorize_cast, {actor.identity, request.client_intent_seq}, current, request}
          )

          Task.await(task, 60_000)

        _ ->
          settle(world, actor, request, task)
      end
    else
      {:ok, result} -> result
    end
  end

  # 待施放记录按手边出发点宏格投影；出发点在眼旁不足一 tile，取眼所在 tile 及其 26 邻 tile 即可覆盖。
  # 观察盒以 tile 计，读取闭包与盒体积成正比，不能用“覆盖全世界”的巨盒代替。
  defp caster_tiles(%{eye: eye}) do
    {x, y, z} =
      VoxelRegion.World.Canonical.region_of(
        Tuple.to_list(eye)
        |> Enum.map(&floor/1)
        |> List.to_tuple()
      )

    {{x - 1, y - 1, z - 1}, {x + 2, y + 2, z + 2}}
  end

  @doc "只测试：通过正式 payload 服务观察一个区域，保留协议所有者/结构和附件表示。"
  def payload(world, level, region) do
    request =
      Codec.encode_request(0, [%{level: level, region: region, have_seq: 0, have_hash: 0}])
      |> IO.iodata_to_binary()

    {:ok, reply} = VoxelRegion.World.serve(world, request)

    {:ok, _, [{:payload, ^level, ^region, bytes}]} =
      Codec.decode_reply(IO.iodata_to_binary(reply))

    {:ok, payload} = Payload.decode(bytes)
    payload
  end

  @doc "固定发布样本的绝对路径，不依赖 Mix 的当前工作目录。"
  def catalog(version \\ "ade8e630274214b6d9abba77286d8a5d8625d485bd6018e92a9bf0a43d3231ba") do
    Path.expand(
      "../../../../../Voxim/Content/Voxel/Properties/Published/#{version}.json",
      __DIR__
    )
  end

  @doc "只测试：正常采回 {-6,1,-4} 的有限作者样本，库存只能由真实工具裁决入账。"
  def mine_authored(world, cid) do
    mine_authored(world, cid, {-6, 1, -4})
  end

  @doc "只测试：独立会话从指定作者样本正常采回材料，不改写余额或裁决结果。"
  def mine_authored(world, cid, {x, y, z}, tool_id \\ 1) do
    gate =
      spawn_link(fn ->
        receive do
          :stop -> :ok
        end
      end)

    actor = %{
      cid: cid,
      gate: gate,
      identity: make_ref(),
      refresh: &Actor.tool_context/2,
      eye: {x + 0.0625, y + 0.0625, z - 1.9375},
      tick_us: 16_667
    }

    {:ok, player} = Actor.start_link(actor)
    actor = Map.put(actor, :player, player)

    try do
      mine_next(world, actor, 1, tool_id)
    after
      GenServer.stop(player)
      send(gate, :stop)
    end
  end

  defp mine_next(world, actor, seq, tool_id) do
    query = %{
      request_id: seq,
      client_intent_seq: seq,
      logical_scene_id: 1,
      action: 0,
      tool_id: tool_id,
      direction: {0.0, 0.0, 1.0},
      micro: {0, 0, 0},
      granularity: 0,
      incarnation: 0,
      owner: {0, 0},
      material: 0
    }

    case VoxelRegion.World.tool_intent(world, actor, query) do
      {:error, :no_target} ->
        :ok

      {:ok, target} ->
        request =
          Map.merge(
            query,
            Map.take(target, [:micro, :granularity, :incarnation, :owner, :material])
          )

        {:ok, _} =
          VoxelRegion.World.tool_intent(
            world,
            Map.merge(actor, %{received_us: seq * 1_000_000, clock_node: node()}),
            %{request | action: 1}
          )

        mine_next(world, actor, seq + 1, tool_id)
    end
  end
end

defmodule VoxelRegion.TestSupport.FlightWorld do
  @moduledoc "只测试：独立文件分片共享服务器时间线，手动投递投射物拍。"
  import ExUnit.Callbacks
  import ExUnit.Assertions
  alias VoxelRegion.{World, TestSupport}
  alias TestSupport.MagicWorld.Clock
  @fixtures Path.expand("../fixtures/combustion", __DIR__)

  def start(root, clock, bounds \\ nil, opts \\ []) do
    id = if bounds, do: bounds.shard_id, else: "local"
    dir = Path.join(root, id)
    File.mkdir_p!(dir)

    defaults = [
      source: TestSupport.Source,
      name: nil,
      root: dir,
      observer: self(),
      log: VoxelRegion.OverlayLog.File,
      shard_bounds: bounds,
      clock: {Clock, nil},
      server_clock: {Clock, clock},
      property_catalog_path:
        Path.join(
          @fixtures,
          "b1aca50376c972b4d40b75f19bc6fb36a535e897e0ae73223e8b0e52235aa3ec.json"
        ),
      thermal_environment_path: Path.join(@fixtures, "environment-radiation.json"),
      magic_catalog_path: VoxelRegion.Magic.Catalog.published_path()
    ]

    start_supervised!({World, Keyword.merge(defaults, opts)}, id: id)
  end

  def spec(x),
    do: %{
      origin: {x, 4.5, 4.5},
      velocity: {160.0, 0.0, 0.0},
      massless: true,
      radius_m: 0.125,
      crater_radius_m: 1.75,
      max_crater_cells: 64
    }

  def fly(w, clock, us) do
    Agent.update(clock, &(&1 + us))
    send(w, :projectile_tick)
    await(fn -> TestSupport.projectiles_settled?(w) end)
  end

  def await(fun) do
    assert Enum.any?(1..500, fn _ ->
             if fun.(),
               do: true,
               else:
                 (
                   Process.sleep(10)
                   false
                 )
           end)
  end

  def material(w, cell, level \\ 0) do
    region = VoxelRegion.Spatial.region_of(cell)
    p = TestSupport.payload(w, level, region)
    MmoContracts.Voxel.Payload.material(p, MmoContracts.Voxel.Payload.local(region, cell))
  end
end
