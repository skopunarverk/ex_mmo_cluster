# 仅本地验证。使用正式服务根，替换邮件投递，不修改账号或世界表。
Code.require_file("apps/auth_server/test/support/test_mailer.ex")
Application.put_env(:auth_server, :mail_adapter, AuthServer.TestMailer)
Application.put_env(:auth_server, :test_mail_recipient, self())
{:ok, [invite]} = AuthServer.Admin.generate_invites(1, "dual", nil)
email = "dual@example.test"
:ok = AuthServer.Identity.send_registration_email(email, invite.code, "localhost")

receive do
  {:account_mail, ^email, :registration, code} ->
    {:ok, _} = AuthServer.Identity.register(email, "OrtutolDemo1", code, invite.code)
after
  5000 -> raise "未收到临时测试验证码"
end

Application.delete_env(:auth_server, :mail_adapter)
Application.delete_env(:auth_server, :test_mail_recipient)
IO.inspect(WorldServer.WorldManager.catalog_entries(), label: "dual_ready")

case System.fetch_env!("ORTUTOL_MODE") do
  "serve" ->
    IO.puts("HTTP 127.0.0.1:20080 / QUIC 20083 / 临时账号 dual@example.test 密码 OrtutolDemo1")
    Process.sleep(:infinity)

  "--verify" ->
    Code.require_file("smoke.exs", __DIR__)
end
