This is a web application written using the Phoenix web framework.

## Switchboard project rules

Switchboard is a company agent gateway (a remote MCP server). Client behaviour it relies on is in
`docs/CLIENTS.md`. Rules settled while building it go here and take precedence over the generic
guidance below.

- **The MCP library stays behind `Switchboard.MCP.Server`.** Tools implement `Switchboard.Tool`
  and are listed in `Switchboard.Tools`; nothing outside the adapter and the router mount may
  reference `Anubis.*`. Tool calls go through `Switchboard.Tools.run/3`, the single place for
  cross-cutting policy (audit, limits, kill switches, read-only mode).
- **Serve both protocol eras.** Claude Code speaks `2026-07-28` (stateless: `server/discover`,
  per-request `_meta`, `Mcp-Method` header; `init/2` runs on every request). Codex speaks
  `2025-06-18` (`initialize` + session). Never assume a handshake or session state: identity
  comes from the request's bearer token every time (`frame.assigns.current_scope`).
- **Authentication happens in our Plug, not the library.** `SwitchboardWeb.Plugs.MCPAuth` checks
  the bearer and assigns a `Switchboard.Scope`; anubis runs with `authorization: nil`.
- **Build `%Anubis...Tool{}` with `validate_input: &{:ok, &1}`.** Without a validator the
  library silently drops every argument. Validation lives in `Switchboard.Tools`.
- **Loopback redirect URIs ignore the port.** Both Claude Code and Codex publish CIMD documents
  with portless `http://localhost/callback` / `http://127.0.0.1/callback`.
- **Outbound fetches of attacker-chosen URLs** (CIMD) resolve once, refuse non-public addresses,
  and connect to the checked IP with `connect_options: [hostname: host]`; no redirects, capped
  body and time. Reuse `Switchboard.OAuth.CIMD` patterns for any similar fetch.
- **Tokens:** opaque, random, prefixed (`sbat_` access, `sbrt_` refresh, `sb_` personal), and
  only their SHA-256 is stored. Every authorization response carries `iss` (RFC 9207).
- **Local dev** signs in against `SwitchboardWeb.Dev.FakeForgejo` (`/dev/fake_forgejo`).
  `PUBLIC_URL` sets the issuer/resource (use the proxy URL when testing behind Caddy).
- **Secrets are read only in `Switchboard.Connections`** (and handed to an upstream adapter for
  one request). Encrypted fields use `Switchboard.Encrypted.Map` with `redact: true`. Never assign
  a secret to a LiveView socket, log it, return it, or put it in a tool result; clear forms that
  carried one. Tools get credentials through `Connections.credential/2` /
  `Connections.forgejo_token/1` with the caller's own user, never a service credential.
- **Upstream OAuth.** Pass the person's credential to the adapter unchanged. OAuth credentials
  are grant references resolved by `Upstreams.request_as/4`. Serialize refresh under the
  connection row lock, keep tokens inside Connections, and retry an API request at most once after a 401.
- **Upstream HTTP goes through `Switchboard.Upstreams.request/3`** (timeouts, body cap, no
  redirects, `Req.Test` in tests). A new system implements `Switchboard.Upstream` and is added to
  `Switchboard.Upstreams`. Tools call `Switchboard.Tools.note_upstream/1` for the audit row.
- **Reads use the caller's own credential** (`Upstreams.credential/2`); a missing one is one line
  with the Connections link (`Upstreams.problem/2`). Cross-system tools fetch through
  `Switchboard.FanOut.run/2` with a budget (`FanOut.budget/1`) and render partial results with a
  **Notes** list; never let one system block the call.
- **Forgejo is read-only:** call it only through `Switchboard.Forgejo` (GET only). The sign-in
  token has the person's full rights (accepted risk, see SECURITY); never add a write there
  without a decision recorded in `docs/SECURITY.md`.
- **Writes:** only with the person's own credential, refused when it's missing; never a service
  credential (the Rocket.Chat bot sends only `notify_me`, watch and sign-off notices to the caller,
  watch owner or person who requested the sign-off, respectively). Add every new write tool to the
  policy matrix in `test/switchboard/write_tools_test.exs` (a test fails otherwise). Descriptions
  say to show the exact change and get the user's OK ("confirm first"). Declare `sensitive_args`
  for private text (DMs).
