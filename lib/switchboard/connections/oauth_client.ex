defmodule Switchboard.Connections.OAuthClient do
  @moduledoc "Authorization and token endpoints for the configured upstream OAuth apps."

  alias Switchboard.Upstreams

  @providers %{
    "microsoft" => %{
      system: :microsoft,
      scope: "openid email offline_access User.Read Mail.Read",
      pkce?: true,
      revoke?: false
    },
    "outline" => %{system: :outline, scope: "read write", pkce?: true, revoke?: true},
    "argus" => %{system: :argus, scope: "errors:read errors:write", pkce?: true, revoke?: true},
    "rocketchat" => %{system: :rocketchat, scope: nil, pkce?: false, revoke?: false}
  }

  def supports?(system), do: Map.has_key?(@providers, system)

  def fetch(system) do
    with {:ok, provider} <- Map.fetch(@providers, system),
         config = Upstreams.config(provider.system),
         client_id when is_binary(client_id) and client_id != "" <- config[:oauth_client_id],
         secret when is_binary(secret) and secret != "" <- config[:oauth_client_secret],
         {:ok, base_url} <- authority(provider.system, config) do
      {:ok, Map.merge(provider, %{client_id: client_id, base_url: base_url})}
    else
      _ -> {:error, :not_configured}
    end
  end

  # Only a single tenant. Never use the common, organizations or consumers authorities.
  defp authority(:microsoft, config) do
    tenant = config[:tenant_id]

    if String.trim(config[:oauth_client_id]) != "" and
         String.trim(config[:oauth_client_secret]) != "" and
         is_binary(tenant) and Regex.match?(~r/\A[a-zA-Z0-9][a-zA-Z0-9.-]*\z/, tenant) and
         String.downcase(tenant) not in ~w(common organizations consumers) do
      {:ok, "https://login.microsoftonline.com/#{tenant}"}
    else
      :error
    end
  end

  defp authority(system, _config), do: {:ok, Upstreams.base_url(system)}

  def connect_path("microsoft") do
    if match?({:ok, _}, fetch("microsoft")), do: "/auth/microsoft"
  end

  def connect_path(system) do
    if match?({:ok, _}, fetch(system)), do: "/connections/#{system}/connect"
  end

  def callback_url("microsoft"), do: Switchboard.OAuth.issuer() <> "/auth/microsoft/callback"
  def callback_url(system), do: Switchboard.OAuth.issuer() <> "/connections/#{system}/callback"

  def authorize_url(provider, state, verifier, redirect_uri) do
    params = %{
      "client_id" => provider.client_id,
      "redirect_uri" => redirect_uri,
      "response_type" => "code",
      "state" => state
    }

    params = if provider.scope, do: Map.put(params, "scope", provider.scope), else: params
    params = if provider.pkce?, do: Map.merge(params, pkce_params(verifier)), else: params
    endpoint(provider, "authorize") <> "?" <> URI.encode_query(params)
  end

  @doc false
  def pkce_params(verifier) do
    %{
      "code_challenge" => :crypto.hash(:sha256, verifier) |> Base.url_encode64(padding: false),
      "code_challenge_method" => "S256"
    }
  end

  defp endpoint(%{system: :microsoft, base_url: url}, action),
    do: url <> "/oauth2/v2.0/" <> action

  defp endpoint(%{base_url: url}, action), do: url <> "/oauth/" <> action

  def valid_issuer?(%{system: :microsoft, base_url: url}, given),
    do: given in [nil, url <> "/v2.0"]

  def valid_issuer?(%{system: :argus, base_url: issuer}, given), do: given == issuer
  def valid_issuer?(%{base_url: issuer}, given), do: given in [nil, issuer]

  # Only the Connections context handles token endpoint results and passes access
  # to an API adapter. The browser flow carries a verifier and state, never a token.
  def exchange(provider, code, verifier, redirect_uri) do
    form = %{"grant_type" => "authorization_code", "code" => code, "redirect_uri" => redirect_uri}
    form = if provider.pkce?, do: Map.put(form, "code_verifier", verifier), else: form
    token(provider, form, nil)
  end

  def refresh(provider, refresh_token) do
    token(
      provider,
      %{"grant_type" => "refresh_token", "refresh_token" => refresh_token},
      refresh_token
    )
  end

  defp token(provider, form, previous_refresh) do
    form =
      if provider.system == :microsoft, do: Map.put(form, "scope", provider.scope), else: form

    with {:ok, %Req.Response{status: 200, body: %{"access_token" => access} = body}}
         when is_binary(access) and access != "" <-
           oauth_request(provider, "token", with_client(provider, form)),
         :ok <- bearer_type(body["token_type"]),
         {:ok, refresh} <- refresh_token(provider, body["refresh_token"], previous_refresh),
         {:ok, expires_at} <- expiry(provider, body["expires_in"]) do
      {:ok, %{"access_token" => access, "refresh_token" => refresh}, expires_at}
    else
      {:ok, _} -> {:error, :token_exchange_failed}
      {:error, _} = error -> error
    end
  end

  defp bearer_type(nil), do: :ok

  defp bearer_type(type) when is_binary(type) do
    if String.downcase(type) == "bearer", do: :ok, else: {:error, :invalid_token_response}
  end

  defp bearer_type(_), do: {:error, :invalid_token_response}

  defp refresh_token(_provider, token, _previous) when is_binary(token) and token != "",
    do: {:ok, token}

  defp refresh_token(%{system: :rocketchat}, nil, previous), do: {:ok, previous}
  defp refresh_token(_, _, _), do: {:error, :invalid_token_response}

  defp expiry(%{system: :rocketchat}, nil), do: {:ok, nil}
  defp expiry(_provider, seconds), do: expiry(seconds)

  defp expiry(seconds) when is_integer(seconds) and seconds in 1..31_536_000,
    do: {:ok, DateTime.add(DateTime.utc_now(:second), seconds)}

  defp expiry(seconds) when is_binary(seconds) do
    case Integer.parse(seconds) do
      {value, ""} -> expiry(value)
      _ -> {:error, :invalid_token_response}
    end
  end

  defp expiry(_), do: {:error, :invalid_token_response}

  def revoke(%{revoke?: false}, _secret), do: :unsupported

  def revoke(provider, %{"access_token" => access} = secret) do
    token = secret["refresh_token"] || access
    hint = if secret["refresh_token"], do: "refresh_token", else: "access_token"
    form = %{"token" => token, "token_type_hint" => hint}
    # Outline revokes by token. Argus also authenticates the client.
    form = if provider.system == :argus, do: with_client(provider, form), else: form

    case oauth_request(provider, "revoke", form) do
      {:ok, %Req.Response{status: status}} when status in 200..299 -> :ok
      _ -> {:error, :revocation_failed}
    end
  end

  defp with_client(provider, form) do
    Map.merge(form, %{
      "client_id" => provider.client_id,
      "client_secret" => Upstreams.config(provider.system)[:oauth_client_secret]
    })
  end

  defp oauth_request(provider, action, form) do
    case Upstreams.request(provider.system,
           method: :post,
           url: endpoint(provider, action),
           form: form,
           receive_timeout: 5_000,
           connect_options: [timeout: 3_000],
           max_body: 16_384
         ) do
      {:ok, _} = result -> result
      {:error, _} -> {:error, :provider_unavailable}
    end
  end
end
