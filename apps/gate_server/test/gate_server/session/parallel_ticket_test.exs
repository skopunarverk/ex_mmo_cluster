defmodule GateServer.Session.ParallelTicketTest do
  use ExUnit.Case, async: false
  alias AuthServer.Identity
  alias GateServer.Session.Auth

  test "开发入口并存时，仍按场景消费正式账号票据且不能重放" do
    MmoTest.Database.start!()
    {:ok, started} = Application.ensure_all_started(:auth_server)
    on_exit(fn -> Enum.each(Enum.reverse(started), &Application.stop/1) end)

    previous =
      for key <- [:dev_auto_login, :mail_adapter, :test_mail_recipient],
          do: {key, Application.get_env(:auth_server, key)}

    on_exit(fn -> for {key, v} <- previous, do: Application.put_env(:auth_server, key, v) end)
    Application.put_env(:auth_server, :dev_auto_login, true)
    Application.put_env(:auth_server, :mail_adapter, AuthServer.TestMailer)
    Application.put_env(:auth_server, :test_mail_recipient, self())
    {:ok, [invite]} = AuthServer.Admin.generate_invites(1, "gate", nil)
    email = "parallel#{System.unique_integer([:positive])}@example.test"
    :ok = Identity.send_registration_email(email, invite.code, "localhost")
    assert_receive {:account_mail, ^email, :registration, code}
    {:ok, _} = Identity.register(email, "12345678", code, invite.code)
    {:ok, session} = Identity.login(email, "12345678", false)
    {:ok, ticket} = Identity.game_ticket(session.access_token, 100, :hello)
    join = Map.merge(ticket, %{cid: String.to_integer(ticket.cid), scene_id: 100})
    assert {:ok, _, ref} = Auth.join(join, :hello)
    Process.demonitor(ref, [:flush])
    assert {:error, _} = Auth.join(join, :hello)
  end
end
