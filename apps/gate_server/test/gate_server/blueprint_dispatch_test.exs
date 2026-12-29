Code.require_file("../../../voxel_region/test/support/world_fixtures.exs", __DIR__)
Code.require_file("../../../voxel_region/test/support/blueprint_fixture.exs", __DIR__)

Code.require_file("../../../voxel_region/test/support/world_clock.exs", __DIR__)
Code.require_file("../../../voxel_region/test/support/movable_fixture.exs", __DIR__)

defmodule GateServer.BlueprintDispatchTest do
  @moduledoc "只测试：连接和角色为替身，解码、派发、Scene 意图、World 与下行编码走真实入口。"
  use ExUnit.Case, async: false
  alias GateServer.Session.{Dispatch, Sink}
  import VoxelRegion.TestSupport.Blueprint

  test "0x89 装填回执在前，随后刷新同一笔事务的余额", ctx do
    c =
      ctx
      |> Map.put(:world_opts, world_profile: VoxelRegion.TestSupport.isolated_profile())
      |> setup_world()
      |> install([{:fill, 19, [{0, 1, 0}]}], %{19 => 2_097_152})

    {birth, occ} = c.id

    state = %{
      status: :in_scene,
      voxim_overlay: true,
      cid: c.actor.cid,
      player: c.actor.player,
      identity: c.actor.identity,
      received_us: 2_000_000,
      clock_node: node(),
      world_ref: c.w,
      sink: Sink.quic(self(), :session)
    }

    assert {:ok, msg} =
             MmoContracts.Voxel.Codec.decode(
               <<0x89, 42::64, 2::32, 1::64, birth::64, occ::32, 0, 19::16>>
             )

    assert {:ok, _} = Dispatch.handle(msg, state)
    assert_receive {:mmo_voxel_bytes, :session, first}
    assert <<0x68, 42::64, 2::32, 1::64, 0, seq::64, _::binary>> = first
    assert seq == birth + 1

    assert_receive {:mmo_voxel_bytes, :session,
                    <<0x81, 42::64, ^seq::64, 19::16, 0::64, 2_097_152::32>>}
  end

  test "已鉴权 0x8B 经 Scene 意图和 World 得到同序号的 0x68 与类型 9", ctx do
    alias MmoContracts.Voxel.Codec
    c = VoxelRegion.TestSupport.Movable.door(ctx)
    identity = c.actor.identity

    state = %{
      status: :in_scene,
      voxim_overlay: true,
      cid: c.actor.cid,
      player: c.actor.player,
      identity: identity,
      received_us: 2_000_000,
      clock_node: node(),
      world_ref: c.w,
      sink: Sink.quic(self(), :session)
    }

    VoxelRegion.World.update_movable_window(
      c.w,
      self(),
      identity,
      {{0, 0, 0}, {1, 1, 1}},
      c.actor
    )

    assert_receive {:mmo_reliable, ^identity, 2, %{full_replace: 1, locks: [], transitions: []}}
    assert {:ok, msg} = Codec.decode(<<0x8B, 42::64, 2::32, 1::64, c.b::64, 0::32, 1::32, 0, 0>>)
    assert {:ok, _} = Dispatch.handle(msg, state)

    assert_receive {:mmo_voxel_bytes, :session,
                    <<0x68, 42::64, 2::32, 1::64, 0, seq::64, _::binary>>}

    assert_receive {:mmo_reliable, ^identity, 2,
                    %{transitions: [%{phase: 1, start_seq: ^seq, motion_kind: 2}]} = event}

    assert {:ok, bytes} = Codec.encode_m1(event)
    assert {:ok, ^event} = Codec.decode_m1(bytes)
    VoxelRegion.TestSupport.WorldClock.advance(c.clock, 250)
    assert_receive {:mmo_reliable, ^identity, 2, %{transitions: [%{phase: 2, end_seq: last}]}}
    assert last == seq + 1
  end
end
