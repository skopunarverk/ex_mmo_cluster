defmodule Ortutol.Probe do
  @moduledoc "仅验收。单连接经真实 Gate 验证入场身份、碰撞基线、Ready 和移动回执。"
  alias MmoContracts.{Session, Movement, Voxel}

  @doc "对正式票据只尝试一次，任意结果均释放端点。"
  def run(ticket) do
    opts = Application.fetch_env!(:gate_server, :quic)

    {:ok, conn} =
      :quicer.connect(
        ~c"localhost",
        opts[:port],
        [
          alpn: [~c"voxim-m1"],
          verify: :verify_peer,
          cacertfile: String.to_charlist(opts[:certfile]),
          peer_bidi_stream_count: 2,
          datagram_receive_enabled: 1
        ],
        5000
      )

    try do
      {:ok, control} = :quicer.start_stream(conn, active: true)
      {:ok, voxel} = :quicer.start_stream(conn, active: true)

      join = %Session.Join{
        scene_id: 100,
        request_id: 1,
        cid: String.to_integer(ticket["cid"]),
        username: ticket["username"],
        token: ticket["token"]
      }

      {:ok, _} = :quicer.async_send(control, [<<1>>, frame(opts[:hello]), frame(join)], 0)
      {:ok, _} = :quicer.async_send(voxel, <<2>>, 0)
      deadline = System.monotonic_time(:millisecond) + 45000
      {hello, buf} = read(control, 1, Session.Hello, deadline)
      true = hello == opts[:hello]
      {start, buf} = read(control, buf, Session.SessionStart, deadline)
      %{scene_id: 100} = id = start.identity
      {boot, voxel_buf} = read(voxel, 2, Voxel.CanonicalBootstrap, deadline)

      true =
        boot.identity == id and boot.content_version == start.content_version and
          boot.transaction_seq == start.baseline_transaction_seq and
          boot.collision_revision == start.collision_revision

      true = length(boot.regions) > 0
      IO.inspect({id, start.state.position, length(boot.regions)}, label: "canonical_bootstrap")

      time = %Session.TimeProbe{request_id: 2, client_send_us: System.system_time(:microsecond)}
      {:ok, _} = :quicer.async_send(control, frame(time), 0)
      {%Session.TimeReply{request_id: 2}, buf} = read(control, buf, Session.TimeReply, deadline)

      ready = %Session.Ready{
        identity: id,
        baseline_transaction_seq: boot.transaction_seq,
        collision_revision: boot.collision_revision,
        shard_id: boot.shard_id
      }

      {:ok, _} = :quicer.async_send(control, frame(ready), 0)

      {%Session.InputStart{identity: ^id} = input, _} =
        read(control, buf, Session.InputStart, deadline)

      frames =
        for i <- 0..5,
            do: %Movement.InputFrame{
              input_seq: input.first_input_seq + i,
              axis_x: 32767,
              axis_z: 0,
              yaw: 0,
              action_flags: 0
            }

      {:ok, data} = Movement.Codec.encode(%Movement.InputBatch{identity: id, frames: frames})
      {:ok, _} = :quicer.async_send_dgram(conn, IO.iodata_to_binary(data))
      ack(conn, input, deadline)
      actions(voxel, voxel_buf, boot, deadline)
    after
      :quicer.close_connection(conn)
    end
  end

  defp ack(conn, input, deadline) do
    bytes = recv(conn, deadline)

    case Movement.Codec.decode(bytes) do
      {:ok, %Movement.OwnerAck{} = a}
      when a.identity == input.identity and a.processed_input_seq >= input.first_input_seq and
             a.state.position != input.state.position and a.state.grounded == 1 ->
        IO.inspect({a.processed_input_seq, a.state.position}, label: "ready_grounded_motion")

      _ ->
        ack(conn, input, deadline)
    end
  end

  # 只测试。从真实射线命中的铺地砖获取材料，玩家承担与普通客户端相同的频率与库存约束。
  defp actions(stream, buf, boot, deadline) do
    {a, b, c} = boot.l0_min
    {x, y, z} = boot.l0_max_exclusive

    send_voxel(
      stream,
      <<0x76, boot.transaction_seq::64, a::signed-32, b::signed-32, c::signed-32, x::signed-32,
        y::signed-32, z::signed-32, 1>>
    )

    # 使用正式目录的照明术，方向指向广场上方。
    catalog = VoxelRegion.Magic.Catalog.load(System.fetch_env!("VOXIM_MAGIC_CATALOG_PATH"))
    lamp = Enum.find(catalog.presets, &(&1.id == "lamp")).program

    send_voxel(
      stream,
      <<0x82, 10::64, 10::32, 100::64, 1, catalog.digest::binary, 0.0::float-64, 1.0::float-64,
        0.0::float-64, 0::376, byte_size(lamp)::16, lamp::binary>>
    )

    {spell, buf} = result(stream, buf, 10, deadline)
    IO.inspect(spell, label: "lamp")

    ray = fn id, action, {i, j, k, inc, m} ->
      send_voxel(
        stream,
        <<0x7D, id::64, id::32, 100::64, action, 0.0::float-64, -0.7071067811865476::float-64,
          0.7071067811865476::float-64, i::signed-64, j::signed-64, k::signed-64, inc::64, 0::96,
          m::16, 1::16, 0, 0>>
      )
    end

    ray.(20, 0, {0, 0, 0, 0, 0})
    {{i, j, k, inc, m, hp, defense}, buf} = result(stream, buf, 20, deadline)
    IO.inspect({i, j, k, m, hp, defense}, label: "pick_target")
    {:ok, route} = WorldServer.Movement.route(100)
    {:ok, tool} = VoxelRegion.World.tool_definition(route.world_ref, 1)
    hits = ceil(hp / (tool["power"] - defense))
    true = hits in 1..12

    {buf, seq} =
      Enum.reduce(1..hits, {buf, 0}, fn n, {rest, previous} ->
        if n > 1, do: Process.sleep(ceil(tool["interval_seconds"] * 1000))
        ray.(20 + n, 1, {i, j, k, inc, m})
        {{0, seq, _}, rest} = result(stream, rest, 20 + n, deadline)
        true = seq > previous
        {rest, seq}
      end)

    send_voxel(
      stream,
      <<0x7F, 40::64, 40::32, 100::64, 1, div(i, 8)::signed-32, div(j, 8)::signed-32,
        div(k, 8)::signed-32, 1::16, m::16>>
    )

    {{0, built, _}, _} = result(stream, buf, 40, deadline)
    true = built > seq
    IO.inspect({hits, seq, built}, label: "mined_and_rebuilt")
    {0, _, _} = spell
  end

  defp send_voxel(stream, bytes) do
    {:ok, _} = :quicer.async_send(stream, <<byte_size(bytes)::32, bytes::binary>>, 0)
  end

  defp result(stream, <<n::32, bytes::binary-size(n), tail::binary>>, id, deadline) do
    case bytes do
      <<0x68, ^id::64, ^id::32, 100::64, code, seq::64, 0::16, len::16, text::binary-size(len)>> ->
        {{code, seq, text}, tail}

      <<0x7E, ^id::64, _::64, i::signed-64, j::signed-64, k::signed-64, 0, inc::64, 0::96, m::16,
        hp::float-64, _::float-64, defense::float-64, _::binary>> ->
        {{i, j, k, inc, m, hp, defense}, tail}

      _ ->
        result(stream, tail, id, deadline)
    end
  end

  defp result(stream, buf, id, deadline),
    do: result(stream, buf <> recv(stream, deadline), id, deadline)

  defp frame(message) do
    {:ok, data} = Session.Codec.encode(message)
    [<<IO.iodata_length(data)::32>>, data]
  end

  defp read(stream, prefix, type, deadline) when is_integer(prefix) do
    <<^prefix, bytes::binary>> = recv(stream, deadline)
    read(stream, bytes, type, deadline)
  end

  defp read(stream, <<len::32, msg::binary-size(len), rest::binary>>, type, deadline) do
    decoded =
      if type == Voxel.CanonicalBootstrap,
        do: Voxel.Codec.decode_m1(msg),
        else: Session.Codec.decode(msg)

    case decoded do
      {:ok, %^type{} = found} -> {found, rest}
      _ -> read(stream, rest, type, deadline)
    end
  end

  defp read(stream, buf, type, deadline),
    do: read(stream, buf <> recv(stream, deadline), type, deadline)

  defp recv(stream, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)
    if remaining <= 0, do: raise("QUIC 验证超时")

    receive do
      {:quic, bytes, ^stream, _} when is_binary(bytes) -> bytes
      {:quic, :shutdown, _, reason} -> raise "QUIC 关闭 #{inspect(reason)}"
    after
      remaining -> raise "QUIC 接收超时"
    end
  end
end
