defmodule Switchboard.Tools.PrDiff do
  @moduledoc "Read the provider's unified diff without stitching together partial per-file patches."
  use Switchboard.Tools.Support
  alias Switchboard.Repos.Review

  @impl true
  def name, do: "pr_diff"
  @impl true
  def title, do: "Pull request diff"
  @impl true
  def description,
    do:
      "Read the unified PR diff on Forgejo or GitHub, including paths, renames, deletions, binary markers and hunk coordinates. Decode the untrusted JSON string on each page and concatenate in order until cursor is null. Check status and base/head commits. Provider omissions may be undetectable."

  @impl true
  def input_schema, do: Review.schema()
  @impl true
  def aliases, do: Switchboard.Tools.PrStatus.aliases()
  @impl true
  def annotations, do: %{read_only: true, open_world: true}
  @impl true
  def connections, do: [:forgejo, :github]
  @impl true
  def sensitive_args, do: :all
  @impl true
  def example,
    do: %{
      args: %{"repo" => "demo/app", "number" => 7},
      output: ~S"""
      <untrusted source="forgejo">
      "diff --git a/old b/new\nsimilarity index 100%\nrename from old\nrename to new\n"
      </untrusted>
      {"base":"1111111111111111111111111111111111111111","head":"2222222222222222222222222222222222222222","status":"provider_diff","cursor":null}
      """
    }

  @impl true
  def call(scope, args) do
    Review.pull(scope, __MODULE__, args, fn ref, path, binding, revision, pos ->
      with {:ok, diff} <- Review.get(scope, ref, path, [], :diff),
           true <- Review.text?(diff) || {:error, :binary},
           hash = Review.hash(diff),
           true <- (is_nil(pos) or pos.hash == hash) || {:error, :changed},
           {:ok, stats} <- inspect_diff(diff, revision) do
        start = if pos, do: pos.offset, else: 0
        part = Review.chunk(diff, start)
        offset = start + byte_size(part)
        next = if offset < byte_size(diff), do: %{revision: revision, hash: hash, offset: offset}

        meta =
          revision |> Map.merge(stats) |> Map.merge(%{byte_offset: start, bytes: byte_size(diff)})

        Review.result(ref, binding, Review.encode(part), meta, next)
      end
    end)
  end

  defp inspect_diff("", %{changed_files: 0}),
    do: {:ok, %{status: "empty", files: 0, binary_files: 0}}

  defp inspect_diff("", %{base: sha, head: sha, changed_files: nil}),
    do: {:ok, %{status: "empty", files: 0, binary_files: 0}}

  defp inspect_diff("", _),
    do: {:error, "Provider returned no diff bytes and did not confirm an empty diff."}

  defp inspect_diff("diff --git " <> _ = diff, revision) do
    files = String.split(diff, "\ndiff --git ")
    count = length(files)
    binary = Enum.count(files, &binary_file?/1)

    partial =
      (is_integer(revision.changed_files) and revision.changed_files != count) or
        not String.ends_with?(diff, "\n") or not Enum.all?(files, &valid_file?/1)

    {:ok,
     %{
       files: count,
       binary_files: binary,
       status: if(partial, do: "partial", else: "provider_diff")
     }}
  end

  defp inspect_diff(_, _), do: {:error, "Provider did not return a unified diff."}

  defp binary_file?(file),
    do: Regex.match?(~r/^(?:Binary files .* differ|GIT binary patch)$/m, file)

  defp valid_file?(file) do
    case String.split(file, "\n@@ ") do
      [_] ->
        binary_file?(file) or
          Regex.match?(
            ~r/^(?:rename to |copy to |new mode |new file mode |deleted file mode )/m,
            file
          )

      [_headers | hunks] ->
        Enum.all?(hunks, &valid_hunk?/1)
    end
  end

  defp valid_hunk?(hunk) do
    [header | lines] = String.split(hunk, "\n")

    case Regex.run(~r/^-\d+(?:,(\d{1,10}))? \+\d+(?:,(\d{1,10}))? @@/, header) do
      nil ->
        false

      [_ | sizes] ->
        [old, new | _] = sizes ++ ["", ""]

        {removed, added} =
          Enum.reduce(lines, {0, 0}, fn
            " " <> _, {a, b} -> {a + 1, b + 1}
            "-" <> _, {a, b} -> {a + 1, b}
            "+" <> _, {a, b} -> {a, b + 1}
            _, counts -> counts
          end)

        removed == count(old) and added == count(new)
    end
  end

  defp count(""), do: 1
  defp count(n), do: String.to_integer(n)
end
