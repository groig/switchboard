defmodule Switchboard.DocuSeal do
  @moduledoc "The deployment-managed DocuSeal API for the single-template sign-off pilot."
  @behaviour Switchboard.Upstream

  alias Switchboard.{Connections, Upstreams}

  @prefill_keys ~w(task_id title summary criteria out_of_scope risks link hash version)
  @field_keys @prefill_keys ++ ~w(decision decision_comment)
  @labels %{
    "signed" => "Signed by requester",
    "changes_requested" => "Changes requested",
    "rejected" => "Signature rejected",
    "expired" => "Signature not answered"
  }

  @impl true
  def system, do: "docuseal"
  @impl true
  def label, do: "DocuSeal"
  @impl true
  def key_url, do: nil
  @impl true
  def permissions, do: ""
  @impl true
  def fields, do: []
  @impl true
  def whoami(_), do: {:error, :not_linkable}
  @impl true
  def enabled?, do: match?({:ok, _}, settings())

  def settings do
    config = Application.get_env(:switchboard, __MODULE__, [])

    with true <- base_url?(Upstreams.config(:docuseal)[:url]),
         {:ok, _key} <- Connections.docuseal_credential(),
         true <- Connections.docuseal_webhook_configured?(),
         header when is_binary(header) <- config[:webhook_header],
         true <- header =~ ~r/\A[A-Za-z0-9][A-Za-z0-9-]*\z/,
         {:ok, template_id} <- positive_id(config[:template_id]),
         {:ok, field_map} <- field_map(config[:field_map]),
         {:ok, expiry_days} <- positive_id(expiry_days(config[:expiry_days])) do
      overrides = config[:labels] || %{}

      labels =
        Map.new(@labels, fn {status, default} ->
          {status, nonempty(overrides[status]) || default}
        end)

      {:ok,
       %{
         template_id: template_id,
         webhook_header: String.downcase(header),
         field_map: field_map,
         expiry_days: expiry_days,
         labels: labels
       }}
    else
      _ -> {:error, :not_configured}
    end
  end

  @doc "Checks the configured template and returns its sole signer role."
  def signer_role(settings) do
    case request(url: "/api/templates/#{settings.template_id}") do
      {:ok,
       %{"id" => id, "submitters" => [%{"uuid" => role_id, "name" => role}], "fields" => fields} =
           template}
      when id == settings.template_id and is_binary(role_id) and is_list(fields) ->
        own_fields =
          for %{"submitter_uuid" => ^role_id} = field <- fields, do: field

        prefill? =
          Enum.all?(@prefill_keys, fn key ->
            Enum.any?(
              own_fields,
              &(&1["name"] == settings.field_map[key] and &1["type"] == "text" and
                  match?([_ | _], &1["areas"]))
            )
          end)

        signature? =
          Enum.any?(own_fields, &(&1["type"] == "signature" and match?([_ | _], &1["areas"])))

        if is_nil(template["archived_at"]) and not is_nil(nonempty(role)) and prefill? and
             signature? and
             Enum.all?(~w(decision decision_comment), fn key ->
               Enum.any?(own_fields, &(&1["name"] == settings.field_map[key]))
             end) do
          {:ok, role}
        else
          {:error, :invalid_template}
        end

      {:ok, _} ->
        {:error, :invalid_template}

      error ->
        error
    end
  end

  def create(settings, role, signer, values, external_id, expires_at) do
    fields =
      Enum.map(@prefill_keys, fn key ->
        %{
          name: Map.fetch!(settings.field_map, key),
          default_value: Map.fetch!(values, key),
          readonly: true
        }
      end)

    submitter =
      %{
        email: signer.email,
        role: role,
        external_id: external_id,
        fields: fields
      }
      |> then(fn submitter ->
        if signer.name, do: Map.put(submitter, :name, signer.name), else: submitter
      end)

    case request(
           method: :post,
           url: "/api/submissions",
           json: %{
             template_id: settings.template_id,
             expire_at: DateTime.to_iso8601(expires_at),
             send_email: true,
             submitters: [submitter]
           }
         ) do
      {:ok, [%{"submission_id" => id}]} -> positive_id(id)
      {:ok, _} -> {:error, :unexpected_response}
      error -> error
    end
  end

  def submission(id) when is_integer(id) and id > 0 do
    case request(url: "/api/submissions/#{id}") do
      {:ok, %{"id" => ^id} = submission} -> {:ok, submission}
      {:ok, _} -> {:error, :unexpected_response}
      error -> error
    end
  end

  @doc "Recovers the submission id if a create request lost its response."
  def find_submission(settings, external_id) do
    case request(
           url: "/api/submitters",
           params: [external_id: external_id, template_id: settings.template_id]
         ) do
      {:ok, %{"data" => [%{"external_id" => ^external_id, "submission_id" => id}]}} ->
        positive_id(id)

      {:ok, %{"data" => []}} ->
        {:error, :not_found}

      {:ok, _} ->
        {:error, :unexpected_response}

      error ->
        error
    end
  end

  def positive_id(id) when is_integer(id) and id > 0 and id <= 9_223_372_036_854_775_807,
    do: {:ok, id}

  def positive_id(id) when is_binary(id) do
    case Integer.parse(id) do
      {number, ""} -> positive_id(number)
      _ -> {:error, :unexpected_response}
    end
  end

  def positive_id(_), do: {:error, :unexpected_response}

  defp request(opts) do
    with {:ok, key} <- Connections.docuseal_credential() do
      :docuseal
      |> Upstreams.request(Keyword.put(opts, :headers, [{"x-auth-token", key}]))
      |> Upstreams.body()
      |> safe_result()
    end
  end

  # HTTP errors may contain private form values. Keep only the status or a known error atom.
  defp safe_result({:error, {:transport, _}}), do: {:error, :unreachable}
  defp safe_result(result), do: result

  defp base_url?(url) when is_binary(url) do
    match?(
      %URI{scheme: scheme, host: host, userinfo: nil, query: nil, fragment: nil}
      when scheme in ["http", "https"] and is_binary(host) and host != "",
      URI.parse(url)
    )
  end

  defp base_url?(_), do: false

  defp field_map(json) when is_binary(json) do
    with {:ok, map} <- Jason.decode(json), do: field_map(map)
  end

  defp field_map(map) when is_map(map) do
    fields =
      %{"decision" => "Decision", "decision_comment" => "Decision comment"}
      |> Map.merge(Map.take(map, @field_keys))

    values = Map.values(fields)

    if map_size(fields) == length(@field_keys) and Enum.all?(values, &nonempty/1) and
         length(Enum.uniq(values)) == length(@field_keys) do
      {:ok, fields}
    else
      {:error, :not_configured}
    end
  end

  defp field_map(_), do: {:error, :not_configured}

  defp expiry_days(value) when value in [nil, ""], do: 14
  defp expiry_days(value), do: value

  defp nonempty(value) when is_binary(value), do: value |> String.trim() |> reject_empty()
  defp nonempty(_), do: nil

  defp reject_empty(""), do: nil
  defp reject_empty(value), do: value
end