- **GitHub is read-only too:** call it only through `Switchboard.GitHub` (GET only; the OAuth
  App's `repo` scope could write, accepted risk in `docs/SECURITY.md`). Only
  `Switchboard.GitHub.Login` sends anything else (code exchange, grant revocation). Tools take a
  `repo` and resolve it with `Switchboard.Repos.resolve/2` (`GITHUB_OWNERS`, URL host,
  `github:`/`forgejo:` prefix), then call `Repos.client(ref)`, which has Forgejo's function names
  and shapes. Failures on a named repo go through `Repos.problem/2` / `Repos.missing/3`. Joins
  use `Repos.search_all/2` (GitHub only for people who connected it, configured owners only, a
  note when it fails). GitHub is optional: with no `GITHUB_CLIENT_ID`/`SECRET` it is hidden.
- **Argument aliases:** a tool may declare `aliases/0` (`%{"identifier" => "id"}`) for names
  agents plausibly guess; `Tools.run/3` renames them and audits `_aliases`. Task ids use
  `Tools.Support.task_aliases/1`.
- **Plane budget:** people's Plane keys allow about 60 requests a minute, shared with their other
  tools. Plane reads go through `Switchboard.Plane` (cached per key; one task's reads 60 s);
  every uncached request goes through `Switchboard.Plane.Budget` (counted, refused after a 429
  until the reset). The write helpers drop the written task's cached reads
  (`Plane.forget_item/3`); `Plane.forget/1` drops them all. A tool that reads many items paces
  with `Budget.pace/1` and returns what it read plus a **Notes** line for the rest (as
  `plane_get_items` does), never a burst of single reads.
- **Upstream text goes in `Switchboard.Untrusted.wrap/3`** blocks (descriptions, comments, error
  text, wiki pages, logs, release highlights). Table cells go through `Switchboard.Markdown.cell/2`.
- **Watches** (`Switchboard.Watches`) live in Postgres and are checked by Oban jobs with the owner's own
  credentials. A notice is decided by a conditional update (`status = 'active'`, `notified_at IS NULL`)
  in the same transaction as its unique `Watches.Deliver` job, and `Deliver` claims it in
  `watches.deliveries` before posting: never send a watch DM any other way. At most one notice per
  watch, plus a release's health follow-up. A Forgejo webhook is only a hint: it moves checks
  earlier, never decides a notice. Watch tools (`watch_*`, `cancel_watch`) are writes that only
  affect the caller: they're in the policy matrix and say "only notifies/affects the user who asked"
  instead of "confirm first".
- **Rocket.Chat reads** (`chat_inbox`, `chat_read`) are GET only and must never touch read state
  (`subscriptions.read`, `chat.readThread`, the client's thread-open methods); a test checks it.
  Message text is private and untrusted: wrapped, never stored in audit rows (only the result
  size), and never a reason for a write. Rocket.Chat limits REST calls per route **per client IP**
  (10/min by default), so every person's calls share one bucket: personal calls spend the
  per-route budget in `Switchboard.RocketChat` (`:route_budget`, `ROCKETCHAT_ROUTE_BUDGET`); keep new reads to a fixed,
  small number of calls and cache listings.
- **Never log query parameters:** the repo runs with `log: false`; `Switchboard.Repo.QueryLog`
  logs SQL without values. Don't turn Ecto's log back on. A new flow that handles a secret gets a
  case in `test/switchboard/no_secrets_in_logs_test.exs`.
- **Dev against real systems:** read calls only, with the developer's own linked keys; print shapes
  or counts when exploring, never content; fixtures are synthetic (`test/support/upstream_stubs.ex`).
- **Tools:** write tools have `read_only: false` and a description that tells the agent to confirm
  with the user (a test checks it). Declare `sensitive_args/0` for free-text a person may not want
  stored, and `example/0` for the docs. After adding or changing a tool run
  `mix switchboard.gen.tools_doc` (a test fails when `docs/TOOLS.md` is stale).
- **Workflows** (`Switchboard.Workflow`, listed in `Switchboard.Workflows`) are exposed twice: as
  MCP prompts (registered in the adapter's `init/2`) and as the read-only `workflow` tool, with
  the same text. Both go through `Switchboard.Workflows.run/4` (kill switch and limit under
  `workflow:<name>`, one audit row). A workflow only reads: it prefetches through `FanOut` with
  the caller's credentials, wraps upstream text, and *proposes* writes from its `writes/0` list
  (only the ones available now; one confirmation each). Sections that reuse a tool go through
  `Workflows.Facts.tool/3` so the tool's kill switch applies. Keep names short (Claude Code shows
  `/mcp__switchboard__<name>`); list new ones in `docs/TOOLS.md` (generated) and the README.
- **Usage stats** (`Switchboard.Stats`, `/admin/stats`) aggregate in SQL over `audit_events`
  (MCP rows by `at`), one pass per section run side by side, cached a minute. Keep the page
  within one 1440×810 screen in both themes; "write" and "cross-system" come from the tool
  registry (`Stats.write_actions/0`, `Stats.cross_actions/0`), so new tools are counted without
  edits.
- **Onboarding** (`Switchboard.Onboarding`, `/start`, the `help` workflow, `/admin/onboarding`)
  derives every state from existing records (audit rows, connections); don't add tracking
  tables. A new tool or workflow worth trying gets a prompt in `Onboarding.prompts/0` (with the
  audit actions that tick it off). Missing-connection messages link the exact row with
  `Upstreams.connection_url/1`. Key-creation links (`key_url/0`) are checked against the upstream
  versions in `docs/ARCHITECTURE.md`; recheck them on upgrades.
- **Audit:** web actions call `Switchboard.Audit.log_web/4` inside the context function that does
  them, and get a label in `SwitchboardWeb.AuditLabels`. The OAuth endpoints audit their
  failures too (`oauth.register_failed`, `oauth.authorize_failed`, `oauth.token_failed` with a
  reason; never a code, verifier or token). Tool calls are audited by `Tools.run/3`.
  Never update or delete `audit_events` (a trigger refuses); retention is `Audit.prune/1`.
- **Controls** (kill switches, limits, read-only mode, maintenance message) change only through
  `Switchboard.Controls` (admin scope, audited). Reads are cached in `:persistent_term`; tests run
  with `cache: false`.
- **Sessions:** to sign someone out everywhere, bump `users.session_version` and call
  `SwitchboardWeb.UserAuth.disconnect_sessions/1`.
- **Design system (shared with a sibling Phoenix app, tokens in `assets/css/app.css`):** app pages use `<Layouts.app ... active={...}>` with
  `<Layouts.page_header>`; sign-in, consent and error screens use `<Layouts.auth>`. Use the
  components and colour tokens only (`bg-surface`, `text-fg-muted`, `border-border`,
  `bg-accent`...; the default Tailwind palette is disabled). Motion uses
  `duration-(--duration-*)`/`ease-(--ease-*)`; loading states are skeletons or the button shimmer,
  never spinners. Dialogs are `<.dialog>`/`<.sheet>`. Update `/dev/design` when you add or change a
  component. No inline `<script>` except the nonce'd theme script, no inline event handlers (CSP).
- **i18n:** every user-facing string goes through Gettext; English is the source and `es` stays
  complete (`mix gettext.extract --merge`, then translate). Custom changeset messages go in
  `SwitchboardWeb.ErrorMessages`. Dates go through `SwitchboardWeb.Format` (profile time zone).
  Tool output is English Markdown for models; messages to people (DMs) follow their `locale`.
- **Time zones:** `tz` is the time zone database; `Switchboard.TimeZones` lists and validates
  zones and shifts dates (falling back to UTC for unknown zones).
- **Tests:** `Req.Test` stub names are `Switchboard.Forgejo` (sign-in), `Switchboard.Upstreams`
  (every upstream read, including Forgejo's API, Rocket.Chat and the releases feed; use
  `Switchboard.UpstreamStubs.stub/1`; GitHub is `api.github.test`/`github.test` there, with
  `link_github/1`) and `Switchboard.OAuth.CIMD`. Guard tests are synchronous
  and set their own limits; the test config makes breakers and limits generous for everyone else. `user_fixture/1` stores a Forgejo connection; `stub_forgejo/2` answers
  Forgejo's API for membership re-checks. MCP protocol tests are `async: false`: anubis runs tool
  calls in its own tasks, which need the shared sandbox. Oban runs `testing: :manual`: tests run
  watch jobs with `Oban.Testing.perform_job/2` and assert on enqueued `Deliver` jobs. The test
  config sets `FORGEJO_WEBHOOK_SECRET` to `hook-secret` and a huge Rocket.Chat route budget.

## Project guidelines

- Use `mix precommit` alias when you are done with all changes and fix any pending issues
- Use the already included and available `:req` (`Req`) library for HTTP requests, **avoid** `:httpoison`, `:tesla`, and `:httpc`. Req is included by default and is the preferred HTTP client for Phoenix apps

### Phoenix v1.8 guidelines

- **Always** begin your LiveView templates with `<Layouts.app flash={@flash} ...>` which wraps all inner content
- The `MyAppWeb.Layouts` module is aliased in the `my_app_web.ex` file, so you can use it without needing to alias it again
- Anytime you run into errors with no `current_scope` assign:
  - You failed to follow the Authenticated Routes guidelines, or you failed to pass `current_scope` to `<Layouts.app>`
  - **Always** fix the `current_scope` error by moving your routes to the proper `live_session` and ensure you pass `current_scope` as needed
- Phoenix v1.8 moved the `<.flash_group>` component to the `Layouts` module. You are **forbidden** from calling `<.flash_group>` outside of the `layouts.ex` module
- Out of the box, `core_components.ex` imports an `<.icon name="hero-x-mark" class="w-5 h-5"/>` component for hero icons. **Always** use the `<.icon>` component for icons, **never** use `Heroicons` modules or similar
- **Always** use the imported `<.input>` component for form inputs from `core_components.ex` when available. `<.input>` is imported and using it will save steps and prevent errors
- If you override the default input classes (`<.input class="myclass px-2 py-1 rounded-lg">)`) class with your own values, no default classes are inherited, so your
custom classes must fully style the input

### JS and CSS guidelines

- **Use Tailwind CSS classes and custom CSS rules** to create polished, responsive, and visually stunning interfaces.
- Tailwindcss v4 **no longer needs a tailwind.config.js** and uses a new import syntax in `app.css`:

      @import "tailwindcss" source(none);
      @source "../css";
      @source "../js";
      @source "../../lib/my_app_web";

- **Always use and maintain this import syntax** in the app.css file for projects generated with `phx.new`
- **Never** use `@apply` when writing raw css
- **Always** manually write your own tailwind-based components instead of using daisyUI for a unique, world-class design
- Out of the box **only the app.js and app.css bundles are supported**
  - You cannot reference an external vendor'd script `src` or link `href` in the layouts
  - You must import the vendor deps into app.js and app.css to use them
  - **Never write inline <script>custom js</script> tags within templates**

### UI/UX & design guidelines

- **Produce world-class UI designs** with a focus on usability, aesthetics, and modern design principles
- Implement **subtle micro-interactions** (e.g., button hover effects, and smooth transitions)
- Ensure **clean typography, spacing, and layout balance** for a refined, premium look
- Focus on **delightful details** like hover effects, loading states, and smooth page transitions


<!-- usage-rules-start -->

<!-- phoenix:elixir-start -->
## Elixir guidelines

- Elixir lists **do not support index based access via the access syntax**

  **Never do this (invalid)**:

      i = 0
      mylist = ["blue", "green"]
      mylist[i]

  Instead, **always** use `Enum.at`, pattern matching, or `List` for index based list access, ie:

      i = 0
      mylist = ["blue", "green"]
      Enum.at(mylist, i)

- Elixir variables are immutable, but can be rebound, so for block expressions like `if`, `case`, `cond`, etc
  you *must* bind the result of the expression to a variable if you want to use it and you CANNOT rebind the result inside the expression, ie:

      # INVALID: we are rebinding inside the `if` and the result never gets assigned
      if connected?(socket) do
        socket = assign(socket, :val, val)
      end

      # VALID: we rebind the result of the `if` to a new variable
      socket =
        if connected?(socket) do
          assign(socket, :val, val)
        end

- **Never** nest multiple modules in the same file as it can cause cyclic dependencies and compilation errors
- **Never** use map access syntax (`changeset[:field]`) on structs as they do not implement the Access behaviour by default. For regular structs, you **must** access the fields directly, such as `my_struct.field` or use higher level APIs that are available on the struct if they exist, `Ecto.Changeset.get_field/2` for changesets
- Elixir's standard library has everything necessary for date and time manipulation. Familiarize yourself with the common `Time`, `Date`, `DateTime`, and `Calendar` interfaces by accessing their documentation as necessary. **Never** install additional dependencies unless asked or for date/time parsing (which you can use the `date_time_parser` package)
- Don't use `String.to_atom/1` on user input (memory leak risk)
- Predicate function names should not start with `is_` and should end in a question mark. Names like `is_thing` should be reserved for guards
- Elixir's builtin OTP primitives like `DynamicSupervisor` and `Registry`, require names in the child spec, such as `{DynamicSupervisor, name: MyApp.MyDynamicSup}`, then you can use `DynamicSupervisor.start_child(MyApp.MyDynamicSup, child_spec)`
- Use `Task.async_stream(collection, callback, options)` for concurrent enumeration with back-pressure. The majority of times you will want to pass `timeout: :infinity` as option

## Mix guidelines

- Read the docs and options before using tasks (by using `mix help task_name`)
- To debug test failures, run tests in a specific file with `mix test test/my_test.exs` or run all previously failed tests with `mix test --failed`
- `mix deps.clean --all` is **almost never needed**. **Avoid** using it unless you have good reason

## Test guidelines

- **Always use `start_supervised!/1`** to start processes in tests as it guarantees cleanup between tests
- **Avoid** `Process.sleep/1` and `Process.alive?/1` in tests
  - Instead of sleeping to wait for a process to finish, **always** use `Process.monitor/1` and assert on the DOWN message:

      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}

   - Instead of sleeping to synchronize before the next call, **always** use `_ = :sys.get_state/1` to ensure the process has handled prior messages
<!-- phoenix:elixir-end -->

<!-- phoenix:phoenix-start -->
## Phoenix guidelines

- Remember Phoenix router `scope` blocks include an optional alias which is prefixed for all routes within the scope. **Always** be mindful of this when creating routes within a scope to avoid duplicate module prefixes.

- You **never** need to create your own `alias` for route definitions! The `scope` provides the alias, ie:

      scope "/admin", AppWeb.Admin do
        pipe_through :browser

        live "/users", UserLive, :index
      end

  the UserLive route would point to the `AppWeb.Admin.UserLive` module

- `Phoenix.View` no longer is needed or included with Phoenix, don't use it
<!-- phoenix:phoenix-end -->

<!-- phoenix:ecto-start -->
## Ecto Guidelines

- **Always** preload Ecto associations in queries when they'll be accessed in templates, ie a message that needs to reference the `message.user.email`
- Remember `import Ecto.Query` and other supporting modules when you write `seeds.exs`
- `Ecto.Schema` fields always use the `:string` type, even for `:text`, columns, ie: `field :name, :string`
- `Ecto.Changeset.validate_number/2` **DOES NOT SUPPORT the `:allow_nil` option**. By default, Ecto validations only run if a change for the given field exists and the change value is not nil, so such as option is never needed
- You **must** use `Ecto.Changeset.get_field(changeset, :field)` to access changeset fields
- Fields which are set programmatically, such as `user_id`, must not be listed in `cast` calls or similar for security purposes. Instead they must be explicitly set when creating the struct
- **Always** invoke `mix ecto.gen.migration migration_name_using_underscores` when generating migration files, so the correct timestamp and conventions are applied
<!-- phoenix:ecto-end -->

<!-- phoenix:html-start -->
## Phoenix HTML guidelines

- Phoenix templates **always** use `~H` or .html.heex files (known as HEEx), **never** use `~E`
- **Always** use the imported `Phoenix.Component.form/1` and `Phoenix.Component.inputs_for/1` function to build forms. **Never** use `Phoenix.HTML.form_for` or `Phoenix.HTML.inputs_for` as they are outdated
- When building forms **always** use the already imported `Phoenix.Component.to_form/2` (`assign(socket, form: to_form(...))` and `<.form for={@form} id="msg-form">`), then access those forms in the template via `@form[:field]`
- **Always** add unique DOM IDs to key elements (like forms, buttons, etc) when writing templates, these IDs can later be used in tests (`<.form for={@form} id="product-form">`)
- For "app wide" template imports, you can import/alias into the `my_app_web.ex`'s `html_helpers` block, so they will be available to all LiveViews, LiveComponent's, and all modules that do `use MyAppWeb, :html` (replace "my_app" by the actual app name)

- Elixir supports `if/else` but **does NOT support `if/else if` or `if/elsif`**. **Never use `else if` or `elseif` in Elixir**, **always** use `cond` or `case` for multiple conditionals.

  **Never do this (invalid)**:

      <%= if condition do %>
        ...
      <% else if other_condition %>
        ...
      <% end %>

  Instead **always** do this:

      <%= cond do %>
        <% condition -> %>
          ...
        <% condition2 -> %>
          ...
        <% true -> %>
          ...
      <% end %>

- HEEx require special tag annotation if you want to insert literal curly's like `{` or `}`. If you want to show a textual code snippet on the page in a `<pre>` or `<code>` block you *must* annotate the parent tag with `phx-no-curly-interpolation`:

      <code phx-no-curly-interpolation>
        let obj = {key: "val"}
      </code>

  Within `phx-no-curly-interpolation` annotated tags, you can use `{` and `}` without escaping them, and dynamic Elixir expressions can still be used with `<%= ... %>` syntax

- HEEx class attrs support lists, but you must **always** use list `[...]` syntax. You can use the class list syntax to conditionally add classes, **always do this for multiple class values**:

      <a class={[
        "px-2 text-white",
        @some_flag && "py-5",
        if(@other_condition, do: "border-red-500", else: "border-blue-100"),
        ...
      ]}>Text</a>

  and **always** wrap `if`'s inside `{...}` expressions with parens, like done above (`if(@other_condition, do: "...", else: "...")`)

  and **never** do this, since it's invalid (note the missing `[` and `]`):

      <a class={
        "px-2 text-white",
        @some_flag && "py-5"
      }> ...
      => Raises compile syntax error on invalid HEEx attr syntax

- **Never** use `<% Enum.each %>` or non-for comprehensions for generating template content, instead **always** use `<%= for item <- @collection do %>`
- HEEx HTML comments use `<%!-- comment --%>`. **Always** use the HEEx HTML comment syntax for template comments (`<%!-- comment --%>`)
- HEEx allows interpolation via `{...}` and `<%= ... %>`, but the `<%= %>` **only** works within tag bodies. **Always** use the `{...}` syntax for interpolation within tag attributes, and for interpolation of values within tag bodies. **Always** interpolate block constructs (if, cond, case, for) within tag bodies using `<%= ... %>`.

  **Always** do this:

      <div id={@id}>
        {@my_assign}
        <%= if @some_block_condition do %>
          {@another_assign}
        <% end %>
      </div>

  and **Never** do this – the program will terminate with a syntax error:

      <%!-- THIS IS INVALID NEVER EVER DO THIS --%>
      <div id="<%= @invalid_interpolation %>">
        {if @invalid_block_construct do}
        {end}
      </div>
<!-- phoenix:html-end -->

<!-- phoenix:liveview-start -->
## Phoenix LiveView guidelines

- **Never** use the deprecated `live_redirect` and `live_patch` functions, instead **always** use the `<.link navigate={href}>` and  `<.link patch={href}>` in templates, and `push_navigate` and `push_patch` functions LiveViews
- **Avoid LiveComponent's** unless you have a strong, specific need for them
- LiveViews should be named like `AppWeb.WeatherLive`, with a `Live` suffix. When you go to add LiveView routes to the router, the default `:browser` scope is **already aliased** with the `AppWeb` module, so you can just do `live "/weather", WeatherLive`

### LiveView streams

- **Always** use LiveView streams for collections for assigning regular lists to avoid memory ballooning and runtime termination with the following operations:
  - basic append of N items - `stream(socket, :messages, [new_msg])`
  - resetting stream with new items - `stream(socket, :messages, [new_msg], reset: true)` (e.g. for filtering items)
  - prepend to stream - `stream(socket, :messages, [new_msg], at: -1)`
  - deleting items - `stream_delete(socket, :messages, msg)`

- When using the `stream/3` interfaces in the LiveView, the LiveView template must 1) always set `phx-update="stream"` on the parent element, with a DOM id on the parent element like `id="messages"` and 2) consume the `@streams.stream_name` collection and use the id as the DOM id for each child. For a call like `stream(socket, :messages, [new_msg])` in the LiveView, the template would be:

      <div id="messages" phx-update="stream">
        <div :for={{id, msg} <- @streams.messages} id={id}>
          {msg.text}
        </div>
      </div>

