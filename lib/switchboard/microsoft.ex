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

  @summary "id,subject,from,receivedDateTime,hasAttachments,webLink"
  @limit 25

  def search(credential, args) do
    text = String.trim(args["query"])
    sender = args["from"]
    since = args["after"]
    before = args["before"]
    folder = Map.get(args, "folder", "all")

    cond do
      not valid_id?(folder) ->
        {:error, :invalid_folder}

      byte_size(text) > 512 or String.match?(text, ~r/["\\()\x00-\x1f]/) ->
        {:error, :invalid_query}

      sender && not valid_sender?(sender) ->
        {:error, :invalid_sender}

      not valid_date?(since) or not valid_date?(before) or (since && before && since >= before) ->
        {:error, :invalid_dates}

      true ->
        path =
          if folder == "all",
            do: @me <> "/messages",
            else: @me <> "/mailFolders/#{folder}/messages"

        params = %{"$select" => @summary <> ",bodyPreview", "$top" => @limit}
        params = Map.merge(params, criteria(text, sender, since, before))

        case get(credential, path, params) do
          {:ok, %{"value" => messages}} when is_list(messages) ->
            {:ok, Enum.take(messages, @limit)}

          {:ok, _} ->
            {:error, :unexpected_response}

          error ->
            error
        end
    end
  end

  defp valid_id?(id), do: byte_size(id) in 1..1024 and String.match?(id, ~r/\A[A-Za-z0-9_+=-]+\z/)

  defp valid_sender?(sender),
    do: byte_size(sender) <= 320 and String.match?(sender, ~r/\A[\w.%+'-]+@[\w.-]+\z/u)

  defp valid_date?(nil), do: true
  defp valid_date?(date), do: byte_size(date) == 10 and match?({:ok, _}, Date.from_iso8601(date))

  # Graph does not combine $search with $filter or $orderby on messages.
  defp criteria("", sender, since, before) do
    filters =
      [
        since && "receivedDateTime ge #{since}T00:00:00Z",
        before && "receivedDateTime lt #{before}T00:00:00Z",
        sender && "from/emailAddress/address eq '#{String.replace(sender, "'", "''")}'"
      ]
      |> Enum.reject(&is_nil/1)

    # Graph requires the sort key first in the filter when both are present.
    order =
      if sender && !since && !before, do: %{}, else: %{"$orderby" => "receivedDateTime desc"}

    if filters == [], do: order, else: Map.put(order, "$filter", Enum.join(filters, " and "))
  end

  defp criteria(text, sender, since, before) do
    terms =
      [
        sender && "from:#{sender}",
        since && "received>=#{since}",
        before && "received<#{before}"
      ]
      |> Enum.reject(&is_nil/1)

    search = if terms == [], do: text, else: Enum.join(["(#{text})" | terms], " AND ")
    %{"$search" => ~s("#{search}")}
  end

  def read(credential, id) do
    if valid_id?(id) do
      params = %{
        "$select" =>
          @summary <> ",toRecipients,ccRecipients,sentDateTime,internetMessageHeaders,body",
        "$expand" => "attachments($select=name,size)"
      }

      get(credential, @me <> "/messages/#{id}", params, [
        {"prefer", ~s(outlook.body-content-type="text")}
      ])
    else
      {:error, :invalid_id}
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
