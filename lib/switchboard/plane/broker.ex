defmodule Switchboard.Plane.Broker do
  @moduledoc """
  Client for an optional Plane token broker: a small internal service, deployed next to a
  self-hosted Plane, that creates and revokes personal Plane API tokens for a person (Plane's
  community edition has no OAuth provider). It lets people connect Plane with one button.

  The contract (README, "Plane token broker"): JSON over HTTP, `Authorization: Bearer <secret>`.

    * `POST /tokens` `{"email", "label", "expires_in_days"}` → `201 {"token", "id", "expires_at"}`
    * `DELETE /tokens/<id>` `{"email"}` → `200` (also when already revoked)
    * refusals → `4xx {"error": reason}`

  Configured with `PLANE_TOKEN_BROKER_URL` and `PLANE_TOKEN_BROKER_SECRET`; without both, Plane
  links only with a pasted personal token. Only `Switchboard.Connections` calls this module, and
  the token it returns goes straight into the encrypted connection.
  """
  alias Switchboard.Upstreams

  @label "Switchboard"
  @expires_in_days 180
  @refusals %{
    "user_not_found" => :plane_user_not_found,
    "user_inactive" => :plane_user_inactive,
    "user_is_bot" => :plane_user_is_bot,
    "not_workspace_member" => :not_workspace_member
  }

  @doc "Whether a broker URL and secret are configured."
  def configured?, do: match?({:ok, _, _}, config())

  @doc "Days a broker-made token lasts."
  def expires_in_days, do: @expires_in_days

  @doc """
  Creates a token for the Plane user with this email. Returns
  `{:ok, %{token:, id:, expires_at: DateTime}}` or `{:error, reason}`, where reason is one of
  `:plane_user_not_found`, `:plane_user_inactive`, `:plane_user_is_bot`, `:not_workspace_member`,
  `:broker_unavailable` (down, slow or misconfigured) or `:not_configured`.
  """
  def create(email) when is_binary(email) do
    body = %{"email" => email, "label" => @label, "expires_in_days" => @expires_in_days}

    case request(:post, "/tokens", body) do
      {:ok, %Req.Response{status: 201, body: %{"token" => token, "id" => id} = resp}}
      when is_binary(token) and token != "" and is_binary(id) and id != "" ->
        {:ok, %{token: token, id: id, expires_at: expires_at(resp["expires_at"])}}

      other ->
        failure(other)
    end
  end

  @doc """
  Revokes a token the broker made for this email. `:ok` also when it was already revoked or no
  longer exists; `{:error, :broker_unavailable | :not_configured}` otherwise.
  """
  def revoke(email, id) when is_binary(email) and is_binary(id) do
    case request(:delete, "/tokens/" <> URI.encode(id, &URI.char_unreserved?/1), %{
           "email" => email
         }) do
      {:ok, %Req.Response{status: 200}} -> :ok
      {:ok, %Req.Response{status: 404, body: %{"error" => "token_not_found"}}} -> :ok
      {:ok, %Req.Response{status: 404, body: %{"error" => "user_not_found"}}} -> :ok
      {:error, :not_configured} = error -> error
      _ -> {:error, :broker_unavailable}
    end
  end

  defp request(method, path, body) do
    with {:ok, url, secret} <- config() do
      Upstreams.request(
        :plane_broker,
        [
          method: method,
          url: path,
          json: body,
          auth: {:bearer, secret},
          receive_timeout: 5_000,
          connect_options: [timeout: 3_000],
          max_body: 16_384
        ],
        url
      )
    end
  end

  defp failure({:ok, %Req.Response{status: status, body: %{"error" => error}}})
       when status in 400..499 and is_map_key(@refusals, error),
       do: {:error, Map.fetch!(@refusals, error)}

  defp failure({:error, :not_configured} = error), do: error
  defp failure(_), do: {:error, :broker_unavailable}

  defp expires_at(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _offset} -> DateTime.truncate(at, :second)
      _ -> default_expiry()
    end
  end

  defp expires_at(_), do: default_expiry()

  defp default_expiry, do: DateTime.add(DateTime.utc_now(:second), @expires_in_days, :day)

  defp config do
    config = Upstreams.config(:plane_broker)

    with url when is_binary(url) and url != "" <- config[:url],
         secret when is_binary(secret) and secret != "" <- config[:secret] do
      {:ok, String.trim_trailing(url, "/"), secret}
    else
      _ -> {:error, :not_configured}
    end
  end
end