- LiveView streams are *not* enumerable, so you cannot use `Enum.filter/2` or `Enum.reject/2` on them. Instead, if you want to filter, prune, or refresh a list of items on the UI, you **must refetch the data and re-stream the entire stream collection, passing reset: true**:

      def handle_event("filter", %{"filter" => filter}, socket) do
        # re-fetch the messages based on the filter
        messages = list_messages(filter)

        {:noreply,
         socket
         |> assign(:messages_empty?, messages == [])
         # reset the stream with the new messages
         |> stream(:messages, messages, reset: true)}
      end

- LiveView streams *do not support counting or empty states*. If you need to display a count, you must track it using a separate assign. For empty states, you can use Tailwind classes:

      <div id="tasks" phx-update="stream">
        <div class="hidden only:block">No tasks yet</div>
        <div :for={{id, task} <- @streams.tasks} id={id}>
          {task.name}
        </div>
      </div>

  The above only works if the empty state is the only HTML block alongside the stream for-comprehension.

- When updating an assign that should change content inside any streamed item(s), you MUST re-stream the items
  along with the updated assign:

      def handle_event("edit_message", %{"message_id" => message_id}, socket) do
        message = Chat.get_message!(message_id)
        edit_form = to_form(Chat.change_message(message, %{content: message.content}))

        # re-insert message so @editing_message_id toggle logic takes effect for that stream item
        {:noreply,
         socket
         |> stream_insert(:messages, message)
         |> assign(:editing_message_id, String.to_integer(message_id))
         |> assign(:edit_form, edit_form)}
      end

  And in the template:

      <div id="messages" phx-update="stream">
        <div :for={{id, message} <- @streams.messages} id={id} class="flex group">
          {message.username}
          <%= if @editing_message_id == message.id do %>
            <%!-- Edit mode --%>
            <.form for={@edit_form} id="edit-form-#{message.id}" phx-submit="save_edit">
              ...
            </.form>
          <% end %>
        </div>
      </div>

