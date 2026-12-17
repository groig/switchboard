defmodule Switchboard.Connections do
  @moduledoc """
  Each person's upstream credentials (the "Connections" page).

  Secrets are encrypted at rest (`Switchboard.Vault`). They are read only here, handed only to
  upstream adapters, and never logged, rendered or put in a tool result. Linking a key tests it
  first and records who it belongs to, so the page can warn when it isn't the person's own
  (matched by email, case-insensitive; by username when the upstream reports no email).

  Connection kinds: `personal` (a pasted key), `oauth` (an upstream OAuth grant) and `broker`
  (a Plane token made for the person by the optional token broker, `Switchboard.Plane.Broker`;
  the secret also records the token's broker id and email so disconnecting can revoke it).
  """
  import Ecto.Query

  alias Switchboard.Accounts.User
  alias Switchboard.Connections.{Connection, OAuthClient, OAuthCredential}
  alias Switchboard.Forgejo.Login
  alias Switchboard.Plane.Broker
  alias Switchboard.{Audit, Repo, Scope, Upstreams}

  require Logger

  # Refresh rotating upstream tokens when it has less than this left.
  @refresh_margin 120

  # Ask people to reconnect a broker-made Plane token this long before it expires.
  @broker_reconnect_days 14

  @metadata ~w(system kind status identity identity_matches last_error last_tested_at expires_at)a

  def subscribe(user_id), do: Phoenix.PubSub.subscribe(Switchboard.PubSub, topic(user_id))
  defp topic(user_id), do: "connections:user:" <> user_id

  defp changed(user_id, system) do
    Phoenix.PubSub.broadcast(Switchboard.PubSub, topic(user_id), {:connection_changed, system})
  end

  @doc "The person's connection metadata by system."
  def list(%Scope{user: user}) do
    from(c in Connection, where: c.user_id == ^user.id, select: map(c, ^@metadata))
    |> Repo.all()
    |> Map.new(&{&1.system, &1})
  end

  def get(%User{} = user, system), do: Repo.get_by(Connection, user_id: user.id, system: system)

  @doc """
  Links (or replaces) a credential: validates the fields, tests it upstream, then stores it.

  A rejected credential is not stored. When the upstream can't be reached the credential is
  stored as untested, so an outage doesn't block linking.
  """
  def link(%Scope{user: user} = scope, system, params) when is_map(params) do
    with {:ok, mod} <- fetch_linkable(system),
         {:ok, secret} <- secret_from_params(mod, params) do
      case mod.whoami(secret) do
        {:ok, identity} ->
          store(user, system, secret, tested(user, identity))
          |> audited(scope, "connection.linked", system)

        {:error, :unauthorized} ->
          {:error, :rejected}

        {:error, :invalid_format} ->
          {:error, :invalid_format}

        {:error, reason} ->
          Logger.warning("#{system} key test failed: #{error_text(reason)}")

          store(user, system, secret, %{status: "untested", last_error: error_text(reason)})
          |> audited(scope, "connection.linked", system)
      end
    end
  end

  @doc "Checks a pasted Plane key against the person and the configured workspace."
  def validate_plane(%Scope{user: user}, params) do
    with {:ok, _secret, identity} <- verified_plane(user, params), do: {:ok, identity}
  end

  @doc "Saves a Plane key after verifying the exact submitted token."
  def link_plane(%Scope{user: user} = scope, params) do
    with {:ok, secret, identity} <- verified_plane(user, params) do
      store(user, "plane", secret, tested(user, identity))
      |> audited(scope, "connection.linked", "plane")
    end
  end

  defp verified_plane(user, params) do
    with {:ok, secret} <- secret_from_params(Switchboard.Upstreams.Plane, params),
         {:ok, me} when is_map(me) <- Switchboard.Plane.me(secret, user.id),
         identity = Switchboard.Upstreams.Plane.identity(me),
         true <- identity_matches(user, identity) == true || {:error, :identity_mismatch},
         :ok <- Switchboard.Plane.workspace_access(secret) do
      {:ok, secret, identity}
    else
      {:error, :unauthorized} -> {:error, :rejected}
      {:ok, _} -> {:error, :unexpected_response}
      {:error, _} = error -> error
    end
  end

  @doc "Whether Plane can be connected with one button (a token broker is configured)."
  def plane_broker?, do: Broker.configured?()

  @doc """
  Connects Plane through the token broker: asks it for a Plane API token for the email the
  person signed in with (never an email they type), verifies the token against Plane like a
  pasted one, and stores it encrypted with the broker's token id. A token that fails the check
  is revoked again. Replaces (and revokes) an earlier broker-made token.
  """
  def connect_plane(%Scope{user: user} = scope) do
    result =
      cond do
        not Broker.configured?() -> {:error, :not_configured}
        not present?(user.email) -> {:error, :no_email}
        true -> broker_connect(user, String.trim(user.email))
      end

    case result do
      {:ok, conn} ->
        changed(user.id, "plane")

        Audit.log_web(scope, "connection.linked", %{
          system: "plane",
          status: conn.status,
          via: "broker"
        })

        result

      {:error, reason} ->
        Audit.log_web(scope, "connection.broker_failed", %{system: "plane"},
          outcome: "error",
          error: reason
        )

        result
    end
  end

  defp broker_connect(user, email) do
    with {:ok, made} <- Broker.create(email) do
      secret = %{"token" => made.token, "broker_token_id" => made.id, "broker_email" => email}

      stored =
        with {:ok, _secret, identity} <- verified_plane(user, %{"token" => made.token}) do
          attrs =
            Map.merge(tested(user, identity), %{kind: "broker", expires_at: made.expires_at})

          store(user, "plane", secret, attrs)
        end

      case stored do
        {:ok, _conn} = ok ->
          ok

        {:error, reason} ->
          Broker.revoke(email, made.id)

          {:error,
           if(reason == :wrong_workspace, do: :not_workspace_member, else: :token_check_failed)}
      end
    end
  end

  @doc """
  Whether a broker-made connection should be reconnected now: Plane rejected it, or it expires
  within #{@broker_reconnect_days} days.
  """
  def reconnect_soon?(%{kind: "broker", status: "needs_reconnect"}), do: true

  def reconnect_soon?(%{kind: "broker", expires_at: %DateTime{} = at}),
    do: DateTime.diff(at, DateTime.utc_now(), :day) < @broker_reconnect_days

  def reconnect_soon?(_connection), do: false

  @doc """
  Called when Plane answers 401 to a broker-made token: marks that connection for reconnection
  (only if it still holds the same token).
  """
  def plane_rejected(%{"connection_id" => id, "token" => token}) when is_binary(id) do
    Repo.transact(fn ->
      case Repo.one(from c in Connection, where: c.id == ^id, lock: "FOR UPDATE") do
        %Connection{kind: "broker", secret: %{"token" => ^token}} = conn ->
          conn
          |> Ecto.Changeset.change(status: "needs_reconnect", last_error: "rejected by Plane")
          |> Repo.update()

        _ ->
          {:error, :connection_changed}
      end
    end)
    |> case do
      {:ok, conn} -> changed(conn.user_id, "plane")
      _ -> :ok
    end

    :ok
  end

  def plane_rejected(_cred), do: :ok

  defp fetch_linkable("forgejo"), do: {:error, :not_linkable}
  # These connections require browser authorization.
  defp fetch_linkable("microsoft"), do: {:error, :not_linkable}
  defp fetch_linkable("github"), do: {:error, :not_linkable}

  defp fetch_linkable(system) do
    case Upstreams.fetch(system) do
      {:ok, mod} -> {:ok, mod}
      :error -> {:error, :unknown_system}
    end
  end

  defp secret_from_params(mod, params) do
    fields = for %{name: name} <- mod.fields(), do: {name, params[name]}

    if Enum.all?(fields, fn {_name, value} ->
         is_binary(value) and byte_size(value) <= 512 and String.trim(value) != ""
       end) do
      {:ok, Map.new(fields, fn {name, value} -> {name, String.trim(value)} end)}
    else
      {:error, :missing_fields}
    end
  end

  # Systems whose earlier credential may be revocable when it is replaced.
  defp store(user, system, secret, attrs) do
    if OAuthClient.supports?(system) or system == "plane" do
      Repo.transact(fn ->
        lock_slot(user.id, system)
        previous = locked_connection(user.id, system)

        with {:ok, updated} <- save_connection(previous, user, system, secret, attrs) do
          if previous && previous.kind in ["oauth", "broker"], do: revoke(previous)
          {:ok, updated}
        end
      end)
    else
      save_connection(get(user, system), user, system, secret, attrs)
    end
  end

  # A slot can be empty when two callbacks or a token replacement arrive together.
  defp lock_slot(user_id, system) do
    Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [
      "connection/#{user_id}/#{system}"
    ])
  end

  defp locked_connection(user_id, system) do
    Repo.one(
      from c in Connection,
        where: c.user_id == ^user_id and c.system == ^system,
        lock: "FOR UPDATE"
    )
  end

  defp save_connection(connection, user, system, secret, attrs) do
    now = DateTime.utc_now(:second)
    connection = connection || %Connection{user_id: user.id, system: system}

    defaults = %{
      kind: "personal",
      secret: secret,
      identity: %{},
      identity_matches: nil,
      last_error: nil,
      last_tested_at: now,
      expires_at: nil
    }

    connection
    |> Ecto.Changeset.change(Map.merge(defaults, attrs))
    |> Repo.insert_or_update()
  end

  defp tested(user, identity) do
    %{
      status: "ok",
      identity: identity,
      identity_matches: identity_matches(user, identity),
      last_error: nil
    }
  end

  @doc """
  Whether an upstream identity is the person's own: same email (case-insensitive), or the same
  username when the upstream reports no email. `nil` when there is nothing to compare.
  """
  def identity_matches(%User{} = user, identity) do
    email = identity["email"]
    username = identity["username"]

    cond do
      present?(email) and present?(user.email) -> eq?(email, user.email)
      present?(username) -> eq?(username, user.username)
      true -> nil
    end
  end

  defp present?(s), do: is_binary(s) and s != ""
  defp eq?(a, b), do: String.downcase(String.trim(a)) == String.downcase(String.trim(b))

  @doc "Tests a stored credential again and records the result."
  def test(%Scope{user: user} = scope, system) do
    with %Connection{} = conn <- get(user, system) || {:error, :not_connected},
         {:ok, mod} <- Upstreams.fetch(system) |> ok_or(:unknown_system),
         {:ok, secret} <- current_secret(user, conn) do
      now = DateTime.utc_now(:second)

      attrs =
        case mod.whoami(secret) do
          # Authorized in the person's own browser: theirs, whatever the username there.
          {:ok, identity} when system == "github" ->
            %{tested(user, identity) | identity_matches: true}

          {:ok, identity} ->
            attrs = tested(user, identity)

            if (is_struct(secret, OAuthCredential) or conn.kind == "broker") and
                 attrs.identity_matches != true,
               do: %{attrs | status: "needs_reconnect", last_error: "identity mismatch"},
               else: attrs

          {:error, :unauthorized} when conn.kind == "broker" ->
            %{status: "needs_reconnect", last_error: "rejected by Plane"}

          {:error, :needs_reconnect} ->
            %{status: "needs_reconnect", last_error: "authorization expired"}

          {:error, :unauthorized} ->
            %{status: "rejected", last_error: "rejected"}

          {:error, reason} ->
            %{status: "error", last_error: error_text(reason)}
        end

      result = save_test(conn, secret, Map.put(attrs, :last_tested_at, now))

      with {:ok, _} <- result do
        changed(user.id, system)
        Audit.log_web(scope, "connection.tested", %{system: system, status: attrs.status})
        result
      end
    end
  end

  # Only update the key that was tested. The network call runs outside the lock.
  defp save_test(%Connection{id: id, system: system}, tested_secret, attrs) do
    Repo.transact(fn ->
      current = Repo.one(from(c in Connection, where: c.id == ^id, lock: "FOR UPDATE"))

      case current do
        %Connection{kind: "oauth", secret: %{"grant_id" => grant_id}} ->
          case tested_secret do
            %OAuthCredential{grant_id: ^grant_id} when current.status != "needs_reconnect" ->
              current |> Ecto.Changeset.change(attrs) |> Repo.update()

            _ ->
              {:error, :needs_reconnect}
          end

        %Connection{secret: ^tested_secret} ->
          current |> Ecto.Changeset.change(attrs) |> Repo.update()

        %Connection{secret: %{"access_token" => token}} when system == "forgejo" ->
          if token == tested_secret["access_token"],
            do: current |> Ecto.Changeset.change(attrs) |> Repo.update(),
            else: {:error, :connection_changed}

        _ ->
          {:error, :connection_changed}
      end
    end)
  end

  defp current_secret(user, %Connection{system: "forgejo"}) do
    with {:ok, token} <- forgejo_token(user), do: {:ok, %{"access_token" => token}}
  end

  defp current_secret(_user, %Connection{kind: "oauth", secret: %{"grant_id" => _}} = connection),
    do: oauth_credential(connection)

  defp current_secret(_user, %Connection{secret: secret}), do: {:ok, secret}

  defp ok_or({:ok, v}, _), do: {:ok, v}
  defp ok_or(:error, reason), do: {:error, reason}

  @doc "Removes the connection and asks the provider to revoke the grant when it supports revocation."
  def unlink(%Scope{}, "forgejo"), do: {:error, :not_linkable}

  def unlink(%Scope{user: user} = scope, system) do
    Repo.transact(fn ->
      if OAuthClient.supports?(system), do: lock_slot(user.id, system)

      case locked_connection(user.id, system) do
        nil ->
          {:ok, :missing}

        connection ->
          revoked = revoke(connection)
          Repo.delete!(connection)
          {:ok, revoked}
      end
    end)
    |> case do
      {:ok, :missing} ->
        :ok

      {:ok, result} ->
        changed(user.id, system)
        args = %{system: system}
        args = if result == :personal, do: args, else: Map.put(args, :revoked, result == :ok)
        Audit.log_web(scope, "connection.unlinked", args)

        case result do
          :unsupported -> {:ok, :revocation_unsupported}
          {:error, _} -> {:ok, :not_revoked}
          _ -> :ok
        end
    end
  end

  defp revoke(%Connection{system: "github", secret: %{"access_token" => token}}),
    do: Switchboard.GitHub.Login.revoke(token)

  defp revoke(%Connection{
         kind: "broker",
         secret: %{"broker_token_id" => id, "broker_email" => email}
       }),
       do: Broker.revoke(email, id)

  defp revoke(%Connection{kind: "oauth", system: system, secret: secret}) do
    with {:ok, provider} <- OAuthClient.fetch(system), do: OAuthClient.revoke(provider, secret)
  end

  defp revoke(_connection), do: :personal

  @doc "The person's credential for an upstream adapter, or an opaque OAuth grant reference."
  def credential(%User{} = user, system) when system != "forgejo" do
    case get(user, system) do
      %Connection{kind: "oauth", secret: %{"grant_id" => _}} = connection ->
        oauth_credential(connection)

      %Connection{system: system, kind: "oauth"} when system != "github" ->
        {:error, :needs_reconnect}

      %Connection{kind: "broker"} = connection ->
        broker_credential(connection)

      %Connection{status: "rejected"} ->
        {:error, :rejected}

      %Connection{system: "rocketchat", id: id, secret: secret} ->
        {:ok, Map.put(secret, "connection_id", id)}

      %Connection{secret: secret} ->
        {:ok, secret}

      nil ->
        {:error, :not_connected}
    end
  end

  # The connection id lets `Switchboard.Plane` report a 401 (`plane_rejected/1`).
  defp broker_credential(%Connection{status: status})
       when status in ["needs_reconnect", "rejected"],
       do: {:error, :needs_reconnect}

  defp broker_credential(%Connection{secret: secret, expires_at: at} = conn) do
    if at && DateTime.compare(at, DateTime.utc_now()) != :gt,
      do: {:error, :needs_reconnect},
      else: {:ok, Map.put(secret, "connection_id", conn.id)}
  end

  defp oauth_credential(%Connection{status: status, identity_matches: true} = conn)
       when status not in ["needs_reconnect", "rejected"] do
    if OAuthClient.connect_path(conn.system) do
      {:ok,
       %OAuthCredential{
         connection_id: conn.id,
         grant_id: conn.secret["grant_id"],
         system: conn.system,
         subject: conn.identity["user_id"]
       }}
    else
      {:error, :needs_reconnect}
    end
  end

  defp oauth_credential(_connection), do: {:error, :needs_reconnect}

  @doc false
  def complete_oauth(%Scope{user: user} = scope, provider, code, verifier, redirect_uri) do
    with {:ok, secret, expires_at} <- OAuthClient.exchange(provider, code, verifier, redirect_uri) do
      system = Atom.to_string(provider.system)

      result =
        with {:ok, mod} <- Upstreams.fetch(system),
             {:ok, identity} <- mod.whoami(%{"token" => secret["access_token"]}),
             :ok <- verify_oauth_identity(user, system, identity) do
          attrs = Map.merge(tested(user, identity), %{kind: "oauth", expires_at: expires_at})

          store(user, system, Map.put(secret, "grant_id", Ecto.UUID.generate()), attrs)
          |> audited(scope, "connection.linked", system)
        end

      case result do
        {:ok, _connection} ->
          :ok

        error ->
          OAuthClient.revoke(provider, secret)

          case error do
            {:error, :identity_mismatch} -> error
            _ -> {:error, :identity_check_failed}
          end
      end
    end
  end

  defp verify_oauth_identity(user, system, identity) do
    cond do
      identity_matches(user, identity) != true ->
        {:error, :identity_mismatch}

      system == "rocketchat" and !present?(identity["user_id"]) ->
        {:error, :identity_check_failed}

      true ->
        :ok
    end
  end

  @doc false
  def oauth_failed(%Scope{} = scope, system, reason) do
    Audit.log_web(scope, "connection.oauth_failed", %{system: system},
      outcome: "error",
      error: reason
    )
  end

  @doc "Returns the access token for this request, refreshing a rotating grant under a row lock."
  def oauth_access(%OAuthCredential{} = cred, rejected_access \\ nil) do
    with {:ok, connection} <- current_oauth(Repo.get(Connection, cred.connection_id), cred) do
      if refresh_needed?(connection, rejected_access) do
        update_oauth(cred, fn conn ->
          if refresh_needed?(conn, rejected_access),
            do: refresh_oauth(conn),
            else: {:ok, {{:ok, conn.secret["access_token"]}, false}}
        end)
      else
        {:ok, connection.secret["access_token"]}
      end
    end
  end

  @doc false
  def reject_oauth(%OAuthCredential{} = cred, rejected_access) do
    update_oauth(cred, fn conn ->
      if conn.secret["access_token"] == rejected_access,
        do: mark_reconnect(conn),
        else: {:ok, {{:error, :unauthorized}, false}}
    end)
  end

  defp update_oauth(cred, update) do
    Repo.transact(fn ->
      conn =
        Repo.one(from c in Connection, where: c.id == ^cred.connection_id, lock: "FOR UPDATE")

      with {:ok, conn} <- current_oauth(conn, cred),
           {:ok, {reply, changed?}} <- update.(conn) do
        {:ok, {reply, changed?, conn.user_id}}
      end
    end)
    |> case do
      {:ok, {reply, changed?, user_id}} ->
        if changed?, do: changed(user_id, cred.system)
        reply

      error ->
        error
    end
  end

  defp current_oauth(
         %Connection{kind: "oauth", system: system, secret: %{"grant_id" => grant_id}} = conn,
         %OAuthCredential{system: system, grant_id: grant_id}
       ) do
    with {:ok, _} <- oauth_credential(conn), do: {:ok, conn}
  end

  defp current_oauth(_, _), do: {:error, :not_connected}

  defp refresh_needed?(conn, rejected_access) do
    rejected? = rejected_access == conn.secret["access_token"]
    margin = if conn.secret["refresh_token"], do: @refresh_margin, else: 0
    expiring? = conn.expires_at && DateTime.diff(conn.expires_at, DateTime.utc_now()) <= margin
    rejected? or expiring?
  end

  defp refresh_oauth(conn) do
    with token when is_binary(token) <- conn.secret["refresh_token"],
         {:ok, provider} <- OAuthClient.fetch(conn.system),
         {:ok, rotated, expires_at} <- OAuthClient.refresh(provider, token) do
      conn
      |> Ecto.Changeset.change(secret: Map.merge(conn.secret, rotated), expires_at: expires_at)
      |> Repo.update!()

      {:ok, {{:ok, rotated["access_token"]}, false}}
    else
      _ -> mark_reconnect(conn)
    end
  end

  defp mark_reconnect(conn) do
    conn
    |> Ecto.Changeset.change(status: "needs_reconnect", last_error: "authorization expired")
    |> Repo.update!()

    {:ok, {{:error, :needs_reconnect}, true}}
  end

  @doc "The deployment's DocuSeal key, for submitting to the configured template only."
  def docuseal_credential do
    case Application.get_env(:switchboard, Switchboard.DocuSeal, [])[:api_key] do
      key when is_binary(key) and key != "" -> {:ok, key}
      _ -> {:error, :not_configured}
    end
  end

  @doc "Whether the deployment has a DocuSeal webhook secret."
  def docuseal_webhook_configured?, do: not is_nil(docuseal_webhook_digest())

  @doc "Verifies the DocuSeal webhook secret without revealing it or its length."
  def valid_docuseal_webhook?([given]) do
    case docuseal_webhook_digest() do
      nil -> false
      expected -> Plug.Crypto.secure_compare(:crypto.hash(:sha256, given), expected)
    end
  end

  def valid_docuseal_webhook?(_), do: false

  defp docuseal_webhook_digest do
    case Application.get_env(:switchboard, Switchboard.DocuSeal, [])[:webhook_secret] do
      secret when is_binary(secret) and secret != "" -> :crypto.hash(:sha256, secret)
      _ -> nil
    end
  end

  ## GitHub

  @doc """
  Stores the token from the GitHub OAuth flow. The person authorized it in their own browser,
  so the identity is theirs (`identity_matches: true`) whatever their GitHub username is.
  """
  def store_github(%Scope{user: user} = scope, token, identity) when is_binary(token) do
    store(user, "github", %{"access_token" => token}, %{
      kind: "oauth",
      status: "ok",
      identity: identity,
      identity_matches: true
    })
    |> audited(scope, "connection.linked", "github")
  end

  ## Forgejo

  @doc "Stores the Forgejo token from sign-in."
  def store_forgejo(%User{} = user, %{access_token: _} = token, profile) do
    result =
      store(user, "forgejo", forgejo_secret(token), %{
        kind: "oauth",
        status: "ok",
        identity: %{
          "username" => profile.identity.username,
          "email" => profile.identity.email,
          "name" => profile.identity.name
        },
        identity_matches: true,
        expires_at: token.expires_at
      })

    if match?({:ok, _}, result), do: changed(user.id, "forgejo")
    result
  end

  defp forgejo_secret(token) do
    %{"access_token" => token.access_token, "refresh_token" => token.refresh_token}
  end

  @doc """
  A valid Forgejo access token for the person, refreshing it (under a row lock, so concurrent
  callers refresh once) when it is about to expire.
  """
  def forgejo_token(%User{} = user) do
    case get(user, "forgejo") do
      nil ->
        {:error, :not_connected}

      %Connection{secret: secret} = conn ->
        if fresh?(conn), do: {:ok, secret["access_token"]}, else: refresh_forgejo(user)
    end
  end

  defp fresh?(%Connection{expires_at: nil}), do: true

  defp fresh?(%Connection{expires_at: at}),
    do: DateTime.diff(at, DateTime.utc_now()) > @refresh_margin

  defp refresh_forgejo(user) do
    Repo.transact(fn ->
      conn =
        from(c in Connection,
          where: c.user_id == ^user.id and c.system == "forgejo",
          lock: "FOR UPDATE"
        )
        |> Repo.one()

      cond do
        is_nil(conn) ->
          {:error, :not_connected}

        # Someone else refreshed while we waited for the lock.
        fresh?(conn) ->
          {:ok, conn.secret["access_token"]}

        is_nil(conn.secret["refresh_token"]) ->
          {:error, :unauthorized}

        true ->
          case Login.refresh(conn.secret["refresh_token"]) do
            {:ok, token} ->
              conn
              |> Ecto.Changeset.change(
                secret: forgejo_secret(token),
                expires_at: token.expires_at,
                status: "ok",
                last_error: nil
              )
              |> Repo.update!()

              {:ok, token.access_token}

            {:error, :unauthorized} ->
              conn
              |> Ecto.Changeset.change(status: "rejected", last_error: "refresh rejected")
              |> Repo.update!()

              # Commit the status, then report.
              {:ok, {:refresh_rejected}}

            {:error, reason} ->
              {:error, reason}
          end
      end
    end)
    |> case do
      {:ok, {:refresh_rejected}} -> {:error, :unauthorized}
      other -> other
    end
  end

  ## Maintenance

  @doc "Re-encrypts every secret with the current vault key (after rotating `CLOAK_KEY`)."
  def reencrypt_all do
    Connection
    |> Repo.all()
    |> Enum.each(fn conn ->
      # Forcing the change makes Ecto write the field even though the plaintext is the same.
      conn
      |> Ecto.Changeset.change()
      |> Ecto.Changeset.force_change(:secret, conn.secret)
      |> Repo.update!()
    end)
  end

  defp audited({:ok, conn} = result, scope, action, system) do
    changed(conn.user_id, system)
    Audit.log_web(scope, action, %{system: system, status: conn.status})
    result
  end

  defp audited(error, _scope, _action, _system), do: error

  defp error_text(:timeout), do: "timeout"
  defp error_text(:too_large), do: "response too large"
  defp error_text({:status, status}), do: "HTTP #{status}"
  defp error_text({:transport, _}), do: "unreachable"
  defp error_text(:unexpected_response), do: "unexpected response"
  defp error_text(_), do: "unavailable"
end
