defmodule WorldServer.Enforcement do
  @moduledoc """
  Phase 4 卫兵执法案件、罪犯标记与犯罪国监狱在线刑期唯一权威（SSOT）。

  职责严格正交：
  1. 记录 `CombatLegality` 产出的犯罪标记（默认 900 s），进城不消通缉；
  2. 维护真实执法案件（`guard_cid -> target_cid`），`Sovereignty.combat_context/5` 据此为城区卫兵授权 `guard_enforcing?`；
  3. 罪犯被制服后按犯罪国监狱广场登记在线刑期，**离线期间严格停计**，重连上线后继续扣减至归零释放。
  """
  use GenServer
  require Logger

  @default_flag_duration_ms 900_000
  @default_sentence_ms 180_000
  @default_prison_pos {0.0, 514.0, 0.0}

  defstruct criminals: %{},
            guard_cases: %{},
            sentences: %{}

  @doc "启动执法权威进程。"
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "按 `CombatLegality` 犯罪判词登记罪犯标记与通知卫兵。"
  def record_crime(server \\ __MODULE__, attrs) when is_map(attrs) do
    GenServer.call(server, {:record_crime, attrs})
  end

  @doc "读取角色当前仍有效的犯罪/嫌疑标记（离线或进城不自动清洗，仅按到期时间失效）。"
  def criminal_flags(server \\ __MODULE__, cid, now_ms \\ System.system_time(:millisecond))
      when is_integer(cid) do
    case resolve(server) do
      nil -> []
      pid -> GenServer.call(pid, {:criminal_flags, cid, now_ms})
    end
  end

  @doc "登记某卫兵 NPC 对指定罪犯的真实执法案件，使其在 `:city` 内获 `guard_enforcing?: true` 授权。"
  def open_guard_case(
        server \\ __MODULE__,
        guard_cid,
        target_cid,
        sovereign_id,
        now_ms \\ System.system_time(:millisecond)
      )
      when is_integer(guard_cid) and is_integer(target_cid) do
    GenServer.call(server, {:open_guard_case, guard_cid, target_cid, sovereign_id, now_ms})
  end

  @doc "结案撤销卫兵执法授权。"
  def close_guard_case(server \\ __MODULE__, guard_cid) when is_integer(guard_cid) do
    GenServer.call(server, {:close_guard_case, guard_cid})
  end

  @doc "查询卫兵 NPC 是否持有针对目标的真实活跃执法案件。"
  def enforcing?(server \\ __MODULE__, guard_cid, target_cid)

  def enforcing?(server, guard_cid, target_cid)
      when is_integer(guard_cid) and is_integer(target_cid) do
    case resolve(server) do
      nil -> false
      pid -> GenServer.call(pid, {:enforcing?, guard_cid, target_cid})
    end
  end

  def enforcing?(_, _, _), do: false

  @doc "制服罪犯并判处犯罪国监狱在线刑期，同时关闭针对该目标的活跃卫兵案件。"
  def subdue_criminal(server \\ __MODULE__, target_cid, sovereign_id, opts \\ [])
      when is_integer(target_cid) do
    GenServer.call(server, {:subdue_criminal, target_cid, sovereign_id, opts})
  end

  @doc "切换角色在线态以推进或暂停在线刑期（离线严格停计）。"
  def set_online(server \\ __MODULE__, cid, online?, now_ms \\ System.system_time(:millisecond))
      when is_integer(cid) and is_boolean(online?) do
    GenServer.call(server, {:set_online, cid, online?, now_ms})
  end

  @doc "推进并返回角色当前服刑状态（`:free` 或 `{:imprisoned, map()}`）。"
  def sentence_status(server \\ __MODULE__, cid, now_ms \\ System.system_time(:millisecond))
      when is_integer(cid) do
    GenServer.call(server, {:sentence_status, cid, now_ms})
  end

  @doc "只读观测快照（供 CLI / 验收测试检查）。"
  def observe(server \\ __MODULE__), do: GenServer.call(server, :observe)

  defp resolve(pid) when is_pid(pid), do: if(Process.alive?(pid), do: pid)
  defp resolve(name) when is_atom(name), do: Process.whereis(name)
  defp resolve(_), do: nil

  @impl true
  def init(_opts), do: {:ok, %__MODULE__{}}

  @impl true
  def handle_call({:record_crime, attrs}, _from, state) do
    cid = Map.fetch!(attrs, :source_id)
    now_ms = Map.get(attrs, :now_ms, System.system_time(:millisecond))
    duration_ms = Map.get(attrs, :flag_duration_s, div(@default_flag_duration_ms, 1000)) * 1000
    sovereign_id = Map.get(attrs, :zone_sovereign_id)
    expires_at = now_ms + duration_ms

    entry =
      Map.update(
        state.criminals,
        cid,
        %{sovereign_id: sovereign_id, expires_at_ms: expires_at, crime_count: 1},
        fn old ->
          %{
            sovereign_id: sovereign_id || old.sovereign_id,
            expires_at_ms: max(old.expires_at_ms, expires_at),
            crime_count: old.crime_count + 1
          }
        end
      )

    Logger.info(
      "enforcement_crime_recorded cid=#{cid} sovereign=#{inspect(sovereign_id)} expires_at_ms=#{expires_at}"
    )

    {:reply, {:ok, Map.fetch!(entry, cid)}, %{state | criminals: entry}}
  end

  def handle_call({:criminal_flags, cid, now_ms}, _from, state) do
    case Map.get(state.criminals, cid) do
      %{expires_at_ms: exp} when exp > now_ms ->
        {:reply, [:criminal], state}

      %{expires_at_ms: _} ->
        {:reply, [], %{state | criminals: Map.delete(state.criminals, cid)}}

      nil ->
        {:reply, [], state}
    end
  end

  def handle_call({:open_guard_case, guard_cid, target_cid, sovereign_id, now_ms}, _from, state) do
    case_entry = %{target_cid: target_cid, sovereign_id: sovereign_id, opened_at_ms: now_ms}
    {:reply, :ok, %{state | guard_cases: Map.put(state.guard_cases, guard_cid, case_entry)}}
  end

  def handle_call({:close_guard_case, guard_cid}, _from, state) do
    {:reply, :ok, %{state | guard_cases: Map.delete(state.guard_cases, guard_cid)}}
  end

  def handle_call({:enforcing?, guard_cid, target_cid}, _from, state) do
    active? =
      case Map.get(state.guard_cases, guard_cid) do
        %{target_cid: ^target_cid} -> true
        _ -> false
      end

    {:reply, active?, state}
  end

  def handle_call({:subdue_criminal, target_cid, sovereign_id, opts}, _from, state) do
    now_ms = Keyword.get(opts, :now_ms, System.system_time(:millisecond))
    duration_ms = Keyword.get(opts, :duration_ms, @default_sentence_ms)
    prison_pos = Keyword.get(opts, :prison_pos, @default_prison_pos)
    online? = Keyword.get(opts, :online?, true)

    sentence = %{
      sovereign_id: sovereign_id,
      prison_pos: prison_pos,
      remaining_ms: duration_ms,
      online?: online?,
      last_tick_ms: now_ms
    }

    guard_cases =
      Map.reject(state.guard_cases, fn {_guard, c} -> c.target_cid == target_cid end)

    next = %{
      state
      | guard_cases: guard_cases,
        criminals: Map.delete(state.criminals, target_cid),
        sentences: Map.put(state.sentences, target_cid, sentence)
    }

    {:reply, {:ok, sentence}, next}
  end

  def handle_call({:set_online, cid, online?, now_ms}, _from, state) do
    case Map.get(state.sentences, cid) do
      nil ->
        {:reply, :free, state}

      sentence ->
        {status, sentences} = advance_sentence(state.sentences, cid, sentence, now_ms, online?)
        {:reply, status, %{state | sentences: sentences}}
    end
  end

  def handle_call({:sentence_status, cid, now_ms}, _from, state) do
    case Map.get(state.sentences, cid) do
      nil ->
        {:reply, :free, state}

      sentence ->
        {status, sentences} =
          advance_sentence(state.sentences, cid, sentence, now_ms, sentence.online?)

        {:reply, status, %{state | sentences: sentences}}
    end
  end

  def handle_call(:observe, _from, state) do
    {:reply,
     %{
       criminals: state.criminals,
       guard_cases: state.guard_cases,
       sentences: state.sentences
     }, state}
  end

  # 仅在线时长扣减刑期；离线期间 elapsed 不扣减 remaining_ms，上线时重置 last_tick_ms。
  defp advance_sentence(sentences, cid, sentence, now_ms, next_online?) do
    elapsed = if sentence.online?, do: max(0, now_ms - sentence.last_tick_ms), else: 0
    remaining = max(0, sentence.remaining_ms - elapsed)

    if remaining == 0 do
      {:free, Map.delete(sentences, cid)}
    else
      updated = %{sentence | remaining_ms: remaining, online?: next_online?, last_tick_ms: now_ms}
      {{:imprisoned, updated}, Map.put(sentences, cid, updated)}
    end
  end
end