- **Never** use the deprecated `phx-update="append"` or `phx-update="prepend"` for collections

### LiveView JavaScript interop

- Remember anytime you use `phx-hook="MyHook"` and that JS hook manages its own DOM, you **must** also set the `phx-update="ignore"` attribute
- **Always** provide an unique DOM id alongside `phx-hook` otherwise a compiler error will be raised

LiveView hooks come in two flavors, 1) colocated js hooks for "inline" scripts defined inside HEEx,
and 2) external `phx-hook` annotations where JavaScript object literals are defined and passed to the `LiveSocket` constructor.

#### Inline colocated js hooks

**Never** write raw embedded `<script>` tags in heex as they are incompatible with LiveView.
Instead, **always use a colocated js hook script tag (`:type={Phoenix.LiveView.ColocatedHook}`)
when writing scripts inside the template**:

    <input type="text" name="user[phone_number]" id="user-phone-number" phx-hook=".PhoneNumber" />
    <script :type={Phoenix.LiveView.ColocatedHook} name=".PhoneNumber">
      export default {
        mounted() {
          this.el.addEventListener("input", e => {
            let match = this.el.value.replace(/\D/g, "").match(/^(\d{3})(\d{3})(\d{4})$/)
            if(match) {
              this.el.value = `${match[1]}-${match[2]}-${match[3]}`
            }
          })
        }
      }
    </script>

