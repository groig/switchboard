defmodule Switchboard.Stats.ErrorReasonTest do
  use Switchboard.DataCase, async: true

  alias Switchboard.Stats.ErrorReason

  require ErrorReason

  defp normalize(reason) do
    repository_urls = ErrorReason.repository_urls()

    Repo.one(
      from r in fragment("SELECT ?::text AS reason", ^reason),
        select: ErrorReason.normalize(r.reason, ^repository_urls)
    )
  end

  test "repository references share a placeholder" do
    for ref <- [
          "acme/widgets",
          "`acme/widgets`",
          "github:acme/widgets",
          "FORGEJO: acme/widgets",
          "forgejo:acme.example/widgets",
          "https://github.com/acme/widgets/pull/123",
          "http://forgejo.test:8080/acme/widgets/actions/runs/42?show=all",
          "https://git.example.test/api/v1/repos/acme/widgets",
          "/api/v1/repos/acme/widgets",
          "https://git.example.test/acme/widgets.git",
          "git@git.example.test:acme/widgets.git",
          "github.test/acme/widgets"
        ] do
      assert normalize("Could not fetch #{ref}.") == "Could not fetch ‹repo›."
    end
  end

  test "task ids, other URLs, hosts and emails are redacted" do
    reason =
      "PROJ-123 at https://example.test/jobs/PROJ-123?token=sample, " <>
        "example.test:443, 192.0.2.1, [2001:db8::1]:3000 and dev+qa@example.test"

    assert normalize(reason) == "‹task› at ‹url›, ‹host›, ‹host›, ‹host› and ‹email›"
    assert normalize("See example.test/status/service/check.") == "See ‹url›."
    assert normalize("Dial 2001:db8::1 or localhost:3000.") == "Dial ‹host› or ‹host›."
  end

  test "UUIDs, SHAs, quoted values and numbers still group" do
    reason =
      ~s(Failed `github:acme/widgets` for `acme`: "sample value" "PROJ-123") <>
        ", 3f0cd970-528b-44f1-acc4-b84baafc50bc, abcdef0123, status 404."

    assert normalize(reason) ==
             "Failed ‹repo› for ‹value›: ‹value› ‹task›, ‹id›, ‹sha›, status N."
  end

  test "redaction precedes the display limit, and only the first line is used" do
    prefix = String.duplicate("x", 151)
    assert normalize("#{prefix} acme/widgets\nsecond line") == "#{prefix} ‹repo›"
    assert normalize(String.duplicate("x", 200) <> "\nsecond line") == String.duplicate("x", 160)
  end
end
