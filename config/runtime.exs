import Config

# config/runtime.exs is executed for all environments, including
# during releases. It is executed after compilation and before the
# system starts, so it is typically used to load production configuration
# and secrets from environment variables or elsewhere. Do not define
# any compile-time configuration in here, as it won't be applied.
# The block below contains prod specific runtime configuration.

# ## Using releases
#
# If you use `mix release`, you need to explicitly enable the server
# by passing the PHX_SERVER=true when you start it:
#
#     PHX_SERVER=true bin/switchboard start
#
# Alternatively, you can use `mix phx.gen.release` to generate a `bin/server`
# script that automatically sets the env var above.
if System.get_env("PHX_SERVER") do
  config :switchboard, SwitchboardWeb.Endpoint, server: true
end

config :switchboard, SwitchboardWeb.Endpoint,
  http: [port: String.to_integer(System.get_env("PORT", "4000"))]

if public_url = System.get_env("PUBLIC_URL") do
  config :switchboard, :public_url, public_url
end

# Comma-separated lists from the environment.
list_env = fn name ->
  case System.get_env(name) do
    nil -> nil
    value -> value |> String.split(",", trim: true) |> Enum.map(&String.trim/1)
  end
end

if key = System.get_env("CLOAK_KEY") do
  config :switchboard, Switchboard.Vault,
    key: key,
    retired_keys: list_env.("CLOAK_RETIRED_KEYS") || []
end

accounts =
  [
    allowed_forgejo_orgs: list_env.("ALLOWED_FORGEJO_ORGS"),
    allowed_forgejo_teams: list_env.("ALLOWED_FORGEJO_TEAMS"),
    admin_usernames: list_env.("ADMIN_USERNAMES")
  ]
  |> Enum.reject(fn {_k, v} -> is_nil(v) end)

if accounts != [], do: config(:switchboard, Switchboard.Accounts, accounts)

# CIDRs of the reverse proxy (X-Forwarded-For is trusted only from these), and optionally the
# networks allowed to reach /admin and /dev (on top of any restriction in the reverse proxy).
if proxies = list_env.("TRUSTED_PROXIES"), do: config(:switchboard, :trusted_proxies, proxies)
if networks = list_env.("ADMIN_NETWORKS"), do: config(:switchboard, :admin_networks, networks)

# Shared secret of the Forgejo webhook (POST /hooks/forgejo). Optional: without it the endpoint
# refuses every request and watches rely on polling.
if secret = System.get_env("FORGEJO_WEBHOOK_SECRET") do
  if secret != "", do: config(:switchboard, :forgejo_webhook_secret, secret)
end

# Optional DocuSeal pilot. An incomplete configuration leaves sign-offs disabled.
if config_env() != :test do
  if url = System.get_env("DOCUSEAL_URL") do
    config :switchboard, Switchboard.Upstreams, docuseal: [url: url]
  end

  config :switchboard, Switchboard.DocuSeal,
    api_key: System.get_env("DOCUSEAL_API_KEY"),
    template_id: System.get_env("DOCUSEAL_TEMPLATE_ID"),
    webhook_header: System.get_env("DOCUSEAL_WEBHOOK_HEADER"),
    webhook_secret: System.get_env("DOCUSEAL_WEBHOOK_SECRET"),
    field_map: System.get_env("DOCUSEAL_FIELD_MAP"),
    expiry_days: System.get_env("DOCUSEAL_EXPIRY_DAYS"),
    labels: %{
      "signed" => System.get_env("DOCUSEAL_LABEL_SIGNED"),
      "changes_requested" => System.get_env("DOCUSEAL_LABEL_CHANGES_REQUESTED"),
      "rejected" => System.get_env("DOCUSEAL_LABEL_REJECTED"),
      "expired" => System.get_env("DOCUSEAL_LABEL_EXPIRED")
    }
end

case System.get_env("SIGNOFF_COMMENT_LOCALE") do
  locale when locale in [nil, ""] ->
    :ok

  locale ->
    if locale in Gettext.known_locales(SwitchboardWeb.Gettext) do
      config :switchboard, :signoff_comment_locale, locale
    else
      IO.warn(
        "Unknown SIGNOFF_COMMENT_LOCALE #{inspect(locale)}. Using the default Gettext locale.",
        []
      )
    end
end

if days = System.get_env("AUDIT_RETENTION_DAYS") do
  config :switchboard, Switchboard.Audit, retention_days: String.to_integer(days)
end

