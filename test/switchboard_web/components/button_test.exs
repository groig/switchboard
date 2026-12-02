defmodule SwitchboardWeb.Components.ButtonTest do
  use ExUnit.Case, async: true

  import Phoenix.Component
  import Phoenix.LiveViewTest
  import SwitchboardWeb.CoreComponents, only: [button: 1]

  defp button_el(rendered) do
    rendered |> rendered_to_string() |> LazyHTML.from_fragment() |> LazyHTML.query("button")
  end

  test "a plain-text button keeps phx-disable-with" do
    assigns = %{}
    button = button_el(~H|<.button phx-disable-with="Running…">Run</.button>|)

    assert LazyHTML.attribute(button, "phx-disable-with") == ["Running…"]
  end

  test "a button with a leading icon drops phx-disable-with and keeps its icon" do
    assigns = %{}

    button =
      button_el(~H|<.button icon="hero-bolt-mini" phx-disable-with="Running…">Run</.button>|)

    assert LazyHTML.attribute(button, "phx-disable-with") == []
    assert LazyHTML.query(button, ".hero-bolt-mini") |> Enum.count() == 1
  end

  test "a button with a trailing icon drops phx-disable-with" do
    assigns = %{}

    button =
      button_el(
        ~H|<.button trailing_icon="hero-arrow-right-mini" phx-disable-with="…">Next</.button>|
      )

    assert LazyHTML.attribute(button, "phx-disable-with") == []
  end

  test "an icon button still shows busy state through loading" do
    assigns = %{}
    button = button_el(~H|<.button icon="hero-bolt-mini" loading>Run</.button>|)

    assert LazyHTML.attribute(button, "aria-busy") == ["true"]
    assert LazyHTML.attribute(button, "data-loading") != []
  end
end
