defmodule SwitchboardWeb.DocusealHookTest do
  import Phoenix.LiveViewTest

  use SwitchboardWeb.ConnCase, async: false
  use Oban.Testing, repo: Switchboard.Repo

  import Ecto.Query
  import ExUnit.CaptureIO
  import Switchboard.OAuthFixtures
  import Switchboard.UpstreamStubs

  alias Switchboard.{DocuSeal, Repo, Scope, Signoffs, Tools}
  alias Switchboard.Connections.Connection
  alias Switchboard.Signoffs.{Deliver, Reconcile, Refresh, Signoff}

  @args %{"id" => "PROJ-123", "signer_email" => "requester@example.com"}
  @secret "docuseal-hook-secret"
  @plane_comment "/api/v1/workspaces/acme/projects/p-proj/work-items/i-123/comments/"
  @plane_item "/api/v1/workspaces/acme/projects/p-proj/work-items/i-123/"
  @plane_labels "/api/v1/workspaces/acme/projects/p-proj/labels/"
  @plane_lookup "/api/v1/workspaces/acme/work-items/PROJ-123/"

  setup do
    user = user_fixture() |> link_all()

    Repo.insert!(%Connection{
      user_id: user.id,
      system: "rocketchat",
      secret: %{"token" => "requester-chat-key", "user_id" => "requester-chat-id"},
      status: "ok",
      identity: %{"username" => "request-owner"},
      identity_matches: true
    })

    stub()
    %{scope: Scope.for_user(user)}
  end

  test "rejects missing, wrong, and repeated secret headers before parsing", %{conn: conn} do
    assert response(hook(conn, "{invalid json", nil), 401)
    assert response(hook(conn, "{invalid json", "wrong"), 401)

    duplicate = %{
      conn
      | req_headers: [
          {"x-signoff-secret", @secret},
          {"x-signoff-secret", @secret} | conn.req_headers
        ]
    }

    assert response(hook(duplicate, "{invalid json", nil), 401)
    assert response(hook(conn, "{invalid json"), 400)
    refute_enqueued(worker: Refresh)
  end

  test "the unconfigured endpoint and sweep do no work", %{conn: conn, scope: scope} do
    _signoff = request(scope)
    config = Application.fetch_env!(:switchboard, DocuSeal)
    Application.delete_env(:switchboard, DocuSeal)
    on_exit(fn -> Application.put_env(:switchboard, DocuSeal, config) end)

    assert response(hook(conn, event("submission.completed", 801)), 503)
    assert :ok = perform_job(Reconcile, %{})
    refute_enqueued(worker: Refresh)
  end

  test "completed before form, a repeated event and a stale API response don't duplicate effects",
       %{
         conn: conn,
         scope: scope
       } do
    assert load_comment_locale("es") == ""
    user = scope.user |> Ecto.Changeset.change(locale: "en") |> Repo.update!()
    scope = %{scope | user: user}

    assert {:ok, signoff, :sent} = Signoffs.request(scope, @args)
    assert_received {:upstream_write, "sign.example.test", "POST", "/api/submissions", _, _}

    assert_received {:upstream_write, "plane.test", "POST", @plane_comment, _,
                     %{"comment_html" => request_html}}

    assert request_html =~ "Se solicitó la firma a requester@example.com"

    test = self()

    stub(%{
      "sign.example.test" => fn conn ->
        assert conn.request_path == "/api/submissions/801"
        send(test, :refetched)
        Req.Test.json(conn, docuseal_submission(signoff.scope_hash, "Approved"))
      end
    })

    {:ok, view, _} = live(log_in_user(build_conn(), user), ~p"/signoffs")
    render_async(view)
    assert has_element?(view, "#signoffs-#{signoff.id}", "Pending")

    payload = event("submission.completed", 801, "completed-event")
    assert response(hook(conn, payload), 202)
    assert response(hook(conn, payload), 202)

    for job <- all_enqueued(worker: Refresh) do
      assert {:ok, %Signoff{status: "signed"}} = perform_job(Refresh, job.args)
      assert_received :refetched
    end

    render_async(view)
    assert has_element?(view, "#signoffs-#{signoff.id}", "Approved")

    assert_enqueued(worker: Deliver, args: %{signoff_id: signoff.id, event: "signed"})
    assert :ok = perform_job(Deliver, %{signoff_id: signoff.id, event: "signed"})
    assert :ok = perform_job(Deliver, %{signoff_id: signoff.id, event: "signed"})

    assert_received {:upstream_write, "plane.test", "POST", @plane_comment, credentials,
                     %{"comment_html" => html}}

    assert credentials["x-api-key"] == "plane-key-#{scope.user.id}"
    assert html =~ "Se registró la firma del alcance v1 con la decisión «Aprobado»."
    assert html =~ "Review complete."
    assert html =~ ~s(href="https://sign.example.com/file/signed.pdf">PDF firmado</a>)
    assert html =~ ~s(href="https://sign.example.com/file/audit.pdf">Registro de auditoría</a>)

    assert_received {:upstream_write, "plane.test", "PATCH", @plane_item, ^credentials,
                     %{"labels" => ["existing-label", "signed-label"]}}

    assert_received {:upstream_write, "chat.test", "POST", "/api/v1/im.create",
                     %{"x-auth-token" => "bot-token", "x-user-id" => "bot-id"},
                     %{"username" => "request-owner"}}

    assert_received {:upstream_write, "chat.test", "POST", "/api/v1/chat.postMessage",
                     %{"x-auth-token" => "bot-token", "x-user-id" => "bot-id"},
                     %{"roomId" => "dm-request-owner", "text" => message}}

    assert message =~ "The requester approved the scope."
    assert message =~ "Automatic notice from Switchboard."
    assert Repo.get!(Signoff, signoff.id).deliveries["signed_dm"] == "sent"
    refute_received {:upstream_write, _, _, _, _, _}

    stub(%{
      "sign.example.test" => fn conn ->
        assert conn.request_path == "/api/submissions/801"

        Req.Test.json(
          conn,
          docuseal_submission(signoff.scope_hash, nil, %{"status" => "pending"})
        )
      end
    })

    form = event("form.completed", 801, "form-event")
    assert response(hook(conn, form), 202)
    [job] = all_enqueued(worker: Refresh, args: %{event_id: "form-event"})

    assert {:ok, %Signoff{status: "signed", last_webhook_event_id: "form-event"}} =
             perform_job(Refresh, job.args)

    assert Repo.get!(Signoff, signoff.id).decision == "Approved"
    assert length(all_enqueued(worker: Deliver, args: %{event: "signed"})) == 1
  end

  for {value, warning} <- [
        {nil, ""},
        {"unknown",
         "warning: Unknown SIGNOFF_COMMENT_LOCALE \"unknown\". Using the default Gettext locale."}
      ] do
    test "uses the default comment locale when SIGNOFF_COMMENT_LOCALE is #{inspect(value)}",
         %{scope: scope} do
      assert String.trim(load_comment_locale(unquote(value))) == unquote(warning)

      Gettext.with_locale(SwitchboardWeb.Gettext, "es", fn ->
        assert {:ok, signoff, :sent} = Signoffs.request(scope, @args)

        assert_received {:upstream_write, "plane.test", "POST", @plane_comment, _,
                         %{"comment_html" => request_html}}

        assert request_html =~ "Signature requested from requester@example.com"

        stub_submission(docuseal_submission(signoff.scope_hash, "Approved"))
        assert {:ok, %Signoff{status: "signed"}} = perform_job(Refresh, %{signoff_id: signoff.id})
        assert :ok = perform_job(Deliver, %{signoff_id: signoff.id, event: "signed"})

        assert_received {:upstream_write, "plane.test", "POST", @plane_comment, _,
                         %{"comment_html" => outcome_html}}

        assert outcome_html =~ "Sign-off for scope v1 was recorded as Approved."

        assert_received {:upstream_write, "chat.test", "POST", "/api/v1/chat.postMessage", _,
                         %{"text" => message}}

        assert message =~ "aprobó el alcance"
        assert message =~ "Aviso automático de Switchboard."
      end)
    end
  end

  for {decision, canonical, status, label} <- [
        {"Approved with changes", "Approved with changes", "changes_requested", "changes-label"},
        {"Changes requested", "Changes requested", "changes_requested", "changes-label"},
        {"Rejected", "Rejected", "rejected", "rejected-label"},
        {"Aprobado", "Approved", "signed", "signed-label"},
        {"Aprobado con cambios", "Approved with changes", "changes_requested", "changes-label"},
        {"Cambios solicitados", "Changes requested", "changes_requested", "changes-label"},
        {"Rechazado", "Rejected", "rejected", "rejected-label"},
        {" \tAPROBÁDO CON CA\u0301MBIOS\n", "Approved with changes", "changes_requested",
         "changes-label"}
      ] do
    test "a completed #{inspect(decision)} records the canonical decision and applies its label",
         %{
           conn: conn,
           scope: scope
         } do
      signoff = request(scope)
      stub_submission(docuseal_submission(signoff.scope_hash, unquote(decision)))

      assert response(hook(conn, event("form.completed", 801)), 202)
      [job] = all_enqueued(worker: Refresh)
      assert {:ok, updated} = perform_job(Refresh, job.args)
      assert updated.status == unquote(status)
      assert updated.decision == unquote(canonical)
      assert updated.signed_at
      assert :ok = perform_job(Deliver, %{signoff_id: signoff.id, event: updated.status})

      assert_received {:upstream_write, "plane.test", "POST", @plane_comment, _,
                       %{"comment_html" => comment}}

      assert comment =~ "Sign-off for scope v1 was recorded as #{unquote(canonical)}."

      assert_received {:upstream_write, "plane.test", "PATCH", @plane_item, _,
                       %{"labels" => ["existing-label", unquote(label)]}}
    end
  end

  test "a missing configured label is skipped and shown in task status", %{scope: scope} do
    signoff = request(scope)
    config = Application.fetch_env!(:switchboard, DocuSeal)
    label = "Example outcome"

    Application.put_env(
      :switchboard,
      DocuSeal,
      Keyword.put(config, :labels, %{"signed" => label})
    )

    on_exit(fn -> Application.put_env(:switchboard, DocuSeal, config) end)

    stub(%{
      "sign.example.test" => fn conn ->
        Req.Test.json(conn, docuseal_submission(signoff.scope_hash, "Approved"))
      end,
      "plane.test" => fn
        %{method: "GET", request_path: @plane_labels} = conn ->
          Req.Test.json(conn, %{"results" => []})

        %{method: "GET", request_path: @plane_lookup} = conn ->
          Req.Test.json(conn, signoff_item())

        %{method: "POST", request_path: @plane_comment} = conn ->
          Req.Test.json(conn, %{"id" => "c-signoff"})
      end
    })

    assert {:ok, %Signoff{status: "signed"}} = perform_job(Refresh, %{signoff_id: signoff.id})
    assert :ok = perform_job(Deliver, %{signoff_id: signoff.id, event: "signed"})

    assert Repo.get!(Signoff, signoff.id).deliveries["signed_label"] ==
             "skipped:label_unavailable"

    refute_received {:upstream_write, "plane.test", "POST", @plane_labels, _, _}
    refute_received {:upstream_write, "plane.test", "PATCH", @plane_item, _, _}

    assert {:ok, status} = Tools.run(scope, "task_status", %{"id" => "PROJ-123"})
    assert status =~ "Outcome label «#{label}» was unavailable in project PROJ."
    assert status =~ "Create it in Plane to enable labelling for future outcomes."
  end

  test "a sign-off notice refuses a bot self-DM fallback", %{scope: scope} do
    signoff = request(scope)

    stub_submission(docuseal_submission(signoff.scope_hash, "Approved"), %{
      {"chat.test", "/api/v1/im.create"} => fn conn ->
        Req.Test.json(conn, %{room: %{_id: "dm-demo-bot", t: "d", usernames: ["demo-bot"]}})
      end
    })

    assert {:ok, %Signoff{status: "signed"}} = perform_job(Refresh, %{signoff_id: signoff.id})
    assert :ok = perform_job(Deliver, %{signoff_id: signoff.id, event: "signed"})
    assert Repo.get!(Signoff, signoff.id).deliveries["signed_dm"] == "failed:unverified_dm"

    assert_received {:upstream_write, "chat.test", "POST", "/api/v1/im.create", _,
                     %{"username" => "request-owner"}}

    refute_received {:upstream_write, "chat.test", "POST", "/api/v1/chat.postMessage", _, _}
  end

  test "an uncertain bot post is recorded and never repeated", %{scope: scope} do
    signoff = request(scope)

    stub_submission(docuseal_submission(signoff.scope_hash, "Approved"), %{
      {"chat.test", "/api/v1/chat.postMessage"} => &Req.Test.transport_error(&1, :timeout)
    })

    assert {:ok, %Signoff{status: "signed"}} = perform_job(Refresh, %{signoff_id: signoff.id})
    assert :ok = perform_job(Deliver, %{signoff_id: signoff.id, event: "signed"})
    assert :ok = perform_job(Deliver, %{signoff_id: signoff.id, event: "signed"})
    assert Repo.get!(Signoff, signoff.id).deliveries["signed_dm"] == "failed:unconfirmed"
    assert_received {:upstream_write, "chat.test", "POST", "/api/v1/im.create", _, _}
    assert_received {:upstream_write, "chat.test", "POST", "/api/v1/chat.postMessage", _, _}
    refute_received {:upstream_write, "chat.test", _, _, _, _}
  end

  test "an unknown completed decision leaves the request pending without a resolution notice", %{
    conn: conn,
    scope: scope
  } do
    signoff = request(scope)
    notices = all_enqueued(worker: Deliver)
    stub_submission(docuseal_submission(signoff.scope_hash, "Pendiente"))

    assert response(hook(conn, event("form.completed", 801)), 202)
    [job] = all_enqueued(worker: Refresh)
    assert {:error, :invalid_completed_submission} = perform_job(Refresh, job.args)

    assert %Signoff{status: "sent", decision: nil, signed_at: nil} =
             Repo.get!(Signoff, signoff.id)

    assert all_enqueued(worker: Deliver) == notices
    refute_received {:upstream_write, _, _, _, _, _}
  end

  test "native decline records the reason and skips writes without Plane or a chat recipient", %{
    conn: conn,
    scope: scope
  } do
    signoff = request(scope)

    Repo.delete_all(
      from(c in Connection,
        where: c.user_id == ^scope.user.id and c.system in ["plane", "rocketchat"]
      )
    )

    stub_submission(
      docuseal_submission(signoff.scope_hash, nil, %{
        "status" => "declined",
        "submission_events" => [
          %{"event_type" => "decline_form", "data" => %{"reason" => "Unavailable."}}
        ]
      })
    )

    assert response(hook(conn, event("form.declined", 801)), 202)
    [job] = all_enqueued(worker: Refresh)
    assert {:ok, updated} = perform_job(Refresh, job.args)
    assert updated.decision == "Declined"
    assert updated.decision_comment == "Unavailable."
    assert is_nil(updated.signed_at)

    assert :ok = perform_job(Deliver, %{signoff_id: signoff.id, event: "rejected"})

    assert Repo.get!(Signoff, signoff.id).deliveries == %{
             "request_comment" => "sent",
             "rejected_comment" => "skipped:not_connected",
             "rejected_label" => "skipped:not_connected",
             "rejected_dm" => "skipped:no_recipient"
           }

    refute_received {:upstream_write, _, _, _, _, _}
  end

  test "imports a manual submission without sourcing credentials or an invented scope snapshot",
       %{conn: conn} do
    stub_submission(docuseal_submission(nil, "Rejected", %{"id" => 802}))
    assert response(hook(conn, event("submission.completed", 802)), 202)
    [job] = all_enqueued(worker: Refresh)
    assert {:ok, manual} = perform_job(Refresh, job.args)
    assert manual.task_id == "PROJ-123"
    assert manual.submission_id == 802
    assert manual.scope_version == 1
    assert manual.status == "rejected"
    assert manual.signed_at
    assert is_nil(manual.scope_hash)
    assert is_nil(manual.scope_text)
    assert is_nil(manual.requested_by_id)
    assert {:ok, %{id: same_id}} = perform_job(Refresh, job.args)
    assert same_id == manual.id
    refute_enqueued(worker: Deliver)
    refute_received {:upstream_write, _, _, _, _, _}
  end

  test "reconciliation recovers a lost webhook", %{scope: scope} do
    signoff = request(scope)
    stub_submission(docuseal_submission(signoff.scope_hash, "Approved"))
    assert :ok = perform_job(Reconcile, %{})
    [job] = all_enqueued(worker: Refresh)
    assert job.args == %{"signoff_id" => signoff.id}
    assert {:ok, %Signoff{status: "signed"}} = perform_job(Refresh, job.args)
    assert_enqueued(worker: Deliver, args: %{event: "signed"})
  end

  test "reconciliation expires unanswered requests and labels the task", %{scope: scope} do
    signoff = request(scope)

    signoff
    |> Ecto.Changeset.change(expires_at: DateTime.add(DateTime.utc_now(), -1, :day))
    |> Repo.update!()

    stub_submission(docuseal_submission(signoff.scope_hash, nil, %{"status" => "pending"}))
    assert :ok = perform_job(Reconcile, %{})
    [job] = all_enqueued(worker: Refresh)
    assert {:ok, %Signoff{status: "expired", signed_at: nil}} = perform_job(Refresh, job.args)
    assert :ok = perform_job(Deliver, %{signoff_id: signoff.id, event: "expired"})

    assert_received {:upstream_write, "plane.test", "PATCH", @plane_item, _,
                     %{"labels" => ["existing-label", "expired-label"]}}
  end

  test "recovers an ambiguous create by its external id without sending a second email", %{
    scope: scope
  } do
    stub(%{
      "sign.example.test" => fn
        %{method: "POST"} = conn -> Req.Test.transport_error(conn, :timeout)
        conn -> Req.Test.json(conn, docuseal_template())
      end
    })

    assert {:ok, signoff, :send_unconfirmed} = Signoffs.request(scope, @args)
    assert is_nil(signoff.submission_id)
    assert {:ok, _, :pending} = Signoffs.request(scope, @args)
    assert_received {:upstream_write, "sign.example.test", "POST", "/api/submissions", _, _}
    refute_received {:upstream_write, _, _, _, _, _}

    external = Signoffs.external_id(signoff)
    response = docuseal_submission(signoff.scope_hash, "Approved")
    [submitter] = response["submitters"]
    response = Map.put(response, "submitters", [Map.put(submitter, "external_id", external)])

    stub(%{
      "sign.example.test" => fn
        %{request_path: "/api/submitters"} = conn ->
          assert URI.decode_query(conn.query_string)["external_id"] == external
          Req.Test.json(conn, %{"data" => [%{"external_id" => external, "submission_id" => 801}]})

        %{request_path: "/api/submissions/801"} = conn ->
          Req.Test.json(conn, response)
      end
    })

    assert {:ok, found} = perform_job(Refresh, %{signoff_id: signoff.id})
    assert found.id == signoff.id
    assert found.submission_id == 801
    assert found.status == "signed"
  end

  defp load_comment_locale(value) do
    env_key = "SIGNOFF_COMMENT_LOCALE"
    previous_env = System.get_env(env_key)
    previous_locale = Application.get_env(:switchboard, :signoff_comment_locale)

    on_exit(fn ->
      if previous_locale do
        Application.put_env(:switchboard, :signoff_comment_locale, previous_locale)
      else
        Application.delete_env(:switchboard, :signoff_comment_locale)
      end
    end)

    try do
      System.put_env([{env_key, value}])

      {config, warning} =
        with_io(:stderr, fn ->
          Config.Reader.read!(Path.expand("../../config/runtime.exs", __DIR__), env: :test)
        end)

      Application.put_env(
        :switchboard,
        :signoff_comment_locale,
        config[:switchboard][:signoff_comment_locale]
      )

      warning
    after
      System.put_env([{env_key, previous_env}])
    end
  end

  defp request(scope) do
    assert {:ok, signoff, :sent} = Signoffs.request(scope, @args)
    assert_received {:upstream_write, "sign.example.test", "POST", "/api/submissions", _, _}
    assert_received {:upstream_write, "plane.test", "POST", @plane_comment, _, _}
    signoff
  end

  defp stub_submission(payload, overrides \\ %{}) do
    stub(
      Map.put(overrides, "sign.example.test", fn conn ->
        assert conn.request_path == "/api/submissions/#{payload["id"]}"
        Req.Test.json(conn, payload)
      end)
    )
  end

  defp hook(conn, payload, secret \\ @secret) do
    conn
    |> put_req_header("content-type", "application/json")
    |> then(fn conn ->
      if secret, do: put_req_header(conn, "x-signoff-secret", secret), else: conn
    end)
    |> post("/hooks/docuseal", payload)
  end

  defp event(type, id, event_id \\ nil) do
    # Form events carry a submitter id and a different submission id.
    data =
      if String.starts_with?(type, "form."), do: %{id: 19, submission_id: id}, else: %{id: id}

    Jason.encode!(%{event_type: type, event_id: event_id, data: Map.put(data, :status, "bogus")})
  end
end