# Calls a minute per Rocket.Chat REST route that Switchboard makes with people's own tokens, all
# of them together (Rocket.Chat rate-limits per route and client IP). Default 8, under
# Rocket.Chat's default of 10; raise it when the server's limit is raised. Any environment.
case System.get_env("ROCKETCHAT_ROUTE_BUDGET") do
  value when value in [nil, ""] ->
    :ok

  value ->
    case Integer.parse(String.trim(value)) do
      {n, ""} when n > 0 ->
        config :switchboard, Switchboard.Upstreams, rocketchat: [route_budget: n]

      _ ->
        raise "ROCKETCHAT_ROUTE_BUDGET must be a positive integer (calls a minute per route)"
    end
end

# GitHub (optional; development and production): an OAuth App per deployment, and the owners
# whose repositories live on GitHub. Without the client id and secret, GitHub is off: no
# connection, and `owner/repo` always means Forgejo. GITHUB_ENTERPRISE_URL is for GitHub
# Enterprise Server (the API is then <url>/api/v3). Not read in tests: CI runners on GitHub
# Actions set GITHUB_* variables of their own. (Don't name one GITHUB_API_URL or
# GITHUB_SERVER_URL: Actions sets those.)
if config_env() != :test do
  github =
    [
      client_id: System.get_env("GITHUB_CLIENT_ID"),
      client_secret: System.get_env("GITHUB_CLIENT_SECRET"),
      owners: list_env.("GITHUB_OWNERS"),
      url: System.get_env("GITHUB_ENTERPRISE_URL")
    ]
    |> Enum.reject(fn {_k, v} -> v in [nil, "", []] end)

  if github != [], do: config(:switchboard, Switchboard.GitHub, github)
end

# Optional confidential OAuth apps for the person's upstream connections.
if config_env() != :test do
  config :switchboard, Switchboard.Upstreams,
    microsoft: [
      tenant_id: System.get_env("MICROSOFT_TENANT_ID"),
      oauth_client_id: System.get_env("MICROSOFT_CLIENT_ID"),
      oauth_client_secret: System.get_env("MICROSOFT_CLIENT_SECRET")
    ]

  for {system, prefix} <- [
        outline: "OUTLINE_OAUTH",
        rocketchat: "ROCKETCHAT_OAUTH",
        argus: "ARGUS_OAUTH"
      ],
      id = System.get_env(prefix <> "_CLIENT_ID"),
      secret = System.get_env(prefix <> "_CLIENT_SECRET"),
      id not in [nil, ""],
      secret not in [nil, ""] do
    config :switchboard, Switchboard.Upstreams, [
      {system, [oauth_client_id: id, oauth_client_secret: secret]}
    ]
  end
end

# Optional Plane token broker (README "Plane token broker"): one-button Plane connections. Both
# variables or neither; without them Plane links only with a pasted personal token.
if config_env() != :test do
  broker = Enum.map(~w(PLANE_TOKEN_BROKER_URL PLANE_TOKEN_BROKER_SECRET), &System.get_env/1)

  case Enum.reject(broker, &(&1 in [nil, ""])) do
    [] ->
      :ok

    [_url, secret] when byte_size(secret) < 32 ->
      raise "PLANE_TOKEN_BROKER_SECRET must be at least 32 characters."

    [url, secret] ->
      config :switchboard, Switchboard.Upstreams, plane_broker: [url: url, secret: secret]

    _ ->
      raise "Set both PLANE_TOKEN_BROKER_URL and PLANE_TOKEN_BROKER_SECRET, or neither."
  end
end

# Upstreams from the environment. In production every one is required (below); in development
# they override the placeholders in dev.exs. (Config deep-merges keyword lists.)
if config_env() == :dev do
  upstream_env = [
    plane: [url: "PLANE_URL", workspace: "PLANE_WORKSPACE"],
    argus: [url: "ARGUS_URL"],
    outline: [url: "OUTLINE_URL"],
    rocketchat: [
      url: "ROCKETCHAT_URL",
      bot_user_id: "ROCKETCHAT_BOT_USER_ID",
      bot_token: "ROCKETCHAT_BOT_TOKEN"
    ],
    releases: [url: "RELEASES_URL", token: "RELEASES_TOKEN"]
  ]

  overrides =
    for {system, keys} <- upstream_env,
        values = for({key, var} <- keys, (v = System.get_env(var)) not in [nil, ""], do: {key, v}),
        values != [],
        do: {system, values}

  if overrides != [], do: config(:switchboard, Switchboard.Upstreams, overrides)

  # Development signs in against the built-in fake Forgejo, unless a real Forgejo OAuth app is
  # configured with these three.
  forgejo = Enum.map(~w(FORGEJO_URL FORGEJO_CLIENT_ID FORGEJO_CLIENT_SECRET), &System.get_env/1)

  if Enum.all?(forgejo, &(&1 not in [nil, ""])) do
    [url, client_id, client_secret] = forgejo

    config :switchboard, Switchboard.Forgejo,
      url: url,
      client_id: client_id,
      client_secret: client_secret
  end