- colocated hooks are automatically integrated into the app.js bundle
- colocated hooks names **MUST ALWAYS** start with a `.` prefix, i.e. `.PhoneNumber`

#### External phx-hook

External JS hooks (`<div id="myhook" phx-hook="MyHook">`) must be placed in `assets/js/` and passed to the
LiveSocket constructor:

    const MyHook = {
      mounted() { ... }
    }
    let liveSocket = new LiveSocket("/live", Socket, {
      hooks: { MyHook }
    });

#### Pushing events between client and server

Use LiveView's `push_event/3` when you need to push events/data to the client for a phx-hook to handle.
**Always** return or rebind the socket on `push_event/3` when pushing events:

    # re-bind socket so we maintain event state to be pushed
    socket = push_event(socket, "my_event", %{...})

    # or return the modified socket directly:
    def handle_event("some_event", _, socket) do
      {:noreply, push_event(socket, "my_event", %{...})}
    end

Pushed events can then be picked up in a JS hook with `this.handleEvent`:

    mounted() {
      this.handleEvent("my_event", data => console.log("from server:", data));
    }

Clients can also push an event to the server and receive a reply with `this.pushEvent`:

    mounted() {
      this.el.addEventListener("click", e => {
        this.pushEvent("my_event", { one: 1 }, reply => console.log("got reply from server:", reply));
      })
    }

