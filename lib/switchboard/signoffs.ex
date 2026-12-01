defmodule Switchboard.Signoffs do
  @moduledoc "Freezes Plane scope and requests a single signature on the configured template."
  use Gettext, backend: SwitchboardWeb.Gettext

  import Ecto.Query

  alias Switchboard.{Audit, Controls, DocuSeal, Plane, RateLimit, Repo, Scope, Upstreams}
  alias Switchboard.Signoffs.{Deliver, Requester, ScopeText, Signoff}
  alias Switchboard.Tools.RequestSignoff

  @request_action "signoff.requested"
  @max_detail_length 5_000

  def enabled?, do: DocuSeal.enabled?()

  def subscribe(user_id), do: Phoenix.PubSub.subscribe(Switchboard.PubSub, topic(user_id))
  defp topic(user_id), do: "signoffs:user:" <> user_id

  @doc false
  def broadcast_result({:ok, %Signoff{requested_by_id: id}} = result) when is_binary(id) do
    Phoenix.PubSub.broadcast(Switchboard.PubSub, topic(id), :signoffs_changed)
    result
  end

  def broadcast_result(result), do: result

  def preview(%Scope{} = scope, id) do
    with {:ok, _settings} <- DocuSeal.settings(),
         {:ok, preview, _cred, _item} <- load(scope, id) do
      {:ok, preview}
    end
  end

  @doc "Checks the web write controls and audits the confirmed form submission."
  def request_from_web(%Scope{} = scope, args, expected_hash) do
    result =
      with :ok <- web_policy(scope) do
        request(scope, args, expected_hash)
      end

    outcome = if match?({:ok, _, _}, result), do: "ok", else: "error"
    Audit.log_web(scope, @request_action, %{task_id: args["id"]}, outcome: outcome)
    result
  end

  @doc "Requests a signature or returns the pending version for the same scope."
  def request(%Scope{user: user} = scope, %{"id" => id} = args, expected_hash \\ nil) do
    with {:ok, settings} <- DocuSeal.settings(),
         {:ok, supplied_signer} <- supplied_signer(args, expected_hash),
         {:ok, preview, cred, item} <- load(scope, id),
         true <- expected_hash in [nil, preview.hash] || {:error, :scope_changed},
         {:ok, signer} <- select_signer(supplied_signer, args, preview.requester, expected_hash),
         {:ok, values} <- values(preview, args) do
      case pending(preview.id, preview.hash) do
        nil ->
          with {:ok, role} <- docuseal(DocuSeal.signer_role(settings)),
               {:ok, signoff, :new} <- reserve(user.id, signer, preview, item, settings) do
            result = send_request(signoff, settings, role, signer, values, cred, item)
            if match?({:ok, _, _}, result), do: broadcast_result({:ok, signoff})
            result
          end

        signoff ->
          {:ok, signoff, :pending}
      end
    end
  end

  def list_own(%Scope{user: %{id: user_id}}) do
    if enabled?() do
      from(s in Signoff,
        where: s.requested_by_id == ^user_id,
        order_by: [desc: s.inserted_at, desc: s.id],
        limit: 50
      )
      |> Repo.all()
    else
      []
    end
  end

  @doc "Whether a task status read needs a fresh copy of its scope."
  def tracked?(task_id) do
    enabled?() and Repo.exists?(from(s in Signoff, where: s.task_id == ^task_id))
  end

  @doc "Recent sign-off versions after the caller has read the task through Plane."
  def history(task_id, %{"id" => item_id}) when is_binary(item_id) do
    from(s in Signoff,
      where: s.task_id == ^task_id and (s.plane_item_id == ^item_id or is_nil(s.plane_item_id)),
      order_by: [desc: s.scope_version],
      limit: 20
    )
    |> Repo.all()
  end

  def history(_task_id, _item), do: []

  @doc "The requester, recorded sign-offs and current scope hash for a readable Plane item."
  def task_details(task_id, item) do
    %{
      requester: Requester.from_item(item),
      history: history(task_id, item),
      scope_hash: item |> ScopeText.canonical() |> ScopeText.hash()
    }
  end

  @doc "Whether a recorded signature covers the current scope."
  def scope_freshness(%Signoff{signed_at: nil}, _hash), do: :unsigned
  def scope_freshness(%Signoff{scope_hash: nil}, _hash), do: :unknown
  def scope_freshness(%Signoff{scope_hash: hash}, hash), do: :current
  def scope_freshness(%Signoff{}, _hash), do: :stale

  defp web_policy(scope) do
    cond do
      not Controls.tool_enabled?(RequestSignoff.name()) ->
        {:error, :disabled}

      Controls.read_only?() ->
        {:error, :read_only}

      not enabled?() ->
        {:error, :not_configured}

      true ->
        case RateLimit.take(
               {scope.user.id, RequestSignoff.name()},
               Controls.rate_limit(RequestSignoff)
             ) do
          :ok -> :ok
          {:error, _} -> {:error, :rate_limited}
        end
    end
  end

  def task_id(id) when is_binary(id) do
    id = id |> String.trim() |> String.upcase()
    if Plane.identifier?(id), do: {:ok, id}, else: {:error, :invalid_task}
  end

  def task_id(_), do: {:error, :invalid_task}

  defp load(scope, id) do
    with {:ok, id} <- task_id(id),
         {:ok, cred} <- plane(Upstreams.credential(scope, :plane)),
         {:ok, %{"id" => item_id, "project" => project, "name" => title} = item}
         when is_binary(item_id) and is_binary(project) and is_binary(title) <-
           plane(Plane.fresh_item(cred, id)) do
      text = ScopeText.canonical(item)
      {defaults, document_locale} = ScopeText.document_defaults(item)

      {:ok,
       %{
         id: id,
         title: title,
         url: Plane.browse_url(id),
         text: text,
         readable: ScopeText.readable(item),
         hash: ScopeText.hash(text),
         defaults: defaults,
         document_locale: document_locale,
         requester: Requester.from_item(item)
       }, cred, item}
    else
      {:ok, _} -> {:error, {:plane, :unexpected_response}}
      error -> error
    end
  end

  defp supplied_signer(%{"signer_email" => email} = args, _expected_hash),
    do: signer(email, args["signer_name"])

  defp supplied_signer(_args, nil), do: {:ok, nil}
  defp supplied_signer(_args, _expected_hash), do: {:error, :invalid_signer}

  defp select_signer(nil, args, {name, email}, _expected_hash) do
    with {:ok, signer} <- signer(email, Map.get(args, "signer_name", name)) do
      {:ok, Map.put(signer, :source, :task)}
    end
  end

  defp select_signer(nil, _args, nil, _expected_hash), do: {:error, :missing_requester}

  defp select_signer(nil, _args, :ambiguous, _expected_hash),
    do: {:error, :ambiguous_requester}

  defp select_signer(signer, _args, requester, expected_hash) do
    source =
      cond do
        Requester.differs?(requester, signer.email) -> :override
        is_tuple(requester) and not is_nil(expected_hash) -> :task
        true -> :explicit
      end

    {:ok, Map.put(signer, :source, source)}
  end

  defp signer(email, name) do
    email = trim(email)
    name = trim(name)

    if byte_size(email) <= 254 and email =~ ~r/^[^\s@<>]+@[^\s@<>]+\.[^\s@<>]+$/u and
         String.length(name) <= 200 and not String.contains?(name, ["\r", "\n"]) do
      {:ok, %{email: email, name: if(name != "", do: name)}}
    else
      {:error, :invalid_signer}
    end
  end

  defp values(preview, args) do
    overrides =
      args
      |> Map.take(~w(summary criteria out_of_scope risks))
      |> Map.new(fn {key, text} -> {key, trim(text)} end)

    if Enum.all?(overrides, fn {_key, text} -> String.length(text) <= @max_detail_length end) do
      {:ok,
       preview.defaults
       |> Map.merge(ScopeText.fit_fields(overrides, preview.document_locale))
       |> Map.merge(%{
         "task_id" => preview.id,
         "link" => preview.url,
         "hash" => preview.hash
       })}
    else
      {:error, :details_too_long}
    end
  end

  defp trim(value) when is_binary(value), do: String.trim(value)
  defp trim(_), do: ""

  defp pending(task_id, hash) do
    from(s in Signoff,
      where: s.task_id == ^task_id and s.scope_hash == ^hash and s.status == "sent",
      order_by: [desc: s.scope_version],
      limit: 1
    )
    |> Repo.one()
  end

  defp reserve(user_id, signer, preview, item, settings) do
    Repo.transact(fn ->
      lock_task(preview.id)

      case pending(preview.id, preview.hash) do
        nil ->
          version = next_version(preview.id)

          signoff =
            Repo.insert!(%Signoff{
              task_id: preview.id,
              task_project: task_project(preview.id),
              plane_project_id: item["project"],
              plane_item_id: item["id"],
              task_url: preview.url,
              requested_by_id: user_id,
              signer_email: signer.email,
              signer_name: signer.name,
              signer_source: signer.source,
              scope_version: version,
              document_version: version,
              scope_hash: preview.hash,
              scope_text: preview.text,
              expires_at: DateTime.add(DateTime.utc_now(), settings.expiry_days, :day)
            })

          {:ok, {signoff, :new}}

        signoff ->
          {:ok, {signoff, :pending}}
      end
    end)
    |> case do
      {:ok, {signoff, state}} -> {:ok, signoff, state}
      error -> error
    end
  end

  # Share the same transaction lock when allocating versions to manually created submissions.
  def lock_task(id),
    do: Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", ["signoff:" <> id])

  def next_version(id) do
    query = from(s in Signoff, where: s.task_id == ^id)
    (Repo.aggregate(query, :max, :scope_version) || 0) + 1
  end

  def task_project(id), do: id |> String.split("-", parts: 2) |> hd()

  def external_id(%Signoff{id: id}), do: "switchboard-signoff:" <> id

  # Reserve before sending email. A definite refusal releases the reservation. An uncertain
  # response keeps it so a retry can't email another copy; reconciliation looks up external_id.
  defp send_request(signoff, settings, role, signer, values, cred, item) do
    values = Map.put(values, "version", Integer.to_string(signoff.scope_version))

    case DocuSeal.create(settings, role, signer, values, external_id(signoff), signoff.expires_at) do
      {:ok, id} ->
        signoff = attach(signoff, id)
        result = request_comment(signoff, cred, item)
        {:ok, signoff, if(result == :ok, do: :sent, else: :comment_unconfirmed)}

      {:error, reason} ->
        if refused?(reason) do
          Repo.delete_all(
            from(s in Signoff, where: s.id == ^signoff.id and is_nil(s.submission_id))
          )

          docuseal({:error, reason})
        else
          {:ok, signoff, :send_unconfirmed}
        end
    end
  end

  defp refused?(reason)
       when reason in [
              :not_configured,
              :unauthorized,
              :forbidden,
              :not_found,
              :rate_limited,
              :busy,
              :circuit_open
            ],
       do: true

  defp refused?({:status, status}) when status in [400, 405, 415, 422], do: true
  defp refused?(_), do: false

  defp attach(signoff, submission_id) do
    {:ok, updated} =
      Repo.transact(fn ->
        current = Repo.one!(from(s in Signoff, where: s.id == ^signoff.id, lock: "FOR UPDATE"))

        updated =
          if is_nil(current.submission_id) do
            current |> Ecto.Changeset.change(submission_id: submission_id) |> Repo.update!()
          else
            current
          end

        Oban.insert!(Deliver.new_for(updated, "requested"))
        {:ok, updated}
      end)

    updated
  end

  def request_comment(%Signoff{} = signoff, cred, item) do
    deliver_once(signoff, "request_comment", fn ->
      with_comment_locale(fn ->
        who = Requester.format({signoff.signer_name, signoff.signer_email})

        message =
          gettext("Signature requested from %{who}%{source}, scope v%{version}, hash %{hash}.",
            who: who,
            source: signer_source(signoff.signer_source),
            version: signoff.scope_version,
            hash: signoff.scope_hash
          )

        Plane.comment(cred, item, message)
      end)
    end)
  end

  @doc false
  def with_comment_locale(fun) do
    backend = SwitchboardWeb.Gettext

    locale =
      Application.get_env(:switchboard, :signoff_comment_locale) ||
        backend.__gettext__(:default_locale)

    Gettext.with_locale(backend, locale, fun)
  end

  defp signer_source(:task), do: gettext(" (from the task's Solicitante line)")
  defp signer_source(:override), do: gettext(" (signer differs from the task's Solicitante)")
  defp signer_source(:explicit), do: gettext(" (explicitly supplied)")
  defp signer_source(nil), do: ""

  @doc false
  def deliver_once(%Signoff{id: id}, key, fun) do
    query = from(s in Signoff, where: s.id == ^id)

    {n, _} =
      from(s in query,
        where: fragment("coalesce(? ->> ?, 'retry') = 'retry'", s.deliveries, ^key)
      )
      |> set_delivery(key, "sending")

    if n == 1 do
      case fun.() do
        {:ok, _} ->
          set_delivery(query, key, "sent")
          :ok

        {:skip, reason} ->
          set_delivery(query, key, "skipped:#{reason}")
          :ok

        {:error, reason} when reason in [:unauthorized, :forbidden, :not_found] ->
          set_delivery(query, key, "skipped:#{reason}")
          {:error, reason}

        {:error, reason} when reason in [:rate_limited, :busy, :circuit_open] ->
          set_delivery(query, key, "retry")
          {:retry, reason}

        {:error, {:rate_limited, _} = reason} ->
          set_delivery(query, key, "retry")
          {:retry, reason}

        {:error, reason} ->
          set_delivery(query, key, "failed:#{delivery_reason(reason)}")
          {:error, reason}
      end
    else
      :ok
    end
  end

  defp set_delivery(query, key, value) do
    from(s in query,
      update: [
        set: [
          deliveries:
            fragment("? || jsonb_build_object(?::text, ?::text)", s.deliveries, ^key, ^value)
        ]
      ]
    )
    |> Repo.update_all([])
  end

  defp delivery_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp delivery_reason({:status, status}) when is_integer(status), do: "http_#{status}"
  defp delivery_reason({:rate_limited, _}), do: "rate_limited"
  defp delivery_reason(_), do: "unconfirmed"

  defp plane({:error, reason}), do: {:error, {:plane, reason}}
  defp plane(other), do: other

  defp docuseal({:error, reason}), do: {:error, {:docuseal, reason}}
  defp docuseal(other), do: other
end
