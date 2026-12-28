defmodule Shifu.Branching do
  @moduledoc """
  Lets the model work in branches and leave a part of its work behind, with the
  tools `fork`, `mark` and `rewind`. Without this plugin it has none of them.

      plugins: [Shifu.Branching, {Shifu.Model, model}, Shifu.DefaultLoop]

  `fork` takes a `task` and has a branch work on it, see `Shifu.fork/3`. The branch
  goes on with the conversation, or with `blank: true` starts a new one. Several of
  one answer work at once, and what each concludes is the result of its call. With
  `background: true` the model goes on meanwhile. `config` is one of the names that
  the application has given under `:branches`; the model can't pass plugins, pick a
  position, or take over what a branch has. An application that doesn't want a
  branch denies the call in `c:Shifu.Plugin.check_entry/2`.

  `rewind` takes a `summary` of what was done and found out, and takes the whole
  Session back, see `Shifu.rewind/3`: to right after the last input, or, with `to`,
  to a mark. There the summary arrives as an input, followed by the names of the
  tools that ran in the part that was left, because what they changed outside of
  the Session, such as files, stays.

  An input that the model hasn't seen is never left behind. If one has come since
  the model was asked for the answer with the `rewind`, the call fails with
  `:new_input`: the model sees the input next, and can ask again.

  A mark is right after the answer that made it, once all of its calls have ended.

  Nothing limits how far back the model may go, so it can leave behind what the
  user has said, or a plugin that was added later. An application that doesn't want
  that denies the call of `rewind` in `c:Shifu.Plugin.check_entry/2`.

  Nothing limits how often it goes back either, and each summary counts as a new
  input, so `Shifu.DefaultLoop` starts over in counting calls that keep failing.
  An application that wants a limit denies the call there as well.
  """

  use Shifu.Plugin

  alias Shifu.Entry
  alias Shifu.Tool

  @own ["mark", "rewind"]

  @impl Shifu.Plugin
  def init(_agent, _opts) do
    %{tools: [fork(), mark(), rewind()], private: %{naming: [], ran: []}}
  end

  # The names of marks are in `assigns`, where the tool can see them.
  @impl Shifu.Plugin
  def apply_entry(session, %{type: :call_finished, data: data} = entry) do
    call = session.calls[data.call_id]

    session
    |> ran(entry, call)
    |> naming(data, call)
    |> place(entry)
  end

  def apply_entry(session, entry), do: place(session, entry)

  @impl Shifu.Plugin
  def prepare_entry(
        session,
        %{type: :input_received, data: %{input_id: {:rewind, _branch, _call}} = data} = entry
      ) do
    %{meta: %{rewound_to: to}, content: text} = data

    case for({position, tool} <- Enum.reverse(session.private.ran), position > to, do: tool) do
      [] -> entry
      tools -> put_in(entry.data.content, text <> hint(tools))
    end
  end

  def prepare_entry(_session, entry), do: entry

  defp hint(tools) do
    names = tools |> Enum.uniq() |> Enum.join(", ")

    "\n\nThese tools ran in the part that was left behind: #{names}. " <>
      "What they changed, such as files, has not been taken back."
  end

  # Not the call that is going back, whatever its tool is called.
  defp ran(session, %{data: %{value: %{rewound_to: _to}}}, _call), do: session

  defp ran(session, %Entry{position: position, data: %{outcome: outcome}}, call) do
    if outcome != :denied and call.tool not in @own and is_map_key(session.tools, call.tool),
      do: put_private(session, :ran, [{position, call.tool} | session.private.ran]),
      else: session
  end

  defp naming(session, %{outcome: :ok}, %{tool: "mark", args: %{"name" => name}}),
    do: put_private(session, :naming, [name | session.private.naming])

  defp naming(session, _data, _call), do: session

  # Once no call of the answer is open, so going back there leaves none of them out.
  defp place(%{private: %{naming: [_first | _more] = names}} = session, entry) do
    if busy?(session) do
      session
    else
      marks = Map.merge(marks(session), Map.new(names, &{&1, entry.position}))

      session
      |> assign(:marks, marks)
      |> put_private(:naming, [])
    end
  end

  defp place(session, _entry), do: session

  defp marks(session), do: Map.get(session.assigns, :marks, %{})

  defp fork do
    %Tool{
      name: "fork",
      description:
        "Has a branch of you work on a task, and gives you what it concludes. Ask " <>
          "for several in one answer to have them work at once.",
      input_schema: %{
        type: "object",
        properties: %{
          task: %{type: "string", description: "What the branch is told to do."},
          blank: %{
            type: "boolean",
            description: "Start without the conversation so far, so the task has to say all."
          },
          background: %{type: "boolean", description: "Go on without waiting for it."},
          config: %{type: "string", description: "The name of a setup for the branch."}
        },
        required: ["task"]
      },
      run: :fork
    }
  end

  defp mark do
    %Tool{
      name: "mark",
      description:
        "Marks this point, so that rewind can go back to it. Do that before you try " <>
          "something that you may want to leave behind.",
      input_schema: %{
        type: "object",
        properties: %{name: %{type: "string"}},
        required: ["name"]
      },
      run: fn _args, _context -> :ok end
    }
  end

  defp rewind do
    %Tool{
      name: "rewind",
      description:
        "Leaves your recent work out of the conversation, to keep it short or to try " <>
          "another way. Only your summary remains of it, so put into it what you did " <>
          "and what you found out. Files and other things you changed stay as they are.",
      input_schema: %{
        type: "object",
        properties: %{
          summary: %{type: "string"},
          to: %{
            type: "string",
            description: "The name of a mark. Without it, back to the last input."
          }
        },
        required: ["summary"]
      },
      run: &go_back/2
    }
  end

  defp go_back(%{"summary" => summary, "to" => name}, context) do
    case marks(context.session) do
      %{^name => position} -> {:rewind, position, summary}
      _others -> {:error, "there is no mark named #{inspect(name)}"}
    end
  end

  defp go_back(%{"summary" => summary}, _context), do: {:rewind, :last_input, summary}
end
