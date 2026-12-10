defmodule Switchboard.Tools.DocsUpdate do
  @moduledoc """
  Edits an existing Outline document (published or draft): append, replace or insert a section, or
  replace the body. A dry run unless `confirm` is true; applying needs the revision marker the dry
  run returned and refuses when the document changed since.
  """
  use Switchboard.Tools.Support

  alias Switchboard.Outline
  alias Switchboard.Outline.Sections

  @max_text 100_000
  @max_diff 6_000
  @modes ~w(append replace_section insert_before insert_after replace_all)
  @section_modes ~w(replace_section insert_before insert_after)

  @impl true
  def name, do: "docs_update"
  @impl true
  def title, do: "Edit a wiki document"
  @impl true
  def description,
    do:
      "Edits an existing Outline document (published or draft) as you. Modes: `append` (add " <>
        "Markdown at the end), `replace_section` (replace the section that starts at `heading`, " <>
        "heading line included, up to the next heading of the same or a higher level), " <>
        "`insert_before` / `insert_after` (add a new section, which brings its own heading, " <>
        "before that heading or after that whole section) and `replace_all` (the whole body). " <>
        "`heading` includes its level, e.g. `## Steps`, and must match exactly once. Without " <>
        "`confirm` this is a dry run that changes nothing: it returns a diff and a `revision` " <>
        "marker. Show the user the diff and get their explicit OK (confirm first); then call " <>
        "again with the same arguments plus `confirm: true` and that `revision`. If the document " <>
        "changed meanwhile the call is refused: preview again. Title and publish state don't " <>
        "change unless you pass `title`. Outline keeps the revision history."

  @impl true
  def input_schema do
    %{
      "type" => "object",
      "properties" => %{
        "id" => %{"type" => "string", "description" => "The document's URL or id."},
        "mode" => %{"type" => "string", "enum" => @modes},
        "text" => %{"type" => "string", "description" => "Markdown to add or put in place."},
        "heading" => %{
          "type" => "string",
          "description" => "For the section modes: the exact heading with its level, `## Steps`."
        },
        "title" => %{"type" => "string", "description" => "Optional new title."},
        "confirm" => %{
          "type" => "boolean",
          "description" =>
            "true applies the change, after the user approved the dry run. Default false: dry run."
        },
        "revision" => %{
          "type" => ["integer", "string"],
          "description" => "The marker the dry run returned; required with `confirm: true`."
        }
      },
      "required" => ["id", "mode", "text"]
    }
  end

  @impl true
  def annotations,
    do: %{read_only: false, destructive: false, idempotent: false, open_world: true}

  @impl true
  def connections, do: [:outline]

  @impl true
  def aliases,
    do: %{"url" => "id", "document_id" => "id", "doc" => "id", "section" => "heading"}

  @impl true
  def example do
    %{
      args: %{
        "id" => "https://docs.example.com/doc/deploy-checklist-a1B2c3D4e5",
        "mode" => "append",
        "text" => "## Rollback\nRun the previous release."
      },
      output:
        "**Dry run, nothing was changed.** Deploy checklist: append at the end.\n\n" <>
          "```diff\n+ ## Rollback\n+ Run the previous release.\n```\n\n" <>
          "Revision: `7`. Show the user this diff and, after their OK, " <>
          "call docs_update again with the same arguments plus `confirm: true` and that revision."
    }
  end

  @impl true
  def call(scope, %{"id" => input, "mode" => mode, "text" => text} = args) do
    confirm? = args["confirm"] == true
    heading = args["heading"]
    title = args["title"] && String.trim(args["title"])
    revision = args["revision"] && args["revision"] |> to_string() |> String.trim()

    with true <- mode in @modes || {:error, "mode must be one of: #{Enum.join(@modes, ", ")}"},
         true <- String.trim(text) != "" || {:error, "text must not be empty"},
         true <-
           String.length(text) <= @max_text ||
             {:error, "text is longer than #{@max_text} characters"},
         true <-
           (mode not in @section_modes or is_binary(heading)) ||
             {:error, "#{mode} needs `heading`, with its level, like `## Steps`"},
         true <-
           (title in [nil] or (title != "" and String.length(title) <= 100)) ||
             {:error, "title must be 1 to 100 characters"},
         true <-
           (not confirm? or (is_binary(revision) and revision != "")) ||
             {:error,
              "`confirm: true` needs the `revision` marker from the dry run. Run the dry run first."},
         {:ok, cred} <- cred(scope, :outline),
         {:ok, doc} <- Outline.info(cred, input) |> outline_error(),
         {:ok, new_text} <- Sections.apply_edit(doc["text"], mode, heading, text) do
      cond do
        not is_integer(doc["revision"]) ->
          {:error,
           "Outline did not report this document's revision, so a safe edit can't be checked. Nothing was changed."}

        confirm? and to_string(doc["revision"]) != revision ->
          {:error,
           "The document changed since the preview (revision #{doc["revision"]}, you passed " <>
             "#{revision}); nothing was changed. Run the dry run again, show the user the new diff and ask again. #{doc["url"]}"}

        new_text == doc["text"] and is_nil(title) ->
          {:ok,
           "Nothing would change in #{cell(doc["title"], 100)}: the document already reads that way."}

        confirm? ->
          apply_edit(cred, doc, mode, new_text, title)

        true ->
          {:ok, preview(doc, mode, heading, new_text, title)}
      end
    end
  end

  defp apply_edit(cred, doc, mode, new_text, title) do
    params =
      case mode do
        "append" ->
          %{text: String.replace_prefix(new_text, doc["text"], ""), editMode: "append"}

        _ ->
          %{text: new_text}
      end
      |> Map.put(:lastRevision, doc["revision"])
      |> then(&if(title, do: Map.put(&1, :title, title), else: &1))

    case Outline.update(cred, doc["id"] || Outline.document_id(doc["url"]), params) do
      {:ok, updated} ->
        {:ok,
         "Updated **#{cell(updated["title"] || doc["title"], 100)}** (#{describe(mode)}) as you. " <>
           "Outline keeps the revision history, so the previous version can be restored: " <>
           "#{updated["url"] || doc["url"]}"}

      {:error, {:status, status}} when status in [400, 409, 412] ->
        {:error, stale_message(doc)}

      {:error, reason} ->
        {:error, problem(:outline, reason)}
    end
  end

  defp stale_message(doc) do
    "Outline refused the update because the document changed since the preview (revision " <>
      "#{doc["revision"]} was current a moment ago); nothing was changed. Run the dry run again, show the " <>
      "user the new diff and ask again. #{doc["url"]}"
  end

  defp preview(doc, mode, heading, new_text, title) do
    where = if mode in @section_modes, do: " at `#{heading}`", else: ""
    renamed = if title, do: " Title becomes \"#{cell(title, 100)}\".", else: ""

    [
      "**Dry run, nothing was changed.** #{cell(doc["title"], 100)}: #{describe(mode)}#{where}.#{renamed}",
      untrusted(diff(doc["text"], new_text), "outline", doc: doc["url"]),
      "Revision: `#{doc["revision"]}`. Show the user this diff and, after their explicit OK, " <>
        "call docs_update again with the same arguments plus `confirm: true` and " <>
        "`revision: #{doc["revision"]}`."
    ]
    |> Enum.join("\n\n")
  end

  defp describe("append"), do: "append at the end"
  defp describe("replace_section"), do: "replace a section"
  defp describe("insert_before"), do: "insert a section before a heading"
  defp describe("insert_after"), do: "insert a section after a heading's section"
  defp describe("replace_all"), do: "replace the whole body"

  @context 2

  @doc false
  # A compact line diff: changed lines with up to @context lines around them, `…` between hunks.
  def diff(before, after_) do
    old = String.split(before, "\n")
    new = String.split(after_, "\n")

    entries =
      List.myers_difference(old, new)
      |> Enum.flat_map(fn {op, lines} -> Enum.map(lines, &{op, &1}) end)

    keep =
      entries
      |> Enum.with_index()
      |> Enum.flat_map(fn {{op, _}, i} ->
        if op == :eq, do: [], else: Enum.to_list(max(i - @context, 0)..(i + @context))
      end)
      |> MapSet.new()

    {out, _} =
      entries
      |> Enum.with_index()
      |> Enum.reduce({[], true}, fn {{op, line}, i}, {acc, gap_ok} ->
        cond do
          MapSet.member?(keep, i) ->
            prefix = %{eq: "  ", ins: "+ ", del: "- "}[op]
            {[prefix <> line | acc], true}

          gap_ok ->
            {["…" | acc], false}

          true ->
            {acc, false}
        end
      end)

    text = out |> Enum.reverse() |> Enum.join("\n")

    if String.length(text) > @max_diff,
      do:
        String.slice(text, 0, @max_diff) <>
          "\n… (diff cut; it is longer than #{@max_diff} characters)",
      else: text
  end

  defp outline_error({:error, :invalid_document_url}),
    do: {:error, "That isn't a document link on this Outline."}

  defp outline_error({:error, reason}), do: {:error, problem(:outline, reason)}
  defp outline_error(ok), do: ok
end
