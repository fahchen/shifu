defmodule Shifu.FoldTest do
  use ExUnit.Case, async: true

  alias Shifu.Entry
  alias Shifu.Fold
  alias Shifu.Session

  # The two plugins never mention each other. They meet in assigns.lint.
  defmodule AutoLint do
    use Shifu.Plugin

    def init(_thread, _opts), do: %{private: %{dirty: false}}

    def apply_entry(session, %{type: :call_finished, data: %{call_id: id, outcome: outcome}}) do
      case session.calls[id].tool do
        "edit_file" -> session |> assign(:lint, :stale) |> put_private(:dirty, true)
        "lint" -> assign(session, :lint, outcome)
      end
    end

    def apply_entry(session, %{type: :call_requested, data: %{tool: "lint"}}),
      do: put_private(session, :dirty, false)

    def apply_entry(session, _entry), do: session

    def propose(session) do
      if session.private.dirty and not busy?(session),
        do: {:ok, [call("lint")]},
        else: :pass
    end
  end

  defmodule Gate do
    use Shifu.Plugin

    def init(_thread, opts), do: %{private: %{guarded: opts[:guarded]}}

    def check_entry(session, %{type: :call_requested, data: %{tool: tool}}) do
      if tool == session.private.guarded and session.assigns[:lint] == :stale,
        do: {:hold, :waiting_lint},
        else: :ok
    end
  end

  @plugins [AutoLint, {Gate, guarded: "deploy"}]

  setup do
    edited = [
      Entry.run_started(:model, true),
      Entry.input_received("m1", "change the login page"),
      Entry.call_requested("edit_file", %{path: "lib/login.ex"}),
      Entry.call_finished({"main", 3}, :ok, "done")
    ]

    %{session: @plugins |> Fold.new() |> Fold.apply_entries(@plugins, edited)}
  end

  test "each plugin starts with the options it was given" do
    assert Fold.new(@plugins).private == %{
             AutoLint => %{dirty: false},
             Gate => %{guarded: "deploy"}
           }
  end

  test "a finished call can be looked up, and other plugins see what follows", %{session: s} do
    deploy = Entry.call_requested("deploy", %{})

    assert s.assigns == %{lint: :stale}
    assert {:ok, [lint]} = AutoLint.propose(Session.view(s, AutoLint))
    assert Gate.check_entry(Session.view(s, Gate), deploy) == {:hold, :waiting_lint}
    assert Gate.check_entry(Session.view(s, Gate), lint) == :ok

    s = Fold.apply_entries(s, @plugins, [lint])
    assert AutoLint.propose(Session.view(s, AutoLint)) == :pass

    s = Fold.apply_entries(s, @plugins, [Entry.call_finished({"main", 5}, :ok, [])])
    assert Gate.check_entry(Session.view(s, Gate), deploy) == :ok
  end

  test "the result of a background call arrives after the Run", %{session: s} do
    late = [
      Entry.call_requested("lint", %{}),
      Entry.call_deferred({"main", 5}),
      Entry.run_finished({"main", 1}, :completed),
      Entry.call_finished({"main", 5}, :error, ["unused variable"])
    ]

    s = Fold.apply_entries(s, @plugins, late)

    assert s.assigns.lint == :error
    assert s.run == nil
    assert s.calls == %{}
  end
end
