# Switchboard

Switchboard connects Claude Code and Codex to Plane, Forgejo, Argus, Outline, Rocket.Chat, a releases feed and (optionally) GitHub through one remote MCP endpoint. Developers link their own accounts. Switchboard checks permissions and records each tool call in the audit log.

![Get started with Switchboard, showing sample tasks, a CI watch, and agent setup progress](docs/screenshots/get-started.png)

## Primeros pasos

1. Conecta tu cliente con el bloque correspondiente (sustituye el dominio del ejemplo por el de tu organización). Se abrirá el navegador para iniciar sesión con Forgejo; en Claude Code, ejecuta el inicio de sesión desde una terminal interactiva.
2. Abre **Primeros pasos** (`/start`) en Switchboard. Es la página de inicio hasta que tu agente haga su primera llamada, y te guía por el resto: qué cuenta conectar y dónde crear cada clave, peticiones para probar (se marcan solas al usarlas) y los comandos de equipo.
3. Dentro del agente, el comando `help` muestra lo mismo: `/mcp__switchboard__help` en Claude Code, o pregunta «¿qué puede hacer Switchboard?» en Codex.

## Getting started

1. Connect your client with the block below (replace the example domain with your organization's Switchboard host). Your browser opens to sign in with Forgejo; run the Claude Code login in an interactive terminal.
2. Open **Get started** (`/start`) on Switchboard. It is your landing page until your agent makes its first call, and it walks you through the rest: which accounts to link and where to create each key, prompts to try (they tick off as you use them) and the team commands.
3. Inside your agent, the `help` command shows the same: `/mcp__switchboard__help` in Claude Code, or ask "what can Switchboard do?" in Codex.

**Claude Code**

```sh
claude mcp add --transport http switchboard https://switchboard.example.com/mcp
claude mcp login switchboard
```

**Codex**

```sh
codex mcp add switchboard --url https://switchboard.example.com/mcp
```

For structured, read-only polling, see the [monitoring guide](docs/MONITORING.md) for fields, example calls, pagination and change detection.

## Screenshots

**Connections** shows which accounts are linked and which still need to be connected.

![Connections showing linked Forgejo, Plane, and Outline accounts and unlinked Argus and Rocket.Chat accounts](docs/screenshots/connections.png)

**Usage** shows tool call volume, success rates, and activity by client and upstream system.

![Admin usage dashboard with daily tool calls, active users, and breakdowns by tool, client, and system](docs/screenshots/usage-stats.png)

## Project status

| Milestone | State |
|---|---|
| 1. Remote MCP and OAuth through Caddy | Tested with Claude Code and Codex |
| 2. Forgejo login, connections, personal tokens, audit, admin controls and bilingual UI | Implemented |
| 3. Read tools and cross-system queries | Implemented |
| 4. Writes and notifications | Implemented with per-tool policy tests |
| 5. Watches and reading Rocket.Chat | Implemented: CI, task and release watches (polling plus Forgejo webhook), `chat_inbox`, `chat_read` |
| 6. Team workflows as slash commands | Implemented: `standup`, `next`, `inbox`, `pickup`, `triage`, `handoff` as MCP prompts and the `workflow` tool |
| 7. Onboarding | Implemented: the Get started page (`/start`), the `help` workflow and the admin Onboarding view |
| GitHub repositories | Implemented (optional): per-person OAuth App connection, routing by owner, URL or prefix, PRs, checks, Actions logs and CI watches, GitHub in the joins and workflows; argument aliases and clearer argument errors for every tool |
| Create and edit | `plane_create_item` (new Plane tasks), `plane_update_item` (edit a task's title, description, priority, state, assignees, labels and dates in one partial update), `docs_update` (dry run, then apply with a revision check) and `docs_publish` (publish your own draft); all confirm first |
| Plane projects | `plane_projects` shows the workspace, project identifiers and membership |
| Plane cycles and long text | `plane_cycles` (a project's sprints: dates, status, progress) and `plane_cycle_items` (one cycle's items, the current one by default); `plane_get_item` returns long comments whole, labels every cut and reads one comment or the description in full |
| Pilot fixes | `plane_get_items` (batch reads paced to the Plane budget, per-person item cache), forgiving `release` repo names and `plane_set_state` state names, audited OAuth failures, collapsed duplicate clients, usage stats page (`/admin/stats`) |
| Deployment | Release image, Compose example, health check and CI workflow included |

## Development / Desarrollo

With Elixir, Erlang/OTP and PostgreSQL running locally, use the commands below. The default database login is `postgres` with password `postgres`. Visit <http://localhost:4310> and choose **Sign in with Forgejo** to use the built-in development account. Development uses example upstream URLs and synthetic release data.

Con Elixir, Erlang/OTP y PostgreSQL disponibles en tu equipo, ejecuta estos comandos. La conexión local a PostgreSQL usa `postgres` como usuario y contraseña. Abre <http://localhost:4310> e inicia sesión con Forgejo para entrar con la cuenta de desarrollo. Las direcciones de los servicios son de ejemplo y los datos de versiones son ficticios.

```sh
mix setup
PORT=4310 mix phx.server
```

Use `http://localhost:4310/mcp` for local client registration. For real Forgejo sign-in, set the three Forgejo OAuth variables below and register `http://localhost:4310/auth/forgejo/callback`. Set `PUBLIC_URL` when accessing the server through a proxy. Use your own linked credentials for read-only development against real systems. Visit `/dev/design` for the design system and `/dev/dashboard` for LiveDashboard. Run `mix precommit` before committing.

## Deployment / Despliegue

Copy `.env.example` to `.env`, fill in your deployment's values and create or select the external Docker network used by the releases feed. Register the Forgejo callback at the public origin under `/auth/forgejo/callback`. Run the command below. The app migrates PostgreSQL at startup. Configure your TLS reverse proxy to forward to `127.0.0.1:19300` and stream MCP responses without buffering.

Copia `.env.example` a `.env`, completa los valores y selecciona o crea la red externa de Docker que comunica con el servicio de versiones. Registra en Forgejo la URL pública de retorno con la ruta `/auth/forgejo/callback`. Ejecuta el siguiente comando. La aplicación aplica las migraciones al arrancar. Configura el proxy TLS para reenviar las peticiones a `127.0.0.1:19300` y transmitir las respuestas MCP sin almacenarlas en búfer.

```sh
docker compose -f compose.example.yml up -d
```

## Configuration

Production boot reports missing required settings together.

| Required for the app | Purpose |
|---|---|
| `DATABASE_URL`, `SECRET_KEY_BASE`, `PHX_HOST` | PostgreSQL connection URI, Phoenix signing secret (`mix phx.gen.secret`) and public hostname |
| `CLOAK_KEY` | Encryption key for linked credentials. Generate with `openssl rand -base64 32` |
| `FORGEJO_URL`, `FORGEJO_CLIENT_ID`, `FORGEJO_CLIENT_SECRET` | Forgejo base URL and confidential OAuth application |
| `ALLOWED_FORGEJO_ORGS` or `ALLOWED_FORGEJO_TEAMS` | At least one sign-in allowlist. Use comma-separated orgs or `Org/team` names |
| `ADMIN_USERNAMES` | Comma-separated Forgejo usernames for administrators |
| `PLANE_URL`, `PLANE_WORKSPACE`, `ARGUS_URL`, `OUTLINE_URL`, `ROCKETCHAT_URL` | Upstream base URLs and Plane workspace slug |
| `ROCKETCHAT_BOT_USER_ID`, `ROCKETCHAT_BOT_TOKEN` | Bot identity and personal access token for `notify_me`, watch and sign-off notices |
| `RELEASES_URL`, `RELEASES_TOKEN` | Releases feed endpoint and access token |

| Optional for the app | Purpose |
|---|---|
| `PUBLIC_URL` | Public OAuth issuer and resource origin. Defaults to HTTPS on `PHX_HOST` |
| `CLOAK_RETIRED_KEYS` | Comma-separated previous encryption keys for rotation |
| `TRUSTED_PROXIES` | CIDRs trusted to supply the forwarded client IP. Defaults to loopback |
| `ADMIN_NETWORKS` | Restrict admin access to these CIDRs |
| `HEALTH_NETWORKS` | Additional peer CIDRs allowed to query `/healthz`. The default permits the direct loopback check |
| `FORGEJO_WEBHOOK_SECRET` | Secret of the Forgejo webhook at `/hooks/forgejo`. Without it the endpoint refuses requests and watches poll Forgejo (1 to 5 minutes later) |
| `ROCKETCHAT_ROUTE_BUDGET` | Calls a minute per Rocket.Chat REST route that Switchboard makes with people's own tokens, all people together (default 8). Rocket.Chat limits each route per client IP, so keep it a little below the server's limit, e.g. 50 when Rocket.Chat allows 60 a minute |
| `AUDIT_RETENTION_DAYS`, `POOL_SIZE` | Audit retention in days (180) and database pool size (10) |
| `OUTLINE_OAUTH_CLIENT_ID`, `OUTLINE_OAUTH_CLIENT_SECRET` | Outline confidential OAuth application |
| `ROCKETCHAT_OAUTH_CLIENT_ID`, `ROCKETCHAT_OAUTH_CLIENT_SECRET` | Rocket.Chat OAuth application |
| `ARGUS_OAUTH_CLIENT_ID`, `ARGUS_OAUTH_CLIENT_SECRET` | Argus confidential OAuth client |
| `PLANE_TOKEN_BROKER_URL`, `PLANE_TOKEN_BROKER_SECRET` | Plane token broker (below) for a one-button Plane connection. Both or neither; the secret must be at least 32 characters |
| `MICROSOFT_CLIENT_ID`, `MICROSOFT_TENANT_ID`, `MICROSOFT_CLIENT_SECRET` | Application ID, directory ID and secret value of a single-tenant Microsoft Entra web app. All three are required to enable Microsoft 365 mail. |
| `GITHUB_CLIENT_ID`, `GITHUB_CLIENT_SECRET` | Switchboard's GitHub OAuth App (below). Without both, GitHub is off: no connection, and `owner/repo` always means Forgejo |
| `GITHUB_OWNERS` | Comma-separated GitHub users or organizations whose repositories live on GitHub (`owner/repo` with one of these owners goes to GitHub). The joins (`my_work`, `task_status`, workflows) only search these on GitHub |
| `GITHUB_ENTERPRISE_URL` | Only for GitHub Enterprise Server: its web origin (default `https://github.com`); the API is `<url>/api/v3` |

Compose requires `SWITCHBOARD_TAG` (published image tag), `POSTGRES_PASSWORD` (use a URL-safe password), `RELEASES_NETWORK` (existing Docker network name) and an explicit `TRUSTED_PROXIES` for your proxy. It constructs `DATABASE_URL` for the bundled database.

### Outline, Rocket.Chat and Argus OAuth apps

Register a separate confidential application named **Switchboard** in each system you want to enable.
Use the exact Switchboard public origin (`PUBLIC_URL` when set) and the callback path below. Set the
corresponding client ID and client secret pair in the Switchboard deployment. That system then offers
**Connect** on Get started and Connections, alongside its personal-token option.

| Provider | Where to register | Callback example | Access requested |
|---|---|---|---|
| Outline 1.13 | Settings → Applications → New application. Choose **Confidential**. | `https://switchboard.example.com/connections/outline/callback` | `read write` |
| Rocket.Chat 8.8 | Administration → OAuth Apps. Add and activate an OAuth application. | `https://switchboard.example.com/connections/rocketchat/callback` | The signed-in user's permissions |
| Argus | Admin → OAuth clients. Register a confidential client. | `https://switchboard.example.com/connections/argus/callback` | `errors:read errors:write` |

Outline and Argus use S256 PKCE, rotate refresh tokens, and accept per-grant revocation on disconnect.
Rocket.Chat 8.8 uses browser-bound state and the confidential client secret. This version discards
PKCE challenges on authorization codes and has no per-grant revocation endpoint. Disconnecting removes
the local credentials and reports that provider limitation. [Outline OAuth routes](https://github.com/outline/outline/blob/v1.13.0/server/routes/oauth/index.ts) · [Rocket.Chat OAuth model](https://github.com/RocketChat/Rocket.Chat/blob/8.8.0/apps/meteor/server/oauth2-server/model.ts) · [Rocket.Chat OAuth routes](https://github.com/RocketChat/Rocket.Chat/blob/8.8.0/apps/meteor/server/oauth2-server/oauth.ts)

Plane uses a personal token from Profile Settings → Personal Access Tokens. Switchboard checks the
identity and access to `PLANE_WORKSPACE` when the user pastes the token. [Plane API authentication](https://developers.plane.so/api-reference/introduction)

### Plane token broker (optional)

Plane's community edition has no OAuth provider, so by default people create a personal Plane token
and paste it. A self-hosted Plane can offer **Connect** instead through a small *token broker*: an
internal service next to Plane that creates a personal API token for a given Plane user. Set
`PLANE_TOKEN_BROKER_URL` and `PLANE_TOKEN_BROKER_SECRET`; without them, Plane stays token-only.

Connect shows a confirmation (Switchboard will create a Plane API token in the person's name,
visible and deletable in their Plane settings), then asks the broker for a token for the **email
the person signed in with** (never one they type). Switchboard checks the token against Plane like a
pasted one (same account, access to `PLANE_WORKSPACE`), stores it encrypted, and keeps the broker's
token id. Disconnect, reconnect, or pasting a token over it revokes the broker token; if the broker
is down, disconnect still removes it from Switchboard and says so. A broker token that Plane rejects,
or that expires within 14 days, shows **Reconnect**. Each connect, failure and disconnect is audited;
the token never is.

The broker must not be reachable from outside: put it on a private network shared only with
Switchboard, and give it a random secret of at least 32 characters. Its contract, for anyone who
wants to implement one (JSON bodies, every route but `/healthz` needs
`Authorization: Bearer <PLANE_TOKEN_BROKER_SECRET>`, compared in constant time):

| Request | Response |
|---|---|
| `POST /tokens` `{"email": "...", "label": "Switchboard", "expires_in_days": 180}` | `201 {"token": "...", "id": "...", "expires_at": "<ISO 8601>"}` for the active, non-bot Plane user with that email (case-insensitive) who is an active member of the workspace. Cap the expiry (e.g. 365 days). |
| `DELETE /tokens/<id>` `{"email": "..."}` | `200` when that user's token, made by the broker, is revoked, also when it already was (idempotent). `404 {"error": "token_not_found"}` when there is no such token. |
| `GET /healthz` | `200`, no secret, no data |

Refusals are `4xx {"error": "<reason>"}`; Switchboard explains `user_not_found`, `user_inactive`,
`user_is_bot` and `not_workspace_member` to the person and offers the personal-token path; anything
else (`unauthorized`, `invalid_request`, a 5xx, a timeout) reads as "unavailable". Revoke the way
Plane's own UI does (Plane soft-deletes API tokens), and mark the broker's tokens (for example in
the description) so it never revokes a token the person made themselves. Log every create, revoke
and refusal, never the token.

### Microsoft 365 mail (optional)

Register a single-tenant app in Microsoft Entra. Add a **Web** redirect URI of
`<PUBLIC_URL>/auth/microsoft/callback`. Use the client secret **value**. The
[authorization code flow](https://learn.microsoft.com/en-us/entra/identity-platform/v2-oauth2-auth-code-flow)
uses S256 PKCE and requests only `openid email offline_access User.Read Mail.Read`.
Configure delegated permissions only. Grant admin consent if the directory restricts user consent.

Each person chooses **Connect** on the Microsoft row in Connections. Their Microsoft mail address
(or user principal name if mail is absent) must match their Switchboard email. Disconnecting
deletes the local grant. To remove consent too, revoke it in Microsoft.

`mail_search` returns up to 25 messages from all folders or a specified Graph folder. With text
it uses [Graph `$search`](https://learn.microsoft.com/en-us/graph/search-query-parameter) and
expresses sender and received dates in the same KQL query. For `query: ""` it uses OData
`$filter` for the supplied criteria, or lists recent mail if there are none. Dates are
`YYYY-MM-DD`, inclusive for `after` and exclusive for `before`. The two modes never combine
`$search` and `$filter`. Use a result ID with `mail_read` for headers, up to 12,000 characters of
plain text, attachment names and sizes, and a link to the message.

### GitHub OAuth App (optional)

For teams whose repositories live on GitHub. Create an OAuth App (not a GitHub App) under the
organization that owns the repositories (Organization settings → Developer settings → OAuth Apps →
New OAuth App), so its owners see it as their own:

- Application name: `Switchboard`.
- Homepage URL: the public origin, e.g. `https://switchboard.example.com`.
- Authorization callback URL: `https://<switchboard host>/auth/github/callback` (the public origin,
  `PUBLIC_URL` when set).
- Enable Device Flow: off.

Generate a client secret, then set `GITHUB_CLIENT_ID`, `GITHUB_CLIENT_SECRET` and `GITHUB_OWNERS`.
Switchboard requests the `repo` scope (see `docs/SECURITY.md`). If an organization restricts
OAuth App access, an owner approves Switchboard once (Organization settings → Third-party access →
OAuth application policy); people can request it from their own GitHub settings, and the tools
link there when GitHub denies access to the repository. Each person connects GitHub on the
Connections page. Disconnecting revokes Switchboard's grant in GitHub.

After a GitHub owner is renamed, keep the old name in `GITHUB_OWNERS` alongside the new one.
This keeps bare references such as `acme-old/widgets` routed to GitHub, where Switchboard can
find the repository's current name. GitHub URLs and `github:` references route by themselves.

### Forgejo webhook for CI watches

Optional; it makes `watch_ci` notices arrive within seconds instead of minutes. In Forgejo, add a
system webhook (Site administration → Integrations → System webhooks) or one per organization
(Settings → Webhooks), of type **Forgejo**:

- Target URL: `https://<switchboard host>/hooks/forgejo`, method POST.
- POST content type: `application/json` (form-encoded payloads are refused).
- Secret: the value of `FORGEJO_WEBHOOK_SECRET`.
- Trigger on: **Custom events…**, then under **Action Run events** tick **Failure** and
  **Success** (**Recover** may be ticked too; Forgejo 16 doesn't send it). Nothing else is needed.
- Active: on.

`/hooks/forgejo` must be reachable from Forgejo. It isn't under `/admin` or `/dev`, so the usual
proxy rules already let it through.

### DocuSeal sign-off pilot (optional)

`request_signoff` and `/signoffs/new?task=PROJ-123` email a single signer about a Plane task.
Add `Solicitante: Example Requester <ana@example.com>` to the task description to set the default
signer. The label also accepts `Requester:`, and the value can be a bare email or a
`mailto:` link. When different requester emails are listed, choose a signer explicitly.
The web form prefills the requester and lets you edit both fields. In the tool, pass `signer_email`
to choose a different signer. The Plane request comment records how the signer was chosen.
The PDF names the task, its scope version and the SHA-256 of the frozen title and description.
`task_status` shows the current requester, flags signers with a different email and compares each
completed signature to the current Plane scope. It also reports when an outcome label was
unavailable in the task's project.

By default, the PDF summary uses the description before the first section, excluding the
requester line. Start each section with a label followed by a colon. Use `Criterios de aceptación`
or `Acceptance criteria`, `Fuera de alcance` or `Out of scope`, and `Riesgos`,
`Riesgos y efectos conocidos` or `Risks`. The 8 pt PDF fields have character budgets of 120 for
title, 600 for summary, 900 for criteria, and 450 each for exclusions and risks. These limits
also apply to supplied text. Shortened fields include a note in the section language that points
readers to the full task. The hash covers the complete title and description.

| Variable | Value |
|---|---|
| `DOCUSEAL_URL` | Instance base URL, for example `https://sign.example.com` |
| `DOCUSEAL_API_KEY`, `DOCUSEAL_TEMPLATE_ID` | DocuSeal API key and numeric ID of the existing one-signer template |
| `DOCUSEAL_WEBHOOK_HEADER`, `DOCUSEAL_WEBHOOK_SECRET` | Shared header name and value, for example `X-Signoff-Secret` and a generated secret |
| `DOCUSEAL_FIELD_MAP` | JSON object mapping Switchboard keys to exact DocuSeal field names |
| `DOCUSEAL_EXPIRY_DAYS` | Pending request lifetime in days, default 14 |
| `DOCUSEAL_LABEL_SIGNED`, `DOCUSEAL_LABEL_CHANGES_REQUESTED`, `DOCUSEAL_LABEL_REJECTED`, `DOCUSEAL_LABEL_EXPIRED` | Plane label names. Defaults are `Signed by requester`, `Changes requested`, `Signature rejected`, `Signature not answered`. Create these as project labels where wanted. A missing label is skipped |
| `SIGNOFF_COMMENT_LOCALE` | Optional language for all Plane sign-off comments (`es` or `en`). An unset or unsupported value uses the app's default Gettext locale. Unsupported values log a warning |

Leave the DocuSeal variables unset to keep the pilot off. On the template, give one role a
required signature field and the mapped PDF text fields below. Make the hash field wide enough
for all 64 hex characters. Switchboard fills the nine scope fields as read-only. Add a required
decision choice. Switchboard accepts `Approved`, `Approved with changes`, `Changes requested`
and `Rejected` in English, and `Aprobado`, `Aprobado con cambios`, `Cambios solicitados` and
`Rechazado` in Spanish. Matching ignores case, accents and surrounding whitespace. Add a
comment field required when the signer requests changes or rejects the scope. The last two
mappings default to `Decision` and `Decision comment` if omitted.

```json
{
  "task_id": "Task ID",
  "title": "Task title",
  "summary": "Summary",
  "criteria": "Acceptance criteria",
  "out_of_scope": "Out of scope",
  "risks": "Risks",
  "link": "Task link",
  "hash": "Scope SHA-256",
  "version": "Scope version",
  "decision": "Decision",
  "decision_comment": "Decision comment"
}
```

In DocuSeal, set a JSON webhook to `https://switchboard.example.com/hooks/docuseal` (POST) and
configure the header named by `DOCUSEAL_WEBHOOK_HEADER` with the value of `DOCUSEAL_WEBHOOK_SECRET`.
Select `submission.completed`, `form.completed`, and `form.declined` if offered. Enable
`submission.created`, `submission.expired` and `submission.archived` if offered to pick up pending
manual submissions and terminal events sooner. Keep the template and field mapping stable while
requests are pending. [DocuSeal API reference](https://www.docuseal.com/docs/api)

Switchboard re-reads the submission on every supported webhook and checks pending submissions
every five minutes. It posts the request and decision comments to Plane using the requester's linked
Plane key and the configured comment language. The Rocket.Chat bot sends the requester a direct
message in their own language using the same recipient check as watch notices. Switchboard tracks manual
submissions when the task ID is filled in. For scope freshness, enter the hash and version on the document
before sending it. Manual submissions have no Switchboard requester to perform the follow-up writes.

## Publication checks

Install Python 3 and Gitleaks v8 with the `git` subcommand. Configure each clone with paths to the private denylist (one case-insensitive regular expression per line) and the development environment file (literal shell assignments). Keep both files outside the checkout.

```sh
git config switchboard.denylist /private/path/to/denylist
git config switchboard.privateEnv /private/path/to/environment
git config core.hooksPath .githooks
```

## Documentation

- [Client protocols and OAuth behavior](docs/CLIENTS.md)
- [Architecture, authentication and upstream adapters](docs/ARCHITECTURE.md)
- [Threat model and known limitations](docs/SECURITY.md)
- [Tool and workflow reference](docs/TOOLS.md)
- [Contributor guidelines](AGENTS.md)
- [AGPL license](LICENSE)
