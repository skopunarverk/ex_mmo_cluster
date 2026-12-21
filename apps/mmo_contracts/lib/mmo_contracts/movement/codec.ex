defmodule MmoContracts.Movement.Codec do
  import Bitwise
  alias MmoContracts.Movement

  @action_jump 1
  @action_brace 2
  @action_jump_hold 4
  @action_evade 8
  @valid_action_mask 15

  @frame [input_seq: :seq, axis_x: :axis, axis_z: :axis, yaw: :u16, action_flags: :u8]
  @record [
    entity_id: :u64,
    entity_epoch: :u64,
    interest_generation: :u64,
    collision_revision: :u64,
    state: :state,
    life_generation: :u64,
    body_status: :u8
  ]
  @m1_messages %{
    1 =>
      {Movement.InputBatch,
       [identity: :identity, frames: {:array, :u8, {:struct, Movement.InputFrame, @frame}}]},
    2 =>
      {Movement.OwnerAck,
       [
         identity: :identity,
         server_tick: :u64,
         processed_input_seq: :u32,
         collision_revision: :u64,
         state: :state,
         substituted_through_seq: :u32,
         simulation_tick: :u64
       ]},
    4 =>
      {Movement.SpeedScale,
       [identity: :identity, apply_tick: :u64, factor: :f64, input_limit: :f64]},
    5 =>
      {Movement.Impulse,
       [
         identity: :identity,
         apply_tick: :u64,
         impulse_seq: :u64,
         impulse_ns: :vec3,
         source_kind: :u8
       ]},
    6 =>
      {Movement.ActionCue,
       [
         identity: :identity,
         server_tick: :u64,
         entity_id: :u64,
         entity_epoch: :u64,
         life_generation: :u64,
         cue_seq: :u64,
         action_id: :utf8,
         phase: :u8,
         duration_ms: :u16
       ]},
    3 =>
      {Movement.Snapshot,
       [
         identity: :identity,
         server_tick: :u64,
         records: {:array, :u16, {:struct, Movement.SnapshotRecord, @record}}
       ]}
  }

  @moduledoc "M1 输入、本人 ACK 和实体快照的纯合同；不拥有输入槽或时间推进器。"
  alias MmoContracts.Session.Wire

  @doc "M1 Movement 消息编码。"
  def encode(message), do: Wire.encode(2, @m1_messages, message)

  @doc "Movement.Snapshot 固定帧头字节数（M1 9 B 信封 + identity + server_tick + records u16 计数，SSOT）。"
  def snapshot_header_bytes,
    do: 9 + Wire.fixed_bytes(:identity) + Wire.fixed_bytes(:u64) + Wire.fixed_bytes(:u16)

  @doc "单条 Movement.SnapshotRecord 固定线字节数（SSOT，供 Gate 线性 MTU 合包）。"
  def snapshot_record_bytes, do: Wire.fixed_fields_bytes(@record)

  @doc "给定记录条数的 Movement.Snapshot 精确线字节数。"
  def snapshot_wire_size(record_count) when is_integer(record_count) and record_count >= 0,
    do: snapshot_header_bytes() + record_count * snapshot_record_bytes()

  @doc "在网络边界一次解码/拒绝不合法帧。"
  def decode(bytes), do: Wire.decode(2, bytes, @m1_messages, &accept_m1/1)

  @doc "由同一量化整数还原单位圆输入；预测及服务端消费该结果。"
  def axes(%MmoContracts.Movement.InputFrame{axis_x: x, axis_z: z}) do
    x = x / 32767
    z = z / 32767
    length = max(1.0, :math.sqrt(x * x + z * z))
    {x / length, z / length}
  end

  @doc "action_flags 位常量：跳跃（bit 0）。"
  def action_jump, do: @action_jump

  @doc "action_flags 位常量：蓄势缓冲（bit 1）。"
  def action_brace, do: @action_brace

  @doc "action_flags 位常量：跳跃按住持续态（bit 2，水中踩水上浮与贴墙摸沿翻越）。"
  def action_jump_hold, do: @action_jump_hold

  @doc "action_flags 位常量：物理急步闪避按下沿（bit 3，右键战斗态闪避）。"
  def action_evade, do: @action_evade

  @doc "限制输入幅度，不二次乘速度；前摇不能起跳、蹬墙或翻越，保留 brace 位。"
  def constrain({x, z, flags}, limit) do
    scale = max(1.0, :math.sqrt(x * x + z * z) / limit)

    {x / scale, z / scale,
     if(limit < 1.0, do: band(flags, bnot(bor(@action_jump, @action_jump_hold))), else: flags)}
  end

  defp accept_m1(%Movement.InputBatch{frames: frames}) do
    true = length(frames) in 1..6
    true = Enum.all?(frames, &(band(&1.action_flags, bnot(@valid_action_mask)) == 0))
    MmoContracts.Session.Wire.ordered!(Enum.map(frames, & &1.input_seq))
  end

  defp accept_m1(%Movement.Snapshot{records: records}) do
    MmoContracts.Session.Wire.ordered!(Enum.map(records, & &1.entity_id))
    true = Enum.all?(records, &(&1.life_generation > 0 and &1.body_status in 0..2))
    :ok
  end

  defp accept_m1(%Movement.SpeedScale{apply_tick: tick, factor: factor, input_limit: limit}) do
    true = tick > 0 and factor > 0.0 and factor <= 1.0 and limit > 0.0 and limit <= 1.0
    :ok
  end

  defp accept_m1(%Movement.Impulse{
         apply_tick: tick,
         impulse_seq: seq,
         impulse_ns: {jx, jy, jz},
         source_kind: kind
       }) do
    mag2 = jx * jx + jy * jy + jz * jz
    true = tick > 0 and seq > 0 and kind in 0..3 and mag2 > 0.0
    :ok
  end

  defp accept_m1(%Movement.ActionCue{} = cue) do
    true =
      cue.life_generation > 0 and cue.cue_seq > 0 and cue.phase in 1..3 and
        cue.duration_ms <= 60_000

    # Wire 的 :utf8 已验证二进制编码。
    true = Movement.ActionCue.valid_key_bytes?(cue.action_id)
    :ok
  end

  defp accept_m1(_), do: :ok
end