end

if config_env() == :dev do
  # Reload browser tabs when matching files change.
  config :switchboard, SwitchboardWeb.Endpoint,
    live_reload: [
      web_console_logger: true,
      patterns: [
        # Static assets, except user uploads
        ~r"priv/static/(?!uploads/).*\.(js|css|png|jpeg|jpg|gif|svg)$"E,
        # Gettext translations
        ~r"priv/gettext/.*\.po$"E,
        # Router, Controllers, LiveViews and LiveComponents
        ~r"lib/switchboard_web/router\.ex$"E,
        ~r"lib/switchboard_web/(controllers|live|components)/.*\.(ex|heex)$"E
      ]
    ]
end

if config_env() == :prod do
  # Every deployment-specific value comes from the environment, with no defaults. Boot stops with
  # one message listing everything that is missing.
  required = ~w(
    DATABASE_URL SECRET_KEY_BASE PHX_HOST CLOAK_KEY
    FORGEJO_URL FORGEJO_CLIENT_ID FORGEJO_CLIENT_SECRET ADMIN_USERNAMES
    PLANE_URL PLANE_WORKSPACE ARGUS_URL OUTLINE_URL ROCKETCHAT_URL
    ROCKETCHAT_BOT_USER_ID ROCKETCHAT_BOT_TOKEN RELEASES_URL RELEASES_TOKEN
  )

  missing = Enum.filter(required, &(System.get_env(&1) in [nil, ""]))

  missing =
    if list_env.("ALLOWED_FORGEJO_ORGS") in [nil, []] and
         list_env.("ALLOWED_FORGEJO_TEAMS") in [nil, []],
       do: missing ++ ["ALLOWED_FORGEJO_ORGS or ALLOWED_FORGEJO_TEAMS"],
       else: missing

  if missing != [] do
    raise """
    Switchboard can't start: these environment variables are missing or empty:

    #{Enum.map_join(missing, "\n", &("  - " <> &1))}

    See the README ("Configuration") for what each one is.
    """
  end

  env = &System.fetch_env!/1
  host = env.("PHX_HOST")
  maybe_ipv6 = if System.get_env("ECTO_IPV6") in ~w(true 1), do: [:inet6], else: []

  config :switchboard, Switchboard.Repo,
    url: env.("DATABASE_URL"),
    pool_size: String.to_integer(System.get_env("POOL_SIZE") || "10"),
    socket_options: maybe_ipv6

  config :switchboard, :dns_cluster_query, System.get_env("DNS_CLUSTER_QUERY")
  config :switchboard, :public_url, System.get_env("PUBLIC_URL") || "https://#{host}"

  config :switchboard, Switchboard.Forgejo,
    url: env.("FORGEJO_URL"),
    client_id: env.("FORGEJO_CLIENT_ID"),
    client_secret: env.("FORGEJO_CLIENT_SECRET")

  config :switchboard, Switchboard.Upstreams,
    plane: [url: env.("PLANE_URL"), workspace: env.("PLANE_WORKSPACE")],
    argus: [url: env.("ARGUS_URL")],
    outline: [url: env.("OUTLINE_URL")],
    rocketchat: [
      url: env.("ROCKETCHAT_URL"),
      bot_user_id: env.("ROCKETCHAT_BOT_USER_ID"),
      bot_token: env.("ROCKETCHAT_BOT_TOKEN")
    ],
    releases: [url: env.("RELEASES_URL"), token: env.("RELEASES_TOKEN")]

  # Optional CIDRs (besides the container's own loopback check) that may call /healthz.
  if networks = list_env.("HEALTH_NETWORKS"), do: config(:switchboard, :health_networks, networks)

  config :switchboard, SwitchboardWeb.Endpoint,
    url: [host: host, port: 443, scheme: "https"],
    # Bind on all interfaces (IPv4 and IPv6) inside the container.
    http: [ip: {0, 0, 0, 0, 0, 0, 0, 0}],
    secret_key_base: env.("SECRET_KEY_BASE")
end
