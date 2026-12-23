defmodule Shifu.FoldTest do
  use ExUnit.Case, async: true

  alias Shifu.Entry
  alias Shifu.Fold
  alias Shifu.Session

  # The two plugins never mention each other. They meet in assigns.lint.
  defmodule AutoLint do
    use Shifu.Plugin

    def init_session(session, _opts), do: put_private(session, :dirty, false)

    def apply_entry(session, %{type: :call_finished, data: %{call_id: id, outcome: outcome}}) do
      case session.calls[id].executor do
        "edit_file" -> session |> assign(:lint, :stale) |> put_private(:dirty, true)
        "lint" -> assign(session, :lint, outcome)
      end
    end

    def apply_entry(session, %{type: :call_requested, data: %{executor: "lint"}}),
      do: put_private(session, :dirty, false)

    def apply_entry(session, _entry), do: session

    def next_step(session) do
      if session.private.dirty and not busy?(session),
        do: {:propose, [call("lint")]},
        else: :pass
    end
  end

  defmodule Gate do
    use Shifu.Plugin

    def init_session(session, opts), do: put_private(session, :guarded, opts[:guarded])

    def before_append(session, %{type: :call_requested, data: %{executor: executor}} = entry) do
      if executor == session.private.guarded and session.assigns[:lint] == :stale,
        do: {:hold, :waiting_lint},
        else: {:ok, entry}
    end
  end

  @plugins [AutoLint, {Gate, guarded: "deploy"}]

  setup do
    edited = [
      Entry.input_received("m1", "change the login page"),
      Entry.call_requested("edit_file", %{path: "lib/login.ex"}),
      Entry.call_finished(2, :ok, "done")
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
    assert {:propose, [lint]} = AutoLint.next_step(Session.view(s, AutoLint))
    assert Gate.before_append(Session.view(s, Gate), deploy) == {:hold, :waiting_lint}
    assert Gate.before_append(Session.view(s, Gate), lint) == {:ok, lint}

    s = Fold.apply_entries(s, @plugins, [lint])
    assert AutoLint.next_step(Session.view(s, AutoLint)) == :pass

    s = Fold.apply_entries(s, @plugins, [Entry.call_finished(4, :ok, [])])
    assert Gate.before_append(Session.view(s, Gate), deploy) == {:ok, deploy}
  end

  test "the result of a background call arrives after the Run", %{session: s} do
    late = [
      Entry.call_requested("lint", %{}),
      Entry.call_deferred(4, "job-7"),
      Entry.run_finished(:done),
      Entry.call_finished(4, :error, ["unused variable"])
    ]

    s = Fold.apply_entries(s, @plugins, late)

    assert s.assigns.lint == :error
    assert s.run == nil
    assert s.calls == %{}
  end
end
