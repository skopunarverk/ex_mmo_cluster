defmodule VoxelRegion.World.Supply do
  @moduledoc """
  P2-C 的供能事务。链随目标条目存亡，每个目标按供能者排序，整拍只取一次角色权威姿态。
  供能者先实付，沿途先结算截流，目标步进后按同一顺序把推不进的部分退到各自脚下。

  角色 owner 的只读请求为 `{VoxelRegion.World.Supply, identity}`，返回
  `{:ok, %{cid: ..., identity: ..., life_generation: ..., eye: ..., feet: ..., combat_scope: ...}}`
  （可带 party_id）或 `{:error, reason}`。施法中的角色照常供能。
  """
  require Logger
  alias MmoContracts.ServerTime
  alias VoxelRegion.MechanismVector, as: Vec
  alias VoxelRegion.Magic.{Semblance, Structure}
  alias VoxelRegion.World.{Canonical, Casting, Structures}

  @ttl_us 600_000_000

  @doc "建成时绑定队籍和本次结构密钥，只有组内链得到密钥。"
  def bind(entry, actor, group) do
    s = entry.structure
    token = if match?({:secret, _}, s.receive_policy), do: :crypto.strong_rand_bytes(16)
    policy = if token, do: {:secret, token}, else: s.receive_policy
    entry = %{entry | structure: %{s | receive_policy: policy, caster_party_id: actor[:party_id]}}

    case Enum.find(group.energy, &(&1.id == "feed.chain")) do
      nil -> entry
      g -> attach(entry, actor, g.params, token)
    end
  end

  defp attached?(entry, actor) do
    case get_in(entry, [:feeds, actor.cid]) do
      nil ->
        false

      link ->
        link.identity == actor.identity and link.player == actor.player and
          link.life == actor[:life_generation]
    end
  end

  defp attach(entry, actor, params, token) do
    link = %{
      player: actor.player,
      identity: actor.identity,
      life: actor[:life_generation],
      power_w: params["power_w"],
      length_m: params["length_m"],
      token: token
    }

    Map.put(entry, :feeds, Map.put(Map.get(entry, :feeds, %{}), actor.cid, link))
  end

  @doc "校验持久化链，旧版条目没有此键。"
  def valid?(entry, catalog) do
    links = Map.get(entry, :feeds, %{})

    is_map(links) and
      Enum.all?(links, fn
        {cid,
         %{
           player: player,
           identity: identity,
           life: life,
           power_w: w,
           length_m: len,
           token: token
         }} ->
          is_integer(cid) and is_pid(player) and identity != nil and
            (life == nil or is_integer(life)) and
            is_integer(w) and w > 0 and w <= catalog.caster.max_power_w and is_integer(len) and
            len in 1..catalog.limits.local_domain_m and
            is_boolean(entry.structure.receive_enabled) and
            (token == nil or
               (entry.body.caster == cid and entry.structure.receive_policy == {:secret, token}))

        _ ->
          false
      end)
  end

  @doc "外链施放时检查实际目标。已连接的供能者可对同一目标再次施放来撤销。"
  def authorize(state, id, actor, params, center) do
    entry = state.thermal.structures[id]

    if attached?(entry, actor) do
      :ok
    else
      check(
        state,
        entry,
        actor,
        params["length_m"],
        nil,
        center,
        ServerTime.server_us(state.server_clock)
      )
    end
  end

  defp check(state, entry, actor, length, token, center, now) do
    s = entry.structure
    owner = entry.body.caster
    expires = get_in(state.thermal, [:sampled_signatures, {actor.cid, owner}])

    cond do
      distance(actor.eye, center) > min(length, state.magic.limits.local_domain_m) ->
        {:error, :chain_out_of_range}

      actor.cid != owner and
          not VoxelRegion.World.structure_permitted?(
            state,
            actor[:combat_scope],
            actor.eye,
            center
          ) ->
        {:error, :harm_forbidden}

      Structure.folded?(s) or s.receive_enabled != true ->
        {:error, :receive_closed}

      Structure.admits?(s, owner, actor, is_integer(expires) and expires > now, token) ->
        :ok

      s.receive_policy == :party ->
        {:error, :party_required}

      s.receive_policy == :owner_only ->
        {:error, :signature_required}

      true ->
        {:error, :key_required}
    end
  end

  @doc "准星链只改目标的内部持久化状态，下一次热提交开始付款。"
  def toggle(state, id, actor, params) do
    entry = state.thermal.structures[id]

    {entry, op} =
      if attached?(entry, actor) do
        {update_in(entry.feeds, &Map.delete(&1, actor.cid)), :cancel}
      else
        {attach(entry, actor, params, nil), :connect}
      end

    Logger.info("voxel_feed sid=#{inspect(id)} cid=#{actor.cid} op=#{op}")
    put_in(state.thermal.structures[id], entry)
  end

  @doc "显式离线时立即撤销当前会话的供能资格。"
  def detach(%{thermal: %{structures: structures}} = state, pid) do
    Enum.reduce(structures, state, fn
      {id, %{feeds: feeds}}, state ->
        kept = Map.reject(feeds, fn {_, link} -> link.player == pid end)
        put_in(state.thermal.structures[id].feeds, kept)

      _, state ->
        state
    end)
  end

  def detach(state, _pid), do: state

  @doc "连施按动作键读取确认姿态与落脚权限，沿用供能的一拍截止时间。"
  def volley_pose(actor) do
    request =
      :gen_server.send_request(
        actor.player,
        {VoxelRegion.World.Volley, actor.identity, actor.action_key}
      )

    response(request, Structure.tick_ms())
  end

  defp response(req, timeout) do
    case :gen_server.receive_response(req, timeout) do
      {:reply, reply} -> reply
      {:error, _} -> {:error, :offline}
      :timeout -> {:error, :context_timeout}
    end
  end

  # 按只读供能契约读取角色，每个供能会话仅发一次，整批共用一拍截止时间。
  defp sources(links) do
    deadline = System.monotonic_time(:millisecond) + Structure.tick_ms()

    links
    |> Enum.map(fn {_, _, l} -> {l.player, l.identity} end)
    |> Enum.uniq()
    |> Enum.map(fn {pid, id} = k -> {k, :gen_server.send_request(pid, {__MODULE__, id})} end)
    |> Map.new(fn {k, req} -> {k, response(req, {:abs, deadline})} end)
  end

  @doc "热提交开始时淘汰到期签名，依次扣款和截流，返回各目标的有序实付输入及账户变更。"
  def prepare(state, ordered, sites, heat, tick, now) do
    links = for {id, %{feeds: feeds}} <- ordered, {cid, l} <- Enum.sort(feeds), do: {id, cid, l}
    prepare_links(links, state, ordered, sites, heat, tick, now)
  end

  defp prepare_links([], state, _, _, _, _, _), do: {state, %{}, %{}}

  defp prepare_links(links, state, ordered, sites, heat, tick, now) do
    state = VoxelRegion.World.CasterAccount.load(state, Enum.map(links, &elem(&1, 1)))
    contexts = sources(links)

    fields =
      for {id, e} <- ordered,
          not Structure.folded?(e.structure),
          e.structure.activity != nil or e.structure.absorber != nil,
          do: {id, sites[id].position}

    {state, inputs, balances} =
      Enum.reduce(links, {state, %{}, %{}}, fn {id, cid, l}, {st, inputs, balances} ->
        target = st.thermal.structures[id]
        center = sites[id].position
        paid = l.power_w * Structure.tick_ms()

        with {:ok, actor} <- contexts[{l.player, l.identity}],
             true <-
               (actor.cid == cid and actor.identity == l.identity and
                  actor[:life_generation] == l.life and actor[:status] != :dead) or
                 {:error, :life_changed},
             :ok <- check(st, target, actor, l.length_m, l.token, center, now),
             left when left >= 0 <- Casting.balance_mj(st, cid) - paid do
          {foot, st} = Canonical.optional_foot_sink(st, actor)
          st = put_in(st.caster_energy[cid], left) |> add(:chain_paid_mj, paid)
          sample = if l.token == nil, do: cid

          {st, remaining} =
            intercept(st, fields, id, actor, center, paid, heat, tick, now, sample)

          Logger.info(
            "voxel_feed sid=#{inspect(id)} cid=#{cid} tick=#{tick} paid_mj=#{paid} delivered_mj=#{remaining} left_mj=#{left}"
          )

          balances = Map.put(balances, cid, left)

          if remaining == 0 do
            {cut(st, id, cid, :intercepted), inputs, balances}
          else
            item = {foot, remaining}
            {st, Map.update(inputs, id, [item], &[item | &1]), balances}
          end
        else
          n when is_integer(n) -> {cut(st, id, cid, :depleted), inputs, balances}
          {:error, why} -> {cut(st, id, cid, why), inputs, balances}
        end
      end)

    {state, inputs, balances}
  end

  defp cut(st, id, cid, why) do
    Logger.info("voxel_feed_cut sid=#{inspect(id)} cid=#{cid} reason=#{why}")
    update_in(st.thermal.structures[id].feeds, &Map.delete(&1, cid))
  end

  @doc "按服务器时间淘汰已过期签名，无结构时同样生效。"
  def expire(%{thermal: %{sampled_signatures: _}} = state, now),
    do:
      update_in(
        state.thermal.sampled_signatures,
        &Map.reject(&1, fn {_, expires} -> expires <= now end)
      )

  def expire(state, _), do: state

  # 从供能者向目标遍历最近点，等距按结构标识排序；每个场只处理上游剩余能量。
  defp intercept(state, fields, id, actor, center, paid, heat, tick, now, sample) do
    fields
    |> Enum.reject(fn {sid, _} -> sid == id end)
    |> Enum.map(fn {sid, pos} ->
      {t, d} = closest(actor.eye, center, pos)
      {t, sid, d, pos}
    end)
    |> Enum.sort()
    |> Enum.reduce_while({state, paid}, fn {_, sid, d, pos}, {st, mj} ->
      e = st.thermal.structures[sid]

      {st, taken} =
        cond do
          actor.cid != e.body.caster and
              not VoxelRegion.World.structure_permitted?(
                state,
                e.body.combat_scope,
                pos,
                actor.eye
              ) ->
            {st, 0}

          e.structure.absorber != nil and d <= e.structure.absorber.radius_m and
              absorbable?(e.structure, e.body.caster, actor.cid, actor[:party_id]) ->
            {st, n} = absorb(st, sid, sample, mj, round(Map.get(heat, sid, 0) * 1000), now)
            {st |> add(:chain_absorbed_mj, n) |> add(:structure_feed_mj, n), n}

          field = Structure.disruption_field(e.structure, d, tick, st.magic) ->
            loss = min(mj, Structure.disruption_energy_mj(field))
            {add(st, :chain_loss_mj, loss), loss}

          true ->
            {st, 0}
        end

      if taken > 0,
        do:
          Logger.info(
            "voxel_feed_intercept sid=#{inspect(id)} cid=#{actor.cid} field=#{inspect(sid)} taken_mj=#{taken}"
          )

      {if(taken == mj, do: :halt, else: :cont), {st, mj - taken}}
    end)
  end

  # 输入按逆序存放，先消耗的链最后才退回废热。早于供能步终止的目标全额退热。
  @doc "已付而未接收的余量记废热，有可写热沉时同步退热。"
  def settle(state, [], _), do: state

  def settle(state, items, accepted) do
    rejected = total(items) - accepted

    {st, 0} =
      Enum.reduce(items, {state, rejected}, fn {foot, n}, {st, remaining} ->
        waste = min(n, remaining)

        st =
          if waste == 0,
            do: st,
            else: Map.update!(st, :thermal, &Casting.cast_waste(&1, foot, waste / 1000))

        {st, remaining - waste}
      end)

    st |> add(:chain_waste_mj, rejected) |> add(:structure_feed_mj, accepted)
  end

  @doc "本拍实际到达目标的链能量，单位 mJ。"
  def total(items), do: Enum.reduce(items, 0, fn {_, n}, sum -> sum + n end)

  # 无印吸收体拦截他人的灵炁；队印只接本人或同队，秘印不匹配其他施放的通路。
  defp absorbable?(s, caster, cid, party) do
    case s.receive_policy do
      :owner_only -> cid != caster
      :party -> cid == caster or (party != nil and party == s.caster_party_id)
      {:secret, _} -> false
    end
  end

  @doc "在实际飞行弦段上截取敌方投射物运转能，最早命中之后的路径不参与。"
  def projectile(state, id, segments, limit, now, absorbers \\ nil) do
    source = state.thermal.structures[id]

    paths =
      for {t0, t1, a, b} <- segments, t0 < limit do
        endpoint =
          if t1 <= limit,
            do: b,
            else:
              Semblance.position(
                source.body.origin,
                source.body.velocity,
                limit,
                source.body.massless
              )

        {t0, min(t1, limit), a, endpoint}
      end

    projectile_receivers(state, source, paths, absorbers || absorbers(Structures.all(state), now))
    |> Enum.reduce({state, false}, fn {_, sid}, {st, changed} ->
      {st, updated, n} = intercept(st, st.thermal.structures[id], sid, now)
      {put_in(st.thermal.structures[id], updated), changed or n > 0}
    end)
  end

  @doc "冻结批首已显现吸收体的几何和接收资格，吞吐与余额仍在命中时顺序结算。"
  def absorbers(entries, now) do
    for {id,
         %{
           structure: %{fold_state: :unfolded, absorber: %{radius_m: r}, anima_enabled: true} = s,
           body: body
         } = e} <- entries,
        not is_map_key(e, :delivery),
        not is_map_key(e, :handoff),
        not is_map_key(body, :infowave) do
      %{
        id: id,
        center: Structures.position(e, now),
        moving: if(s.hinge != nil and body.flight == nil,do: s),
        radius_m: r,
        born_us: body.t0_us,
        caster: body.caster,
        combat_scope: body.combat_scope,
        receive_policy: s.receive_policy,
        caster_party_id: s.caster_party_id
      }
    end
  end

  @doc "按航段、交点和结构身份排序可截流的接收者，不在查询时扣款。"
  def projectile_receivers(state, source, paths, absorbers) do
    receivers =
      for e <- absorbers,
          e.id != source.structure.id,
          absorbable?(e, e.caster, source.body.caster, source.structure.caster_party_id),
          hit = Enum.find_value(paths, &overlap(state, e, source.body.t0_us, &1)),
          do: {hit, e.id}

    Enum.sort(receivers)
  end

  # 运动吸收体沿铰链实段求相对进入和离开比例，仍返回原始弦段的比例。
  defp overlap(state, %{moving: s} = e, origin, {t0, t1, a, b}) when s != nil and t1 > t0 do
    Structures.hinge_spans(s, {0, 0, 0}, origin, t0, t1)
    |> Enum.find_value(fn {u, v, p, q} ->
      lo = (u - t0) / (t1 - t0)
      hi = (v - t0) / (t1 - t0)
      x = Semblance.interpolate(a, b, lo)
      y = Semblance.interpolate(a, b, hi)

      with {_, f} <- sphere_overlap(state, e, origin, {u, v, x, y}, p, q) do
        {t0, lo + (hi - lo) * f}
      end
    end)
  end

  defp overlap(state, e, origin, path),
    do: sphere_overlap(state, e, origin, path, e.center, e.center)

  defp sphere_overlap(state, e, origin_us, {t0, t1, a, b}, c0, c1) do
    delta = Vec.sub(b, a)
    relative = Vec.sub(delta, Vec.sub(c1, c0))
    offset = Vec.sub(c0, a)
    len2 = Vec.dot(relative, relative)
    projection = Vec.dot(offset, relative)
    dist = Vec.dot(offset, offset) - e.radius_m * e.radius_m
    disc = projection * projection - len2 * dist

    if disc >= 0 and (len2 > 0 or dist <= 0) do
      {enter, leave} =
        if len2 == 0 do
          {0.0, 1.0}
        else
          root = :math.sqrt(disc)
          {max(0.0, (projection - root) / len2), min(1.0, (projection + root) / len2)}
        end

      born = (e.born_us - origin_us) / 1.0e6

      start = if t1 > t0, do: max(enter, (born - t0) / (t1 - t0)), else: enter

      if start <= leave and born <= t1 do
        if hit = permitted_hit(state, e, a, delta, start, leave, c0, c1), do: {t0, hit}
      end
    end
  end

  # 弹体或吸收体任一方越界都可能改变许可，按两条轨迹的切点并集分段。
  defp permitted_hit(state, e, a, delta, start, leave, c0, c1) do
    point = fn t -> Vec.add(a, Vec.scale(delta, t)) end
    center = fn t -> Semblance.interpolate(c0, c1, t) end

    allowed = fn t ->
      VoxelRegion.World.structure_permitted?(state, e.combat_scope, center.(t), point.(t))
    end

    crossings =
      for {origin, travel} <- [{a, delta}, {c0, Vec.sub(c1, c0)}],
          axis <- 0..2,
          d = elem(travel, axis),
          d != 0,
          x = elem(origin, axis),
          plane <- planes(e.combat_scope, axis, x + start * d, x + leave * d),
          t = (plane - x) / d,
          start < t and t < leave,
          uniq: true,
          do: t

    ([start | Enum.sort(crossings)] ++ [leave])
    |> Enum.chunk_every(2, 1)
    |> Enum.find_value(fn
      [t, next] ->
        mid = (t + next) / 2

        cond do
          allowed.(t) ->
            t

          allowed.(mid) ->
            # 反向进入时边界本身可能无权，找许可侧首个浮点参数。主权只比较已授权宏格，不重复查询后端。
            inside =
              if e.combat_scope == :sovereignty do
                cells = fn u -> {Semblance.macro(center.(u)), Semblance.macro(point.(u))} end
                pair = cells.(mid)
                fn u -> cells.(u) == pair end
              else
                allowed
              end

            first_inside(t, mid, inside)

          true ->
            nil
        end

      [t] ->
        if allowed.(t), do: t
    end)
  end

  defp first_inside(lo, hi, inside) do
    mid = (lo + hi) / 2

    cond do
      mid == lo or mid == hi -> hi
      inside.(mid) -> first_inside(lo, mid, inside)
      true -> first_inside(mid, hi, inside)
    end
  end

  defp planes(:sovereignty, _, a, b), do: ceil(min(a, b))..floor(max(a, b))//1
  defp planes({low, high}, axis, _, _), do: [elem(low, axis), elem(high, axis)]
  defp planes(nil, _, _, _), do: []

  @doc "在已飞抵的交点按接收者本拍剩余吞吐转账。"
  def intercept(st, source, sid, now) do
    cid = source.body.caster
    sample = if match?({:secret, _}, source.structure.receive_policy), do: nil, else: cid
    {st, n} = absorb(st, sid, sample, source.structure.e_op_mj, 0, now)

    if n > 0 do
      Logger.info(
        "voxel_anima_absorb projectile=#{inspect(source.structure.id)} absorber=#{inspect(sid)} source=#{cid} absorbed_mj=#{n}"
      )

      {add(st, :projectile_absorbed_mj, n), update_in(source.structure.e_op_mj, &(&1 - n)), n}
    else
      {st, source, 0}
    end
  end

  defp absorb(st, id, source, mj, heat, now) do
    case Map.fetch(st.thermal.structures, id) do
      {:ok, e} when not is_map_key(e, :delivery) -> absorb_live(st, e, source, mj, heat, now)
      _ -> {st, 0}
    end
  end

  defp absorb_live(st, e, source, mj, heat, now) do
    id = e.structure.id
    {s, n, events} = Structure.absorb(e.structure, e.body.caster, source, mj, heat)
    st = if n == 0, do: st, else: put_in(st.thermal.structures[id].structure, s)

    st =
      Enum.reduce(events, st, fn {:signature_sampled, cid, origin}, acc ->
        expires = now + @ttl_us

        Logger.info(
          "voxel_signature_sampled sampler=#{cid} source=#{origin} expires_at_us=#{expires}"
        )

        key = {cid, origin}

        update_in(
          acc.thermal,
          &Map.update(&1, :sampled_signatures, %{key => expires}, fn samples ->
            Map.put(samples, key, expires)
          end)
        )
      end)

    {st, n}
  end

  defp add(state, key, n),
    do: update_in(state.thermal, &Map.update(&1, key, n, fn v -> v + n end))

  defp distance({x, y, z}, {a, b, c}), do: :math.sqrt((x - a) ** 2 + (y - b) ** 2 + (z - c) ** 2)

  defp closest({x, y, z}, {a, b, c}, {px, py, pz} = p) do
    {u, v, w} = {a - x, b - y, c - z}
    len2 = u * u + v * v + w * w

    t =
      if len2 == 0,
        do: 0.0,
        else: min(1.0, max(0.0, ((px - x) * u + (py - y) * v + (pz - z) * w) / len2))

    {t, distance(p, {x + t * u, y + t * v, z + t * w})}
  end
end
