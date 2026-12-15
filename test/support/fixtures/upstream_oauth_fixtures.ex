defmodule Switchboard.UpstreamOAuthFixtures do
  import ExUnit.Callbacks
  import Phoenix.ConnTest

  @endpoint SwitchboardWeb.Endpoint

  alias Switchboard.Upstreams

  def enable_oauth(systems, client_secret \\ "demo-client-secret") do
    previous = Application.fetch_env!(:switchboard, Upstreams)

    config =
      Enum.reduce(systems, previous, fn system, config ->
        Keyword.update!(config, system, fn settings ->
          Keyword.merge(settings,
            oauth_client_id: "demo-client",
            oauth_client_secret: client_secret
          )
        end)
      end)

    Application.put_env(:switchboard, Upstreams, config)
    on_exit(fn -> Application.put_env(:switchboard, Upstreams, previous) end)
  end

  def connect_microsoft(conn, code \\ "demo-code") do
    started = get(conn, "/auth/microsoft")
    url = URI.parse(redirected_to(started))
    params = %{"code" => code, "state" => URI.decode_query(url.query)["state"]}

    started
    |> recycle()
    |> Map.put(:secret_key_base, started.secret_key_base)
    |> get("/auth/microsoft/callback", params)
  end

  def read_form(conn) do
    {:ok, form, conn} = Plug.Conn.read_body(conn)
    {conn, URI.decode_query(form)}
  end

  def identity(conn, user) do
    case conn.host do
      "argus.test" ->
        conn
        |> Plug.Conn.put_resp_content_type("text/markdown")
        |> Plug.Conn.send_resp(
          200,
          "Email: #{user.email}\nName: Demo User\nRole: member\nTeams: none\n"
        )

      "chat.test" ->
        Req.Test.json(conn, %{
          _id: "demo-id",
          username: user.username,
          emails: [%{address: user.email}]
        })

      "outline.test" ->
        Req.Test.json(conn, %{data: %{user: %{email: user.email}}})
    end
  end
end
