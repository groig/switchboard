defmodule Switchboard.Microsoft do
  @moduledoc """
  Read-only Microsoft Graph client for the signed-in person's own profile and mailbox.
  Only the throttle deadline is cached, keyed by grant. Never follow links from a response.
  """

  alias Switchboard.{Cache, Upstreams}
  alias Switchboard.Connections.OAuthCredential

  @me "/v1.0/me"

  @doc false
  def allowed_request?(opts) do
    Keyword.get(opts, :method, :get) == :get and
      Regex.match?(
        ~r{\A/v1\.0/me(?:/(?:mailFolders/[A-Za-z0-9_+=-]+/)?messages(?:/[A-Za-z0-9_+=-]+)?)?\z},
        opts[:url] || ""
      )
  end

  def identity(credential) do
    with {:ok, profile} <-
           get(credential, @me, %{"$select" => "id,mail,userPrincipalName,displayName"}) do
      case profile["mail"] || profile["userPrincipalName"] do
        email when is_binary(email) and email != "" ->
          {:ok, %{"user_id" => profile["id"], "email" => email, "name" => profile["displayName"]}}

        _ ->
          {:error, :unexpected_response}
      end
    end
  end

  defp get(credential, path, params, headers \\ []) do
    key =
      case credential do
        %OAuthCredential{grant_id: id} -> {:microsoft_retry, id}
        _ -> nil
      end

    case key && Cache.peek(key) do
      {:ok, until} ->
        {:error, {:rate_limited, max(1, until - System.monotonic_time(:second))}}

      _ ->
        Upstreams.request_as(:microsoft, credential, url: path, params: params, headers: headers)
        |> response(key)
    end
  end

  defp response({:ok, %Req.Response{status: 429} = resp}, key) do
    seconds =
      with [value | _] <- Req.Response.get_header(resp, "retry-after"),
           {seconds, ""} when seconds > 0 <- Integer.parse(value) do
        seconds
      else
        _ -> 60
      end

    if key, do: Cache.put(key, System.monotonic_time(:second) + seconds, seconds * 1000)
    {:error, {:rate_limited, seconds}}
  end

  defp response(result, _) do
    case Upstreams.body(result) do
      {:ok, body} when is_map(body) -> {:ok, body}
      {:ok, _} -> {:error, :unexpected_response}
      error -> error
    end
  end
end
