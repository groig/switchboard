# Switchboard

A remote MCP server (agent gateway). Claude Code and Codex call its tools, which reach Plane, Forgejo, GitHub, Argus, Outline, Rocket.Chat, Microsoft 365 mail, a releases feed and DocuSeal sign-offs, always acting as the signed-in person. Public AGPL repo: no organization, host, people or customer names in code, docs, fixtures, tests or commits (use `example.com`). Background when you need it: `docs/ARCHITECTURE.md`, `docs/SECURITY.md` (accepted risks), `docs/CLIENTS.md` (client behaviour we rely on), `docs/TOOLS.md` (generated).

## Working here

- Run, fix and rerun focused tests freely (`mix test path`, `mix test --failed`). Before handing off, run `mix precommit` (warnings as errors, unused deps, format, full suite). CI runs it, fails on uncommitted generated files, and publishes the image on `main` and `v*` tags: stop and ask before pushing or tagging.
- Local dev signs in against `SwitchboardWeb.Dev.FakeForgejo` (`/dev/fake_forgejo`). `PUBLIC_URL` sets the issuer and resource (use the proxy URL when testing behind a reverse proxy).
- Against real systems: read calls only, with your own linked keys; print shapes or counts, never content. Fixtures are synthetic (`test/support/upstream_stubs.ex`).

## Architecture

