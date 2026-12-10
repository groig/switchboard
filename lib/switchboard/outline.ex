defmodule Switchboard.Outline do
  @moduledoc "Client for Outline's API (1.x), with the caller's own API key. Writes: drafts, updates, publishing."

  alias Switchboard.Upstreams

  defp post(credential, method, body) do
    Upstreams.request_as(:outline, credential,
      method: :post,
      url: "/api/" <> method,
      json: body
    )
    |> Upstreams.body()
  end

  @doc "Full-text search: `[%{title, url, url_id, context, updated_at}]`."
  def search(cred, query, opts \\ []) do
    body = %{
      query: query,
      limit: Keyword.get(opts, :limit, 10),
      offset: Keyword.get(opts, :offset, 0)
    }

    with {:ok, %{"data" => data}} <- post(cred, "documents.search", body) do
      {:ok,
       Enum.map(data, fn hit ->
         doc = hit["document"] || %{}

         %{
           "title" => doc["title"],
           "url" => absolute(doc["url"]),
           "url_id" => doc["urlId"],
           "context" => hit["context"],
           "updated_at" => doc["updatedAt"]
         }
       end)}
    end
  end

  @doc "A document by UUID or urlId: `%{title, url, text, updated_at}` (text is Markdown)."
  def info(cred, id) do
    with {:ok, params} <- document_params(id),
         {:ok, %{"data" => doc}} <- post(cred, "documents.info", params) do
      {:ok,
       %{
         "id" => doc["id"],
         "title" => doc["title"],
         "url" => absolute(doc["url"]),
         "text" => doc["text"] || "",
         "updated_at" => doc["updatedAt"],
         "revision" => doc["revision"],
         "published_at" => doc["publishedAt"],
         "created_by_id" => get_in(doc, ["createdBy", "id"])
       }}
    end
  end

  @doc """
  Creates a **draft** in the person's account (`publish: false`). Refuses to report success if
  Outline says the document was published anyway.
  """
  def create_draft(cred, title, text, collection_id \\ nil) do
    body =
      %{title: title, text: text, publish: false}
      |> then(&if(collection_id, do: Map.put(&1, :collectionId, collection_id), else: &1))

    case post(cred, "documents.create", body) do
      {:ok, %{"data" => %{"publishedAt" => published}}} when not is_nil(published) ->
        {:error, :published}

      {:ok, %{"data" => doc}} ->
        {:ok, %{"title" => doc["title"], "url" => absolute(doc["url"]), "url_id" => doc["urlId"]}}

      {:ok, _} ->
        {:error, :unexpected_response}

      error ->
        error
    end
  end

  @doc """
  Updates a document with `documents.update`. `params` may carry `text`, `title`,
  `editMode`, `lastRevision` (Outline rejects the update atomically when it isn't the document's
  current revision), `publish` and `collectionId`; only what is passed changes (publish state and title stay as
  they are otherwise). Returns `{:ok, %{title, url, updated_at, published_at}}`.
  """
  def update(cred, id, params) do
    with {:ok, %{"data" => doc}} <- post(cred, "documents.update", Map.put(params, :id, id)) do
      {:ok,
       %{
         "title" => doc["title"],
         "url" => absolute(doc["url"]),
         "updated_at" => doc["updatedAt"],
         "published_at" => doc["publishedAt"]
       }}
    else
      {:ok, _} -> {:error, :unexpected_response}
      error -> error
    end
  end

  @doc "The key's user id (`auth.info`), or `nil` when Outline doesn't say."
  def user_id(cred) do
    case post(cred, "auth.info", %{}) do
      {:ok, %{"data" => %{"user" => %{"id" => id}}}} -> id
      _ -> nil
    end
  end

  @doc "A document's link without fetching it (`/doc/<urlId>` redirects in Outline)."
  def doc_url(id), do: Upstreams.base_url(:outline) <> "/doc/" <> id

  @doc "Extracts a document id (urlId) from an Outline URL, or returns the input."
  def document_id(input) do
    case Regex.run(~r"/doc/(?:[^/?#]*-)?([A-Za-z0-9]{10})(?:[/?#]|$)", input) do
      [_, id] -> id
      _ -> String.trim(input)
    end
  end

  defp document_params(input) do
    uri = URI.parse(input)
    base = URI.parse(Upstreams.base_url(:outline))

    cond do
      is_nil(uri.host) && is_nil(uri.scheme) && !String.contains?(input, "/") ->
        {:ok, %{id: input}}

      {uri.scheme, uri.host, uri.port} != {base.scheme, base.host, base.port} ->
        {:error, :invalid_document_url}

      true ->
        case String.split(uri.path || "", "/", trim: true) do
          ["s", share] -> {:ok, %{shareId: share}}
          ["doc", _slug] -> {:ok, %{id: document_id(uri.path)}}
          ["s", share, "doc", slug] -> {:ok, %{shareId: share, id: document_id("/doc/" <> slug)}}
          _ -> {:error, :invalid_document_url}
        end
    end
  end

  defp absolute(nil), do: nil
  defp absolute("/" <> _ = path), do: Upstreams.base_url(:outline) <> path
  defp absolute(url), do: url
end
