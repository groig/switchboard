defmodule Switchboard.Tools.RequestSignoff do
  @moduledoc "Requests a single signature on the frozen scope of a Plane work item."
  use Switchboard.Tools.Support

  alias Switchboard.Signoffs

  @impl true
  def name, do: "request_signoff"
  @impl true
  def title, do: "Request a signature on task scope"

  @impl true
  def description do
    "Emails one signer through DocuSeal and comments on the Plane item as you. By default, " <>
      "use task_status to find the signer on the task's Solicitante or Requester line. " <>
      "Show the user the exact task, signer and document details and get their explicit OK " <>
      "(confirm first). You can pass signer_email to choose a different signer or when the task " <>
      "has no clear requester. A different signer is flagged in the result and the Plane comment. " <>
      "The document links the task and includes the hash and version of its current title and " <>
      "description. Unspecified document details come from the task's summary and sections. " <>
      "Long PDF fields are shortened with a note to read the full task."
  end

  @impl true
  def input_schema do
    properties = %{
      "id" => "Plane work item identifier, e.g. PROJ-123.",
      "signer_email" => "Email of the sole signer. Defaults to the task's requester.",
      "signer_name" =>
        "Name of the signer. Defaults to the task requester's name when signer_email is omitted.",
      "summary" => "Optional document summary.",
      "criteria" => "Optional acceptance criteria.",
      "out_of_scope" => "Optional exclusions.",
      "risks" => "Optional risks."
    }

    %{
      "type" => "object",
      "properties" =>
        Map.new(properties, fn {key, description} ->
          {key, %{"type" => "string", "description" => description}}
        end),
      "required" => ["id"]
    }
  end

  @impl true
  def annotations, do: %{read_only: false, destructive: false, open_world: true}

  @impl true
  def connections, do: [:plane]

  @impl true
  def available?, do: Signoffs.enabled?()

  @impl true
  def aliases, do: task_aliases("id")

  @impl true
  def sensitive_args, do: ~w(signer_email signer_name summary criteria out_of_scope risks)

  @impl true
  def example do
    %{
      args: %{"id" => "PROJ-123"},
      output:
        "Requested a signature for PROJ-123, scope v1, SHA-256 " <>
          "`4d8e50a0eac657fa1fc04748d8e560262c6e7b4816bd4d1c448622a588a1612a`."
    }
  end

  @impl true
  def call(scope, args) do
    case Signoffs.request(scope, args) do
      {:ok, signoff, result} ->
        prefix =
          case result do
            :pending -> "A signature is already pending for"
            :send_unconfirmed -> "The signature request is awaiting DocuSeal confirmation for"
            _ -> "Requested a signature for"
          end

        text =
          "#{prefix} #{signoff.task_id}, scope v#{signoff.scope_version}, SHA-256 `#{signoff.scope_hash}`."

        notes =
          case result do
            :comment_unconfirmed ->
              ["The Plane request comment could not be confirmed."]

            :send_unconfirmed ->
              [
                "Switchboard will look for the submission before another request for this scope can be sent."
              ]

            _ ->
              []
          end

        notes =
          if signoff.signer_source == :override,
            do: ["The signer differs from the task's Solicitante." | notes],
            else: notes

        {:ok, with_notes(text, notes)}

      {:error, reason} ->
        {:error, message(reason)}
    end
  end

  defp message(:not_configured), do: "DocuSeal sign-offs are not configured on this server."
  defp message(:invalid_task), do: "id must look like PROJECT-123"

  defp message(:invalid_signer),
    do: "Enter a valid signer email and, optionally, a name up to 200 characters."

  defp message(:missing_requester),
    do:
      "The task has no requester. Add `Solicitante: Nombre <correo>` to the task or pass `signer_email`."

  defp message(:ambiguous_requester),
    do:
      "The task lists different requester emails. Use one `Solicitante: Nombre <correo>` line " <>
        "on the task or pass `signer_email`."

  defp message(:details_too_long),
    do: "Document details must be at most 5,000 characters per field."

  defp message({:docuseal, :invalid_template}),
    do:
      "DocuSeal's configured template must have one signer, a signature field and all mapped fields."

  defp message({:docuseal, reason}), do: problem(:docuseal, reason)
  defp message({:plane, reason}), do: problem(:plane, reason)
end