- **The MCP library stays behind `Switchboard.MCP.Server`.** Nothing outside it and the router's `/mcp` mount references `Anubis.*`. Tools implement `Switchboard.Tool`, are listed in `Switchboard.Tools` and run through `Tools.run/3`, the one place for audit, limits, kill switches and read-only mode.
- **Serve both protocol eras.** `2026-07-28` is stateless (`server/discover`, per-request `_meta`, `init/2` on every request); `2025-06-18` uses `initialize` and a session. Never rely on handshake or session state: identity is the request's bearer every time (`frame.assigns.current_scope`, set by `SwitchboardWeb.Plugs.MCPAuth` in the `:mcp` pipeline; anubis does no auth).
- **Build anubis tools with `validate_input: &{:ok, &1}`**, or the library silently drops every argument. Validation lives in `Switchboard.Tools`.
- **New tools:** write tools have `read_only: false` and a description that says to show the exact change and get the user's OK (a test checks it); add them to the policy matrix in `test/switchboard/write_tools_test.exs`. Declare `sensitive_args/0` for private free text, `example/0` for the docs, and `aliases/0` for argument names agents plausibly guess (task ids use `Tools.Support.task_aliases/1`). Then run `mix switchboard.gen.tools_doc` (a test fails when `docs/TOOLS.md` is stale). A tool worth trying gets a prompt in `Onboarding.prompts/0`.
- **Workflows** (`Switchboard.Workflow`, listed in `Switchboard.Workflows`) are exposed as MCP prompts and as the read-only `workflow` tool, with the same text, both through `Workflows.run/4`. They only read (prefetch through `FanOut` with the caller's credentials, wrap upstream text) and *propose* writes from `writes/0`. Sections that reuse a tool go through `Workflows.Facts.tool/3` so its kill switch applies. Keep names short (clients show `/mcp__switchboard__<name>`) and list new ones in the README.

## Credentials and upstreams

- **Secrets are read only in `Switchboard.Connections`** and handed to an adapter for one request. Encrypted fields use `Switchboard.Encrypted.Map` with `redact: true`. Never put a secret in a socket assign, log, return value or tool result; clear forms that carried one. A new flow that handles a secret gets a case in `test/switchboard/no_secrets_in_logs_test.exs`.
- **Always the caller's own credential.** Reads and writes use the person's credential (`Connections.credential/2`, `Upstreams.credential/2`); a missing one is refused with one line and the Connections link (`Upstreams.problem/2`). The only deployment credentials are the chat bot (it sends only `notify_me`, watch and sign-off notices, each to the person concerned) and DocuSeal (sign-off requests).
- **Upstream OAuth:** credentials are grant references resolved by `Upstreams.request_as/4`. Serialize refresh under the connection row lock; retry an API call at most once after a 401.
- **Upstream HTTP goes through `Upstreams.request/3`** (timeouts, body cap, no redirects, `Req.Test` in tests). A new system implements `Switchboard.Upstream` and is added to `Switchboard.Upstreams`; tools call `Tools.note_upstream/1` for the audit row. Cross-system tools fetch through `FanOut.run/2` with `FanOut.budget/1` and render partial results with a **Notes** list: one system never blocks the call.
- **Forgejo and GitHub are read-only** (`Switchboard.Forgejo`, `Switchboard.GitHub`: GET only; only `GitHub.Login` sends anything else). Their tokens could write (accepted risk): stop and ask before adding any write; it needs a decision recorded in `docs/SECURITY.md`. Tools take a `repo`, resolve it with `Repos.resolve/2` and call `Repos.client(ref)`; failures go through `Repos.problem/2` or `Repos.missing/3`, joins through `Repos.search_all/2`. GitHub is optional and hidden without its client id and secret.
- **Plane budget** (about 60 requests a minute per key, shared with the person's other tools): reads go through `Switchboard.Plane` (cached) and `Plane.Budget` (refuses after a 429 until the reset). Writes drop the task's cached reads (`Plane.forget_item/3`). A tool that reads many items paces with `Budget.pace/1` and returns a **Notes** line for the rest, never a burst of single reads.
- **Rocket.Chat** reads are GET only and never touch read state (`subscriptions.read`, `chat.readThread`, thread-open methods; a test checks it). Its rate limits are per route per client IP, so everyone shares one bucket: spend the `:route_budget` in `Switchboard.RocketChat`, keep new reads to a fixed small number of calls, and cache listings.
- **Private text** (chat messages, mail, DMs) is wrapped, never stored in audit rows (only its size) and never a reason for a write.
- **Fetching attacker-chosen URLs** (CIMD): resolve once, refuse non-public addresses, connect to the checked IP with `connect_options: [hostname: host]`, no redirects, capped body and time. Reuse `Switchboard.OAuth.CIMD` for anything similar.

## Data and audit

- **Upstream text** goes in `Switchboard.Untrusted.wrap/3` blocks; table cells go through `Switchboard.Markdown.cell/2`.
- **Tokens** are opaque, random and prefixed (`sbat_` access, `sbrt_` refresh, `sb_` personal); only their SHA-256 is stored. Every authorization response carries `iss` (RFC 9207). Loopback redirect URIs ignore the port (clients publish portless CIMD callbacks).
- **Audit:** web actions call `Audit.log_web/4` inside the context function and get a label in `SwitchboardWeb.AuditLabels`. OAuth endpoints audit their failures with a reason, never a code, verifier or token. `audit_events` is append-only (a trigger refuses changes); retention is `Audit.prune/1`.
- **No query-parameter logging:** the repo runs with `log: false` and `Switchboard.Repo.QueryLog` logs SQL without values. Don't turn Ecto's log back on.
- **Watches** live in Postgres and are checked by Oban jobs with the owner's credentials. A notice is decided by a conditional update (`status = 'active'`, `notified_at IS NULL`) in the same transaction as its unique `Watches.Deliver` job, which claims it in `watches.deliveries` before posting: never send a watch DM any other way. At most one notice per watch, plus a release's health follow-up. A Forgejo webhook only moves checks earlier. Watch tools affect only the caller, so their descriptions say that instead of "confirm first".
- **Controls** (kill switches, limits, read-only mode, maintenance message) change only through `Switchboard.Controls` (admin, audited); reads are cached in `:persistent_term`.
- **Sign someone out everywhere:** bump `users.session_version` and call `SwitchboardWeb.UserAuth.disconnect_sessions/1`.
- **Stats and onboarding** derive every state from existing records (`audit_events`, connections); don't add tracking tables. `/admin/stats` must fit one 1440×810 screen in both themes; its write and cross-system counts come from the tool registry. Missing-connection messages link the exact row (`Upstreams.connection_url/1`); recheck `key_url/0` links against `docs/ARCHITECTURE.md` on upstream upgrades.

## UI and languages

- **Design system** (shared with a sibling app; tokens in `assets/css/app.css`, default Tailwind palette disabled): app pages use `<Layouts.app ... active={...}>` with `<Layouts.page_header>`; sign-in, consent and error screens use `<Layouts.auth>`. Use the components and colour tokens only. Motion uses `duration-(--duration-*)`/`ease-(--ease-*)`; loading states are skeletons or the button shimmer, never spinners. Dialogs are `<.dialog>`/`<.sheet>`. Update `/dev/design` when a component changes. CSP: no inline scripts except the nonce'd theme script, no inline event handlers.
- **i18n:** every user-facing string goes through Gettext; English is the source and `es` stays complete (`mix gettext.extract --merge`, then translate). Custom changeset messages go in `SwitchboardWeb.ErrorMessages`; dates go through `SwitchboardWeb.Format` (profile time zone). Tool output is English Markdown for models; DMs follow the recipient's `locale`.

## Tests

- `Req.Test` stub names: `Switchboard.Forgejo` (sign-in), `Switchboard.Upstreams` (every upstream read; use `UpstreamStubs.stub/1`, and `link_github/1` for GitHub), `Switchboard.OAuth.CIMD`. `user_fixture/1` stores a Forgejo connection; `stub_forgejo/2` answers membership re-checks.
- MCP protocol tests are `async: false` (anubis runs tool calls in its own tasks, which need the shared sandbox). Guard tests are synchronous and set their own limits; the test config keeps limits generous for everyone else. Controls run with `cache: false`. Oban is `testing: :manual`: run watch jobs with `Oban.Testing.perform_job/2` and assert on enqueued `Deliver` jobs.

## Phoenix 1.8 / LiveView gotchas

Trimmed from the `phx.new` template; the project rules above win.

- Pages render inside a layout component (`<Layouts.app flash={@flash} current_scope={@current_scope}>`); `<.flash_group>` belongs to the layouts.
- The signed-in person is `@current_scope.user`; there is no `@current_user`. Context functions take the scope first. A missing `current_scope` assign means the route is in the wrong `live_session` or the layout didn't get it.
- Each `live_session` name appears once in the router: add routes to the existing block for their access level. A `scope` already aliases the web module (`live "/x", XLive`).
- HEEx: `{...}` for values in attributes and bodies; `<%= ... %>` only around block constructs (`if`, `case`, `for`) in bodies. Several classes: `class={["a", @on && "b", if(@x, do: "c", else: "d")]}`. No `else if` (use `cond` or `case`). Comments are `<%!-- --%>`. Literal `{`/`}` in code samples need `phx-no-curly-interpolation` on the parent tag.
- Forms: assign `to_form(...)` in the LiveView and render `<.form for={@form} id="...">` with `<.input field={@form[:name]}>`. Never hand a changeset to the template or use `let={f}`. A `class` on `<.input>` replaces its default classes.
- Icons are `<.icon name="hero-...">`, not Heroicons modules.
- Streams: the container has an id and `phx-update="stream"`; children take their id from `@streams.name`. Streams can't be enumerated or counted: refetch and `stream(..., reset: true)` to filter, keep counts in an assign, and `stream_insert` an item again when an assign changes how it renders.
- JS: only the `app.js` and `app.css` bundles exist (import vendor code there). Template scripts are colocated hooks (`<script :type={Phoenix.LiveView.ColocatedHook} name=".Name">`, name starting with `.`); no other `<script>` tags. A `phx-hook` element needs a unique id, plus `phx-update="ignore"` if the hook owns its DOM. Return or rebind the socket from `push_event/3`.
- Tailwind v4: no `tailwind.config.js`; keep the `@import "tailwindcss" source(none)` and `@source` lines in `assets/css/app.css`.
- Gone: `live_redirect`/`live_patch` (use `<.link navigate|patch>`, `push_navigate`/`push_patch`), `phx-update="append|prepend"`, `Phoenix.View`, `Phoenix.HTML.form_for`, `~E`.
- Ecto: text columns are `:string` fields; fields the program sets (`user_id`, owner ids) are never in `cast`; `validate_number/3` has no `:allow_nil`; structs don't support `struct[:field]` (use `.field`, or `get_field/2` on changesets); preload what templates use. Create migrations with `mix ecto.gen.migration name`.
- HTTP is `Req` (already a dependency); don't add another client.
- Tests: `Phoenix.LiveViewTest` with `element/2` and `has_element?/2` on DOM ids you add, not raw HTML or copy. Start processes with `start_supervised!/1`; synchronize with `Process.monitor/1` plus `assert_receive {:DOWN, ...}`, or `:sys.get_state/1`, never `Process.sleep/1`.
