defmodule Switchboard.PlaneBrokerStub do
  @moduledoc """
  A Plane token broker (`broker.test`) and the Plane API (`plane.test`) for broker tests.

  `configure/0` turns the broker on for one (synchronous) test. `stub/2` answers broker calls
  with `broker` (`:ok`, `{:refuse, reason}`, `{:status, n}`, `:down`) and Plane with `plane`
  (`:ok`, `:wrong_workspace`, `:other_account`, `:rejected`). Every broker call is sent to the
  test as `{:broker, method, path, authorization, body}`.
  """
  import ExUnit.Callbacks, only: [on_exit: 1]

  @secret "broker-secret-0123456789abcdef0123456789"

  def secret, do: @secret

  def configure do
    previous = Application.get_env(:switchboard, Switchboard.Upstreams)

    Application.put_env(
      :switchboard,
      Switchboard.Upstreams,
      Keyword.put(previous, :plane_broker, url: "http://broker.test", secret: @secret)
    )

    on_exit(fn -> Application.put_env(:switchboard, Switchboard.Upstreams, previous) end)
  end

  @doc "Installs the stub; returns the token the broker hands out (unique: Plane reads are cached per key)."
  def stub(email, broker \\ :ok, plane \\ :ok, token \\ nil) do
    test = self()
    token = token || "plane_api_made_#{System.unique_integer([:positive])}"

    Req.Test.stub(Switchboard.Upstreams, fn conn ->
      case conn.host do
        "broker.test" -> broker(conn, test, broker, token)
        "plane.test" -> plane(conn, email, plane, token)
      end
    end)

    token
  end

  defp broker(conn, test, behaviour, token) do
    {:ok, raw, conn} = Plug.Conn.read_body(conn)
    body = if raw == "", do: nil, else: Jason.decode!(raw)
    auth = Plug.Conn.get_req_header(conn, "authorization")
    send(test, {:broker, conn.method, conn.request_path, auth, body})

    case {behaviour, conn.method} do
      {:down, _} ->
        Req.Test.transport_error(conn, :econnrefused)

      {{:status, status}, _} ->
        conn |> Plug.Conn.put_status(status) |> Req.Test.json(%{"error" => "internal"})

      {{:refuse, reason}, _} ->
        conn |> Plug.Conn.put_status(403) |> Req.Test.json(%{"error" => reason})

      {:ok, "POST"} ->
        conn
        |> Plug.Conn.put_status(201)
        |> Req.Test.json(%{
          "token" => token,
          "id" => "8d7f0c4e-1b0a-4e8e-9d55-3f1f3b1a2c01",
          "expires_at" => "2027-05-31T10:00:00.123456+00:00"
        })

      {:ok, "DELETE"} ->
        Req.Test.json(conn, %{"revoked" => true, "already" => false})
    end
  end

  defp plane(conn, email, behaviour, token) do
    key = Plug.Conn.get_req_header(conn, "x-api-key")

    case {behaviour, conn.request_path} do
      {_, _} when key != [token] ->
        Plug.Conn.send_resp(conn, 401, "")

      {:rejected, _} ->
        Plug.Conn.send_resp(conn, 401, "")

      {:other_account, "/api/v1/users/me/"} ->
        Req.Test.json(conn, %{"email" => "someone-else@example.com"})

      {_, "/api/v1/users/me/"} ->
        Req.Test.json(conn, %{"email" => email, "display_name" => "ana"})

      {:wrong_workspace, _} ->
        Plug.Conn.send_resp(conn, 403, "")

      {_, "/api/v1/workspaces/acme/projects/"} ->
        Req.Test.json(conn, %{"results" => []})

      _ ->
        Plug.Conn.send_resp(conn, 404, "")
    end
  end
end
