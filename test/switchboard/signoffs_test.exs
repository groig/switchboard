defmodule Switchboard.SignoffsTest do
  use Switchboard.DataCase, async: false

  import Switchboard.OAuthFixtures
  import Switchboard.UpstreamStubs

  alias Switchboard.{Audit, DocuSeal, Scope, Signoffs, Tools}
  alias Switchboard.Signoffs.{ScopeText, Signoff}

  @args %{"id" => " proj-123 ", "signer_email" => "requester@example.com"}

  setup do
    user = user_fixture() |> link_all()
    stub()
    %{scope: Scope.for_user(user)}
  end

  test "canonical scope preserves markup, trims line endings and hashes the exact result" do
    item = %{"name" => "Export \r\ninvoices\t", "description_html" => "<p>Link</p>  \r\n"}
    assert ScopeText.canonical(item) == "Export\ninvoices\n\n<p>Link</p>\n"

    equivalent = %{"name" => "Export\ninvoices", "description_html" => "<p>Link</p>\n"}
    assert ScopeText.canonical(item) == ScopeText.canonical(equivalent)
    assert ScopeText.hash(ScopeText.canonical(item)) =~ ~r/^[a-f0-9]{64}$/
  end

  test "requests one signer with frozen fields and comments as the caller", %{scope: scope} do
    args = Map.merge(@args, %{"summary" => "Export invoice data", "signer_name" => "Requester"})
    assert {:ok, output} = Tools.run(scope, "request_signoff", args)
    assert output =~ "Requested a signature for PROJ-123, scope v1"

    [signoff] = Repo.all(Signoff)
    assert signoff.requested_by_id == scope.user.id
    assert signoff.submission_id == 801
    assert signoff.status == "sent"
    assert signoff.task_project == "PROJ"
    assert signoff.scope_text == ScopeText.canonical(signoff_item())
    assert signoff.scope_hash == ScopeText.hash(signoff.scope_text)

    assert_received {:upstream_write, "sign.example.test", "POST", "/api/submissions",
                     %{"x-auth-token" => "docuseal-test-key"},
                     %{
                       "template_id" => 42,
                       "send_email" => true,
                       "expire_at" => expires,
                       "submitters" => [signer]
                     }}

    assert {:ok, _, 0} = DateTime.from_iso8601(expires)
    assert signer["email"] == "requester@example.com"
    assert signer["name"] == "Requester"
    assert signer["external_id"] == Signoffs.external_id(signoff)
    assert signer["role"] == "Requester"
    assert Enum.all?(signer["fields"], & &1["readonly"])
    fields = Map.new(signer["fields"], &{&1["name"], &1["default_value"]})
    assert fields["task_id"] == "PROJ-123"
    assert fields["summary"] == "Export invoice data"
    assert fields["criteria"] == "Include the invoice number."
    assert fields["out_of_scope"] == "PDF export"
    assert fields["risks"] == "Large exports"
    assert fields["hash"] == signoff.scope_hash
    assert fields["version"] == "1"

    assert_received {:upstream_write, "plane.test", "POST", path, credentials,
                     %{"comment_html" => comment}}

    assert path =~ "/projects/p-proj/work-items/i-123/comments/"
    assert credentials["x-api-key"] == "plane-key-#{scope.user.id}"
    assert comment =~ "scope v1, hash #{signoff.scope_hash}"

    [audit] = Audit.list(%{user_id: scope.user.id, action: "request_signoff"})
    assert audit.args["signer_email"] == "[redacted]"
    assert audit.args["summary"] == "[redacted]"
    assert Enum.sort(audit.upstreams) == ~w(docuseal plane)
  end

  test "returns the existing pending version without another email or comment", %{scope: scope} do
    assert {:ok, _} = Tools.run(scope, "request_signoff", @args)
    assert_received {:upstream_write, "sign.example.test", _, _, _, _}
    assert_received {:upstream_write, "plane.test", _, _, _, _}

    assert {:ok, output} = Tools.run(scope, "request_signoff", @args)
    assert output =~ "already pending"
    assert [%Signoff{scope_version: 1}] = Repo.all(Signoff)
    refute_received {:upstream_write, _, _, _, _, _}
  end

  test "disabled configuration hides the tool and refuses a direct call", %{scope: scope} do
    config = Application.fetch_env!(:switchboard, DocuSeal)
    Application.delete_env(:switchboard, DocuSeal)
    on_exit(fn -> Application.put_env(:switchboard, DocuSeal, config) end)

    refute Enum.any?(Tools.available(scope), &(&1.name() == "request_signoff"))
    assert {:error, message} = Tools.run(scope, "request_signoff", @args)
    assert message =~ "not configured"
    assert Repo.all(Signoff) == []
    refute_received {:upstream_write, _, _, _, _, _}
  end

  test "unreadable tasks and missing signers can't send requests", %{scope: scope} do
    stub(%{"plane.test" => {:status, 404}})
    assert {:error, {:plane, :not_found}} = Signoffs.request(scope, @args)
    assert {:error, :invalid_signer} = Signoffs.request(scope, Map.put(@args, "signer_email", ""))
    assert Repo.all(Signoff) == []
    refute_received {:upstream_write, _, _, _, _, _}
  end
end
