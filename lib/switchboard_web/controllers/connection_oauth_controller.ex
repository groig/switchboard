defmodule SwitchboardWeb.ConnectionOAuthController do
  @moduledoc "The signed-in browser flow for upstream OAuth connections."
  use SwitchboardWeb, :controller

  alias Switchboard.Connections
  alias Switchboard.Connections.OAuthClient
  alias SwitchboardWeb.ConnectionOAuth

  def connect(conn, _params) do
    system = conn.assigns[:oauth_system] || conn.path_params["system"]

    case OAuthClient.fetch(system) do
      {:ok, provider} ->
        {conn, state, verifier} = ConnectionOAuth.begin(conn, system)

        url =
          OAuthClient.authorize_url(provider, state, verifier, OAuthClient.callback_url(system))

        redirect(conn, external: url)

      _ ->
        unavailable(conn)
    end
  end

  def callback(conn, params) do
    system = conn.assigns[:oauth_system] || conn.path_params["system"]

    case OAuthClient.fetch(system) do
      {:ok, provider} ->
        {conn, exchange} = ConnectionOAuth.consume(conn, system, params["state"])
        complete(conn, provider, system, params, exchange)

      _ ->
        unavailable(conn)
    end
  end

  defp complete(conn, provider, system, params, exchange) do
    scope = conn.assigns.current_scope

    result =
      with {:ok, verifier} <- exchange,
           true <- OAuthClient.valid_issuer?(provider, params["iss"]) || {:error, :wrong_issuer},
           {:ok, code} <- code(params) do
        Connections.complete_oauth(
          scope,
          provider,
          code,
          verifier,
          OAuthClient.callback_url(system)
        )
      end

    {:ok, mod} = Switchboard.Upstreams.fetch(system)

    case result do
      :ok ->
        back(conn, system, :info, gettext("%{system} connected.", system: mod.label()))

      {:error, reason} ->
        Connections.oauth_failed(scope, system, reason)
        back(conn, system, :error, error_message(reason, mod.label()))
    end
  end

  defp code(%{"error" => _}), do: {:error, :cancelled}

  defp code(%{"code" => code}) when is_binary(code) and byte_size(code) in 1..2048,
    do: {:ok, code}

  defp code(_), do: {:error, :missing_code}

  defp unavailable(conn) do
    conn
    |> put_flash(:error, gettext("OAuth is unavailable for this connection."))
    |> redirect(to: ~p"/connections")
  end

  defp back(conn, system, kind, message),
    do:
      conn
      |> put_flash(kind, message)
      |> redirect(to: ~p"/connections" <> "#connection-#{system}")

  defp error_message(:invalid_state, _),
    do: gettext("This connection request expired or came from another browser. Try again.")

  defp error_message(:cancelled, name),
    do: gettext("Connecting %{system} was cancelled.", system: name)

  defp error_message(:identity_mismatch, name),
    do: gettext("The %{system} account does not match your Switchboard account.", system: name)

  defp error_message(_, name),
    do: gettext("Connecting %{system} failed. Try again.", system: name)
end
