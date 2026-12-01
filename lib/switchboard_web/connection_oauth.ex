defmodule SwitchboardWeb.ConnectionOAuth do
  @moduledoc false

  import Plug.Conn

  alias Switchboard.Connections.OAuthFlow
  alias SwitchboardWeb.Endpoint

  @salt "upstream OAuth flow"
  @session :connection_oauth

  def begin(conn, system) do
    user = conn.assigns.current_scope.user
    {state, verifier} = OAuthFlow.begin(user.id, system)

    sealed =
      Phoenix.Token.encrypt(
        Endpoint,
        @salt,
        {user.id, user.session_version, system, state, verifier}
      )

    session = Map.put(get_session(conn, @session) || %{}, system, sealed)
    {put_session(conn, @session, session), state, verifier}
  end

  def consume(conn, system, given) do
    user = conn.assigns.current_scope.user
    {sealed, session} = Map.pop(get_session(conn, @session) || %{}, system)
    conn = put_session(conn, @session, session)

    with true <- is_binary(given) and is_binary(sealed),
         {:ok, {id, version, ^system, state, verifier}} <-
           Phoenix.Token.decrypt(Endpoint, @salt, sealed, max_age: OAuthFlow.ttl()),
         true <- {id, version} == {user.id, user.session_version},
         true <- Plug.Crypto.secure_compare(state, given),
         true <- OAuthFlow.consume(user.id, system, state) do
      {conn, {:ok, verifier}}
    else
      _ -> {conn, {:error, :invalid_state}}
    end
  end
end
