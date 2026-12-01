defmodule Switchboard.OAuthConnectionRotationTest do
  # This case uses separate committed database connections so FOR UPDATE takes effect across callers.
  use ExUnit.Case, async: false

  import Switchboard.UpstreamOAuthFixtures

  alias Ecto.Adapters.SQL.Sandbox
  alias Switchboard.{Accounts.User, Argus, Connections, Repo, Upstreams}
  alias Switchboard.Connections.Connection

  test "two concurrent calls spend the rotating Argus refresh token once" do
    enable_oauth([:argus])
    marker = Ecto.UUID.generate()

    user =
      Sandbox.unboxed_run(Repo, fn ->
        user =
          Repo.insert!(%User{
            forgejo_id: System.unique_integer([:positive]),
            username: "rotation-demo-#{marker}",
            email: "demo@example.test"
          })

        Repo.insert!(%Connection{
          user_id: user.id,
          system: "argus",
          kind: "oauth",
          status: "ok",
          identity_matches: true,
          expires_at: DateTime.utc_now(:second),
          secret: %{
            "grant_id" => marker,
            "access_token" => "argus_old",
            "refresh_token" => "demo-rotate"
          }
        })

        user
      end)

    on_exit(fn -> Sandbox.unboxed_run(Repo, fn -> Repo.delete!(user) end) end)
    parent = self()

    Req.Test.stub(Upstreams, fn conn ->
      case conn.request_path do
        "/oauth/token" ->
          {conn, form} = read_form(conn)
          assert form["refresh_token"] == "demo-rotate"
          send(parent, {:refresh_started, self()})

          receive do
            :rotate -> :ok
          after
            2_000 -> flunk("duplicate refresh or missing release")
          end

          Req.Test.json(conn, %{
            access_token: "argus_fresh",
            refresh_token: "demo-next",
            expires_in: 3600
          })

        "/api/v1/me" ->
          assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer argus_fresh"]
          identity(conn, user)
      end
    end)

    call = fn ->
      Sandbox.unboxed_run(Repo, fn ->
        assert {:ok, cred} = Connections.credential(user, "argus")
        send(parent, {:calling, self()})
        Argus.me(cred)
      end)
    end

    first = Task.async(call)
    assert_receive {:calling, first_pid}, 2_000
    assert_receive {:refresh_started, ^first_pid}, 2_000
    second = Task.async(call)
    assert_receive {:calling, second_pid}, 2_000
    refute_receive {:refresh_started, ^second_pid}, 100
    send(first_pid, :rotate)

    assert {:ok, %{"email" => "demo@example.test"}} = Task.await(first, 3_000)
    assert {:ok, %{"email" => "demo@example.test"}} = Task.await(second, 3_000)
    refute_received {:refresh_started, _}
  end
end
