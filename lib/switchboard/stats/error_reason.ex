defmodule Switchboard.Stats.ErrorReason do
  @moduledoc false

  alias Switchboard.{Forgejo, GitHub}

  @component ~S/[[:alnum:]_.-]*[[:alnum:]_-]/
  @repo_path "#{@component}/#{@component}"
  @dns_label ~S/[[:alnum:]](?:[[:alnum:]-]*[[:alnum:]])?/
  @host "(?:(?:#{@dns_label}\\.)+[a-z][[:alnum:]-]*|(?:[0-9]{1,3}\\.){3}[0-9]{1,3}|localhost|\\[[0-9a-f:.]+\\])"
  @port "(?::[0-9]+)?"
  @url_scheme ~S([a-z][a-z0-9+.-]*://)
  @boundary ~S"(?<![[:alnum:]_@./-])"
  @url_chars ~S/[^[:space:]<>"'`(){}]/
  @url_end ~S/[^[:space:]<>"'`(){}.,;:!?]/
  @url_suffix "(?:#{@url_chars}*#{@url_end})?"
  @api_path "(?:api/v1/repos/|api/v3/repos/|repos/)"

  @doc "The repo URL pattern, including URLs on the configured web and API origins."
  def repository_urls do
    origins =
      [Forgejo.base_url(), GitHub.web_url(), GitHub.api_url(), "https://github.com"]
      |> Enum.map(&URI.parse/1)
      |> Enum.flat_map(fn
        %URI{host: host, path: path} when is_binary(host) ->
          prefix = Regex.escape(String.trim_trailing(path || "", "/"))
          [Regex.escape(host) <> @port <> prefix]

        _ ->
          []
      end)
      |> Enum.uniq()
      |> Enum.join("|")

    paths = [
      "(?:#{origins})/#{@api_path}?#{@repo_path}",
      "#{@host}#{@port}/#{@api_path}#{@repo_path}",
      "#{@host}#{@port}/#{@repo_path}\\.git",
      "[[:alnum:]_.+-]+@#{@host}:#{@repo_path}",
      "/#{@api_path}#{@repo_path}"
    ]

    "#{@boundary}(?:#{@url_scheme}|//)?(?:#{Enum.join(paths, "|")})#{@url_suffix}"
  end

  # Replace structured references before their components (such as a host or a number).
  @rules [
    {"#{@boundary}(?:github|forgejo):[[:blank:]]*#{@repo_path}", "‹repo›"},
    {"#{@boundary}(?:#{@url_scheme}|//|#{@host}#{@port}/)#{@url_chars}*#{@url_end}", "‹url›"},
    {~S/\m[[:alnum:]_.%+-]+@[[:alnum:]-]+(?:\.[[:alnum:]-]+)*\M/, "‹email›"},
    {"#{@boundary}#{@repo_path}", "‹repo›"},
    {"#{@boundary}#{@host}#{@port}(?![[:alnum:]_@-])", "‹host›"},
    {~S/(?<![[:alnum:]:])(?:[0-9a-f]{0,4}:){2,7}[0-9a-f]{0,4}(?![[:alnum:]:])/, "‹host›"},
    {~S([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}), "‹id›"},
    {~S(\m[a-z][a-z0-9]{0,11}-[0-9]+\M), "‹task›"},
    {~S(\m[0-9a-f]{7,40}\M), "‹sha›"},
    # Preserve a reference that occupies the entire quoted value.
    {~S/"(?:(‹[a-z]+›)|[^"]*)"|`(?:(‹[a-z]+›)|[^`]*)`/, ~S/\1\2‹value›/},
    {~S/(‹[a-z]+›)‹value›/, ~S/\1/},
    {"[0-9]+", "N"}
  ]

  @doc "Normalizes the first line in SQL before grouping or truncating it for display."
  defmacro normalize(error, repository_urls) do
    first_line =
      quote do
        fragment("split_part(?, chr(10), 1)", unquote(error))
      end

    rules = [{repository_urls, "‹repo›"} | @rules]

    redacted =
      Enum.reduce(rules, first_line, fn {pattern, replacement}, expr ->
        quote do
          fragment(
            "regexp_replace(?, ?, ?, 'gi')",
            unquote(expr),
            unquote(pattern),
            unquote(replacement)
          )
        end
      end)

    quote do
      fragment("left(trim(?), 160)", unquote(redacted))
    end
  end
end