Where the server handled it via:

    def handle_event("my_event", %{"one" => 1}, socket) do
      {:reply, %{two: 2}, socket}
    end

### LiveView tests

- `Phoenix.LiveViewTest` module and `LazyHTML` (included) for making your assertions
- Form tests are driven by `Phoenix.LiveViewTest`'s `render_submit/2` and `render_change/2` functions
- Come up with a step-by-step test plan that splits major test cases into small, isolated files. You may start with simpler tests that verify content exists, gradually add interaction tests
- **Always reference the key element IDs you added in the LiveView templates in your tests** for `Phoenix.LiveViewTest` functions like `element/2`, `has_element/2`, selectors, etc
- **Never** tests again raw HTML, **always** use `element/2`, `has_element/2`, and similar: `assert has_element?(view, "#my-form")`
- Instead of relying on testing text content, which can change, favor testing for the presence of key elements
- Focus on testing outcomes rather than implementation details
- Be aware that `Phoenix.Component` functions like `<.form>` might produce different HTML than expected. Test against the output HTML structure, not your mental model of what you expect it to be
- When facing test failures with element selectors, add debug statements to print the actual HTML, but use `LazyHTML` selectors to limit the output, ie:

      html = render(view)
      document = LazyHTML.from_fragment(html)
      matches = LazyHTML.filter(document, "your-complex-selector")
      IO.inspect(matches, label: "Matches")

