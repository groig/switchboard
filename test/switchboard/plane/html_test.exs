defmodule Switchboard.Plane.HtmlTest do
  use ExUnit.Case, async: true

  alias Switchboard.Plane.Html

  test "paragraphs, headings, lists, code and bold" do
    html =
      Html.from_markdown(
        "## Why\nLine one\nline two\n\n- a\n- **b**\n\n1. x\n\n```\n<b>\n```\nUse `fn`."
      )

    assert html =~ "<h2>Why</h2>"
    assert html =~ "<p>Line one<br>line two</p>"
    assert html =~ "<ul><li><p>a</p></li><li><p><strong>b</strong></p></li></ul>"
    assert html =~ "<ol><li><p>x</p></li></ol>"
    assert html =~ "<pre><code>&lt;b&gt;</code></pre>"
    assert html =~ "<p>Use <code>fn</code>.</p>"
  end

  test "raw HTML is escaped" do
    html = Html.from_markdown("<script>alert(1)</script> & **<i>x</i>**")
    refute html =~ "<script>"
    assert html =~ "&lt;script&gt;"
  end
end
