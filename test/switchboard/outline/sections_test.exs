defmodule Switchboard.Outline.SectionsTest do
  use ExUnit.Case, async: true

  alias Switchboard.Outline.Sections

  @doc_text Switchboard.UpstreamStubs.outline_sections_text()

  test "headings ignore lines inside code fences" do
    titles = for h <- Sections.headings(@doc_text), do: {h.level, h.title}
    assert titles == [{1, "Runbook"}, {2, "Steps"}, {3, "Details"}, {2, "Rollback"}]
  end

  test "replace_section runs to the next heading of the same or a higher level (nested kept inside)" do
    assert {:ok, text} =
             Sections.apply_edit(@doc_text, "replace_section", "## Steps", "## Steps\n\nNew.")

    assert text =~ "## Steps\n\nNew.\n\n## Rollback"
    refute text =~ "Run it."
    refute text =~ "### Details"
    refute text =~ "Nested text."
    assert text =~ "Intro."
  end

  test "replace_section of a nested heading stops at the next heading of any smaller level" do
    assert {:ok, text} =
             Sections.apply_edit(@doc_text, "replace_section", "### Details", "### Details\nX")

    assert text =~ "### Details\nX\n\n## Rollback"
    assert text =~ "1. Run it."
  end

  test "replace_section of the last section runs to the end" do
    assert {:ok, text} =
             Sections.apply_edit(
               @doc_text,
               "replace_section",
               "## Rollback",
               "## Rollback\nNew last."
             )

    assert String.ends_with?(text, "## Rollback\nNew last.\n")
    refute text =~ "Last section."
  end

  test "a heading inside a code block never matches" do
    assert {:error, msg} =
             Sections.apply_edit(@doc_text, "replace_section", "## Not a heading", "x")

    assert msg =~ "No heading"
    assert msg =~ "## Steps"
    refute msg =~ "Headings found: # Runbook; ## Steps; ## Not"
  end

  test "the level must match exactly" do
    assert {:error, msg} = Sections.apply_edit(@doc_text, "replace_section", "# Steps", "x")
    assert msg =~ "No heading"
  end

  test "a heading that appears twice is refused, listing the headings" do
    text = "## A\n\none\n\n## A\n\ntwo\n"
    assert {:error, msg} = Sections.apply_edit(text, "replace_section", "## A", "## A\nx")
    assert msg =~ "2 times"
    assert msg =~ "## A; ## A"
  end

  test "a bad heading argument is explained" do
    assert {:error, msg} = Sections.apply_edit(@doc_text, "replace_section", "Steps", "x")
    assert msg =~ "with its level"
  end

  test "insert_before and insert_after add a new section" do
    assert {:ok, before} =
             Sections.apply_edit(@doc_text, "insert_before", "## Rollback", "## Notes\nN")

    assert before =~ "Nested text.\n\n## Notes\nN\n\n## Rollback"

    assert {:ok, after_} =
             Sections.apply_edit(@doc_text, "insert_after", "## Steps", "## Notes\nN")

    assert after_ =~ "Nested text.\n\n## Notes\nN\n\n## Rollback"
    assert after_ =~ "### Details"
  end

  test "append joins with a blank line and replace_all replaces the body" do
    assert {:ok, text} = Sections.apply_edit("# A\n\nbody\n", "append", nil, "tail")
    assert text == "# A\n\nbody\n\ntail\n"
    assert {:ok, "only\n"} = Sections.apply_edit("# A\n", "replace_all", nil, "only")
  end

  test "headings in ~~~ fences are ignored too" do
    text = "## A\n~~~\n## B\n~~~\n"
    assert [%{title: "A"}] = Sections.headings(text)
  end
end
