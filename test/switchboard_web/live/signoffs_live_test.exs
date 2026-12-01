defmodule SwitchboardWeb.SignoffsLiveTest do
  use SwitchboardWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Switchboard.UpstreamStubs

  alias Switchboard.{Audit, Controls, DocuSeal, Markdown, Repo, Scope}
  alias Switchboard.Signoffs.{ScopeText, Signoff}

  defp task_path, do: ~p"/signoffs/new?task=PROJ-123"

  setup do
    user = user_fixture() |> Ecto.Changeset.change(locale: "en") |> Repo.update!() |> link_all()
    stub()
    %{user: user}
  end

  test "sign-in is required for the list and the request page", %{conn: conn} do
    for path <- [~p"/signoffs", task_path()] do
      assert {:error, {:redirect, %{to: "/"}}} = live(conn, path)
    end
  end

  test "the request page prefills the requester, sends edited details and lists the user's sign-offs",
       %{conn: conn, user: user} do
    conn = log_in_user(conn, user)
    other = user_fixture()

    item =
      Map.update!(
        signoff_item(),
        "description_html",
        &("<p>Solicitante: Ana Pérez &lt;ana@example.com&gt;</p>" <> &1)
      )

    stub(%{
      "plane.test" => fn
        %{method: "GET"} = conn -> Req.Test.json(conn, item)
        %{method: "POST"} = conn -> Req.Test.json(conn, %{"id" => "c-signoff"})
      end
    })

    theirs =
      Repo.insert!(%Signoff{
        task_id: "PROJ-123",
        task_project: "PROJ",
        task_url: "https://plane.example.com/example/browse/PROJ-123/",
        requested_by_id: other.id,
        signer_email: "another@example.com",
        scope_version: 1,
        scope_hash: String.duplicate("a", 64),
        expires_at: DateTime.add(DateTime.utc_now(), 2, :day)
      })

    assert {:ok, view, _} = live(conn, task_path())
    render_async(view, 2_000)

    assert has_element?(view, "#signoff-scope", "Add CSV export.")

    assert has_element?(
             view,
             "#signoff-hash",
             item |> ScopeText.canonical() |> ScopeText.hash()
           )

    assert has_element?(
             view,
             "#signoff-request-form textarea[name='signoff[summary]']",
             "Add CSV export."
           )

    assert has_element?(view, "#signoff_signer_email[value='ana@example.com']")
    assert has_element?(view, "#signoff_signer_name[value='Ana Pérez']")
    assert has_element?(view, "#signoff-requester-source", "from the task's Solicitante line")

    view
    |> form("#signoff-request-form",
      signoff: %{
        signer_email: "requester@example.com",
        signer_name: "Requester",
        summary: "Export invoice rows.",
        criteria: "Include one row per invoice."
      }
    )
    |> render_submit()

    assert_redirect(view, ~p"/signoffs", 2_000)
    {:ok, list, _} = live(conn, ~p"/signoffs")
    render_async(list, 2_000)

    mine = Repo.get_by!(Signoff, requested_by_id: user.id)
    assert has_element?(list, "#signoffs-#{mine.id}")
    refute has_element?(list, "#signoffs-#{theirs.id}")

    assert_received {:upstream_write, "sign.example.test", "POST", "/api/submissions", _,
                     %{"submitters" => [signer]}}

    assert signer["email"] == "requester@example.com"
    assert signer["name"] == "Requester"

    assert_received {:upstream_write, "plane.test", "POST", _, _, %{"comment_html" => comment}}
    assert Markdown.html_to_text(comment) =~ "signer differs from the task's Solicitante"

    fields = Map.new(signer["fields"], &{&1["name"], &1["default_value"]})
    assert fields["summary"] == "Export invoice rows."
    assert fields["criteria"] == "Include one row per invoice."

    assert [%{action: "signoff.requested", args: %{"task_id" => "PROJ-123"}}] =
             Audit.list(%{user_id: user.id, action: "signoff.requested"})
  end

  test "the request page shows the line to add when the task has no requester", %{
    conn: conn,
    user: user
  } do
    assert {:ok, view, _} = live(log_in_user(conn, user), task_path())
    render_async(view, 2_000)

    assert has_element?(view, "#signoff_signer_email:not([value])")
    assert has_element?(view, "#signoff_signer_name:not([value])")

    assert has_element?(
             view,
             "#signoff-requester-hint",
             "Solicitante: reviewer@example.com"
           )

    refute has_element?(view, "#signoff-requester-source")
  end

  test "a scope edit during review refreshes the preview without sending", %{
    conn: conn,
    user: user
  } do
    assert {:ok, view, _} = live(log_in_user(conn, user), task_path())
    render_async(view, 2_000)
    changed = Map.put(signoff_item(), "description_html", "<p>Updated scope.</p>")
    stub(%{"plane.test" => fn conn -> Req.Test.json(conn, changed) end})

    view
    |> form("#signoff-request-form", signoff: %{signer_email: "requester@example.com"})
    |> render_submit()

    render_async(view, 2_000)
    render_async(view, 2_000)
    assert has_element?(view, "#signoff-error", "The task scope changed")
    assert has_element?(view, "#signoff-scope", "Updated scope.")
    assert Repo.all(Signoff) == []
    refute_received {:upstream_write, _, _, _, _, _}
  end

  test "read-only mode blocks even a forged request event", %{conn: conn, user: user} do
    admin = %{user_fixture() | admin: true} |> Scope.for_user()
    assert {:ok, _} = Controls.update_global(admin, %{read_only: true})
    assert {:ok, view, _} = live(log_in_user(conn, user), task_path())
    render_async(view, 2_000)
    assert has_element?(view, "#signoff-send[disabled]")
    render_submit(view, "request", %{"signoff" => %{"signer_email" => "requester@example.com"}})
    render_async(view, 2_000)
    assert Repo.all(Signoff) == []
    refute_received {:upstream_write, _, _, _, _, _}
  end

  test "unconfigured sign-offs offer no submit action", %{conn: conn, user: user} do
    config = Application.fetch_env!(:switchboard, DocuSeal)
    Application.delete_env(:switchboard, DocuSeal)
    on_exit(fn -> Application.put_env(:switchboard, DocuSeal, config) end)

    assert {:ok, view, _} = live(log_in_user(conn, user), task_path())
    assert has_element?(view, "#signoffs-unavailable")
    refute has_element?(view, "#signoff-request-form")
  end
end
