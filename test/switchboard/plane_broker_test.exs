defmodule Switchboard.PlaneBrokerTest do
  # Changes the application config for the broker, so not async.
  use Switchboard.DataCase, async: false

  import Switchboard.OAuthFixtures

  alias Switchboard.{Connections, PlaneBrokerStub, Repo, Scope}
  alias Switchboard.Audit.Event
  alias Switchboard.Connections.Connection
  alias Switchboard.Plane.Broker

  @token_id "8d7f0c4e-1b0a-4e8e-9d55-3f1f3b1a2c01"

  setup do
    user = user_fixture(%{email: "Ana@Example.com"})
    {:ok, user: user, scope: Scope.for_user(user, via: :browser)}
  end

  describe "not configured" do
    test "the broker is off and Plane stays personal-token only", %{scope: scope} do
      refute Broker.configured?()
      refute Connections.plane_broker?()
      assert {:error, :not_configured} = Broker.create("ana@example.com")
      assert {:error, :not_configured} = Broker.revoke("ana@example.com", @token_id)
      assert {:error, :not_configured} = Connections.connect_plane(scope)
    end
  end

  describe "client" do
    setup do
      PlaneBrokerStub.configure()
    end

    test "creates a token with the shared secret and a capped label and expiry" do
      token = PlaneBrokerStub.stub("ana@example.com")

      assert {:ok, %{token: ^token, id: @token_id, expires_at: expires_at}} =
               Broker.create("ana@example.com")

      assert expires_at == ~U[2027-05-31 10:00:00Z]
      bearer = "Bearer " <> PlaneBrokerStub.secret()

      assert_received {:broker, "POST", "/tokens", [^bearer],
                       %{
                         "email" => "ana@example.com",
                         "label" => "Switchboard",
                         "expires_in_days" => 180
                       }}
    end

    test "maps each refusal to a reason" do
      for {wire, reason} <- [
            {"user_not_found", :plane_user_not_found},
            {"user_inactive", :plane_user_inactive},
            {"user_is_bot", :plane_user_is_bot},
            {"not_workspace_member", :not_workspace_member},
            {"unauthorized", :broker_unavailable}
          ] do
        PlaneBrokerStub.stub("ana@example.com", {:refuse, wire})
        assert {:error, ^reason} = Broker.create("ana@example.com")
      end
    end

    test "a broker that is down or failing is unavailable" do
      for behaviour <- [:down, {:status, 500}] do
        PlaneBrokerStub.stub("ana@example.com", behaviour)
        assert {:error, :broker_unavailable} = Broker.create("ana@example.com")
        assert {:error, :broker_unavailable} = Broker.revoke("ana@example.com", @token_id)
      end
    end

    test "revokes by id and email; a token already gone counts as revoked" do
      PlaneBrokerStub.stub("ana@example.com")
      assert :ok = Broker.revoke("ana@example.com", @token_id)
      path = "/tokens/" <> @token_id
      assert_received {:broker, "DELETE", ^path, _, %{"email" => "ana@example.com"}}

      Req.Test.stub(Switchboard.Upstreams, fn conn ->
        conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"error" => "token_not_found"})
      end)

      assert :ok = Broker.revoke("ana@example.com", @token_id)
    end
  end

  describe "connecting" do
    setup do
      PlaneBrokerStub.configure()
    end

    test "stores the verified token like a pasted one, with the broker id, and audits it", %{
      scope: scope,
      user: user
    } do
      token = PlaneBrokerStub.stub(user.email)

      assert {:ok, %Connection{kind: "broker", status: "ok", identity_matches: true}} =
               Connections.connect_plane(scope)

      # The signed-in email, never one the person typed.
      assert_received {:broker, "POST", "/tokens", _, %{"email" => "Ana@Example.com"}}

      conn = Connections.get(user, "plane")
      assert conn.expires_at == ~U[2027-05-31 10:00:00Z]

      assert conn.secret == %{
               "token" => token,
               "broker_token_id" => @token_id,
               "broker_email" => "Ana@Example.com"
             }

      # Encrypted at rest.
      %{rows: [[raw]]} =
        Repo.query!("SELECT secret FROM connections WHERE id = $1", [dump(conn.id)])

      refute raw =~ token

      assert {:ok, %{"token" => ^token, "connection_id" => _}} =
               Connections.credential(user, "plane")

      assert [%Event{action: "connection.linked", args: args}] = events()
      assert args == %{"system" => "plane", "status" => "ok", "via" => "broker"}
    end

    test "a token Plane doesn't accept is revoked again and not stored", %{
      scope: scope,
      user: user
    } do
      for {plane, reason} <- [
            {:wrong_workspace, :not_workspace_member},
            {:other_account, :token_check_failed},
            {:rejected, :token_check_failed}
          ] do
        PlaneBrokerStub.stub(user.email, :ok, plane)
        assert {:error, ^reason} = Connections.connect_plane(scope)
        assert_received {:broker, "DELETE", "/tokens/" <> @token_id, _, _}
        refute Connections.get(user, "plane")
      end

      assert [%Event{action: "connection.broker_failed", outcome: "error"} | _] = events()
    end

    test "refusals are audited and nothing is stored", %{scope: scope, user: user} do
      PlaneBrokerStub.stub(user.email, {:refuse, "not_workspace_member"})
      assert {:error, :not_workspace_member} = Connections.connect_plane(scope)
      refute Connections.get(user, "plane")

      assert [%Event{action: "connection.broker_failed", error: "not_workspace_member"}] =
               events()
    end

    test "a person without an email can't use the broker" do
      user = user_fixture(%{email: nil})
      assert {:error, :no_email} = Connections.connect_plane(Scope.for_user(user))
      refute_received {:broker, _, _, _, _}
    end

    test "reconnecting replaces the token and revokes the old one", %{scope: scope, user: user} do
      PlaneBrokerStub.stub(user.email)
      {:ok, _} = Connections.connect_plane(scope)
      assert_received {:broker, "POST", _, _, _}

      second = PlaneBrokerStub.stub(user.email)
      {:ok, _} = Connections.connect_plane(scope)
      assert_received {:broker, "POST", _, _, _}
      assert_received {:broker, "DELETE", "/tokens/" <> @token_id, _, _}
      assert Connections.get(user, "plane").secret["token"] == second
    end

    test "pasting a personal token over a broker token revokes the broker token", %{
      scope: scope,
      user: user
    } do
      PlaneBrokerStub.stub(user.email)
      {:ok, _} = Connections.connect_plane(scope)
      pasted = PlaneBrokerStub.stub(user.email)

      assert {:ok, %Connection{kind: "personal"}} =
               Connections.link_plane(scope, %{"token" => pasted})

      assert_received {:broker, "DELETE", "/tokens/" <> @token_id, _, _}
    end
  end

  describe "disconnecting and expiry" do
    setup %{scope: scope, user: user} do
      PlaneBrokerStub.configure()
      PlaneBrokerStub.stub(user.email)
      {:ok, _} = Connections.connect_plane(scope)
      :ok
    end

    test "revokes through the broker, then deletes locally", %{scope: scope, user: user} do
      assert :ok = Connections.unlink(scope, "plane")

      assert_received {:broker, "DELETE", "/tokens/" <> @token_id, _,
                       %{"email" => "Ana@Example.com"}}

      refute Connections.get(user, "plane")

      assert [%Event{action: "connection.unlinked", args: %{"revoked" => true}} | _] = events()
    end

    test "with the broker down, still deletes locally and says so", %{scope: scope, user: user} do
      PlaneBrokerStub.stub(user.email, :down)
      assert {:ok, :not_revoked} = Connections.unlink(scope, "plane")
      refute Connections.get(user, "plane")
      assert [%Event{action: "connection.unlinked", args: %{"revoked" => false}} | _] = events()
    end

    test "an expired, or soon expiring, token asks to reconnect", %{user: user} do
      conn = Connections.get(user, "plane")
      refute Connections.reconnect_soon?(conn)

      soon = DateTime.add(DateTime.utc_now(:second), 3, :day)
      conn = conn |> Ecto.Changeset.change(expires_at: soon) |> Repo.update!()
      assert Connections.reconnect_soon?(conn)
      assert {:ok, _} = Connections.credential(user, "plane")

      past = DateTime.add(DateTime.utc_now(:second), -1, :second)
      conn |> Ecto.Changeset.change(expires_at: past) |> Repo.update!()
      assert {:error, :needs_reconnect} = Connections.credential(user, "plane")
    end

    test "a token Plane rejects during a read is marked for reconnection", %{user: user} do
      {:ok, cred} = Connections.credential(user, "plane")
      PlaneBrokerStub.stub(user.email, :ok, :rejected, cred["token"])
      # A read the connect check didn't already cache.
      assert {:error, :unauthorized} = Switchboard.Plane.projects(cred, user.id)

      assert %Connection{status: "needs_reconnect"} = Connections.get(user, "plane")
      assert {:error, :needs_reconnect} = Connections.credential(user, "plane")
    end

    test "testing a rejected broker token asks to reconnect", %{scope: scope, user: user} do
      PlaneBrokerStub.stub(user.email, :ok, :rejected)
      assert {:ok, %Connection{status: "needs_reconnect"}} = Connections.test(scope, "plane")
      assert Connections.reconnect_soon?(Connections.get(user, "plane"))
    end
  end

  defp events, do: Repo.all(from e in Event, order_by: [desc: e.at, desc: e.id])
  defp dump(id), do: Ecto.UUID.dump!(id)
end