### Form handling

#### Creating a form from params

If you want to create a form based on `handle_event` params:

    def handle_event("submitted", params, socket) do
      {:noreply, assign(socket, form: to_form(params))}
    end

When you pass a map to `to_form/1`, it assumes said map contains the form params, which are expected to have string keys.

You can also specify a name to nest the params:

    def handle_event("submitted", %{"user" => user_params}, socket) do
      {:noreply, assign(socket, form: to_form(user_params, as: :user))}
    end

#### Creating a form from changesets

When using changesets, the underlying data, form params, and errors are retrieved from it. The `:as` option is automatically computed too. E.g. if you have a user schema:

    defmodule MyApp.Users.User do
      use Ecto.Schema
      ...
    end

And then you create a changeset that you pass to `to_form`:

    %MyApp.Users.User{}
    |> Ecto.Changeset.change()
    |> to_form()

Once the form is submitted, the params will be available under `%{"user" => user_params}`.

In the template, the form form assign can be passed to the `<.form>` function component:

    <.form for={@form} id="todo-form" phx-change="validate" phx-submit="save">
      <.input field={@form[:field]} type="text" />
    </.form>

Always give the form an explicit, unique DOM ID, like `id="todo-form"`.

#### Avoiding form errors

**Always** use a form assigned via `to_form/2` in the LiveView, and the `<.input>` component in the template. In the template **always access forms this**:

    <%!-- ALWAYS do this (valid) --%>
    <.form for={@form} id="my-form">
      <.input field={@form[:field]} type="text" />
    </.form>

And **never** do this:

    <%!-- NEVER do this (invalid) --%>
    <.form for={@changeset} id="my-form">
      <.input field={@changeset[:field]} type="text" />
    </.form>

- You are FORBIDDEN from accessing the changeset in the template as it will cause errors
- **Never** use `<.form let={f} ...>` in the template, instead **always use `<.form for={@form} ...>`**, then drive all form references from the form assign as in `@form[:field]`. The UI should **always** be driven by a `to_form/2` assigned in the LiveView module that is derived from a changeset
<!-- phoenix:liveview-end -->

<!-- usage-rules-end -->
