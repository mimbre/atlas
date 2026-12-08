defmodule AtlasTui.StepToDoTest do
  @moduledoc """
  A Decide To-Do's page, as Control sends it while the To-Do carries a decision's step:
  the To-Do, then the decision's choice; every answer is given on the decision, as on the
  decision's own page.
  """
  use ExUnit.Case, async: true
  alias AtlasTui.{Model, PanelFixture, View}

  defp lines(model), do: model |> View.render(90, 60, 30) |> View.plain() |> String.split("\n")
  defp at(lines, text), do: Enum.find_index(lines, &(&1 =~ text))

  test "the To-Do first, then the decision's question and alternatives, then its details" do
    lines = lines(PanelFixture.model(:step))

    order =
      Enum.map(
        [
          "TO-DO · TD-7",
          "Decide: How do we store examples?",
          "YOUR DECISION · D-7",
          "1. Use files",
          "2. Use memory",
          "3 Decline all",
          "Choose how D-7 stores its examples."
        ],
        &at(lines, &1)
      )

    assert Enum.all?(order, &is_integer/1)
    assert order == Enum.sort(order)
  end

  test "each answer is given on the decision, on the decision's keys" do
    model = PanelFixture.model(:step)

    {_, by_one} = Model.key(model, {:char, "1"})

    assert [
             {:send,
              %{
                "op" => "submit",
                "params" => %{"kind" => "decision", "key" => "D-7", "answer" => "option-files"}
              }}
           ] = by_one

    assert Model.key(model, :enter) |> elem(1) == by_one

    note_form = "/k/decision/D-7/answer/decline"
    assert {_, [{:send, %{"op" => "open", "to" => ^note_form}}]} = Model.key(model, {:char, "3"})

    # Nothing of the To-Do's own: no key opens or sends anything about it.
    for key <- ["u", "d", "h", "x"] do
      {_, effects} = Model.key(model, {:char, key})
      refute Enum.any?(effects, &(inspect(&1) =~ "TD-7"))
    end
  end
end
