defmodule Switchboard.Tools.DocsPublish do
  @moduledoc "Publishes a draft Outline document the person owns."
  use Switchboard.Tools.Support

  alias Switchboard.Outline

  @impl true
  def name, do: "docs_publish"
  @impl true
  def title, do: "Publish a wiki draft"
  @impl true
  def description,
    do:
      "Publishes a draft Outline document that you own, optionally into `collection_id`. " <>
        "Publishing makes the document visible to everyone with access to that collection. " <>
        "A document that is already published is refused. This writes to Outline: before " <>
        "calling it, show the user the draft (title, link) and the collection, and get their " <>
        "explicit OK (confirm first). Returns the published link."

  @impl true
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{
        "id" => %{"type" => "string", "description" => "The draft's URL or id."},
        "collection_id" => %{
          "type" => "string",
          "description" => "Collection UUID to publish into (needed when the draft has none)."
        }
      },
      "required" => ["id"]
    }
  end

  @impl true
  def annotations,
    do: %{read_only: false, destructive: false, idempotent: true, open_world: true}

  @impl true
  def connections, do: [:outline]

  @impl true
  def aliases, do: %{"url" => "id", "document_id" => "id", "doc" => "id"}

  @impl true
  def example do
    %{
      args: %{"id" => "https://docs.example.com/doc/qa-handoff-demo-12-a1B2c3D4e5"},
      output:
        "Published **QA handoff: DEMO-12**; everyone with access to its collection can see it now: https://docs.example.com/doc/qa-handoff-demo-12-a1B2c3D4e5"
    }
  end

  @impl true
  def call(scope, %{"id" => input} = args) do
    id = Outline.document_id(input)
    collection = args["collection_id"]

    with true <-
           id =~ ~r/^[A-Za-z0-9-]{10,36}$/ || {:error, "id must be an Outline document URL or id"},
         :ok <- valid_collection(collection),
         {:ok, cred} <- cred(scope, :outline),
         {:ok, doc} <- Outline.info(cred, id) |> outline_error(),
         :ok <- not_published(doc),
         :ok <- owned(cred, doc) do
      params =
        %{publish: true}
        |> then(&if(collection, do: Map.put(&1, :collectionId, collection), else: &1))

      case Outline.update(cred, doc["id"] || id, params) do
        {:ok, %{"published_at" => nil}} ->
          {:error, "Outline did not publish the document. Check it in Outline: #{doc["url"]}"}

        {:ok, updated} ->
          {:ok,
           "Published **#{cell(updated["title"] || doc["title"], 100)}**; everyone with access " <>
             "to its collection can see it now: #{updated["url"] || doc["url"]}"}

        {:error, reason} ->
          {:error, problem(:outline, reason)}
      end
    end
  end

  defp valid_collection(nil), do: :ok

  defp valid_collection(id) when is_binary(id),
    do: if(id =~ ~r/^[0-9a-f-]{36}$/, do: :ok, else: {:error, "collection_id must be a UUID"})

  defp valid_collection(_), do: {:error, "collection_id must be a UUID"}

  defp not_published(%{"published_at" => nil}), do: :ok

  defp not_published(doc),
    do:
      {:error, "#{cell(doc["title"], 100)} is already published; nothing changed: #{doc["url"]}"}

  # Outline enforces permissions too; this only catches a draft that someone else started.
  defp owned(cred, %{"created_by_id" => owner}) when is_binary(owner) do
    case Outline.user_id(cred) do
      me when is_binary(me) and me != owner ->
        {:error, "That draft belongs to someone else; you can only publish your own drafts."}

      _ ->
        :ok
    end
  end

  defp owned(_cred, _doc), do: :ok

  defp outline_error({:error, :invalid_document_url}),
    do: {:error, "That isn't a document link on this Outline."}

  defp outline_error({:error, reason}), do: {:error, problem(:outline, reason)}
  defp outline_error(ok), do: ok
end
