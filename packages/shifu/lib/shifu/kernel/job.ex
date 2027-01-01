defmodule Shifu.Kernel.Job do
  @moduledoc """
  One thing that a line has another process do for it: compute a group of entries, or find
  out what one is to be.

  The thread of the line has one at a time, see `Shifu.Kernel.Groups`. What belongs to the
  open Run is done by the process of that, `Shifu.Kernel.Run`, and all else by a task. What
  this module computes doesn't depend on which of them it is.

  What somebody asked for waits in the thread until its turn comes, and is answered once.
  Everything else follows from the state of the line. So if such a job comes to nothing, the
  thread finds it again when it looks at what is due.

  ## What a job is about

    * `{:push, entry, kind}` - what the next Run has taken of what was pushed, see
      `Shifu.Kernel.Queue`, and what that is for
    * `{:request, request}` - what doesn't wait for the next Run
    * `{:look_back, entry}` - what the line has where a rewind of the application goes back to
    * `{:change, {setup, rewind?}}` - whether the list of plugins may change now, or that
      rewind be written
    * `{:result, entry, added}` - how a call has ended
    * `{:rewind, call_id, wanted}` - what the line has where a tool wants to go back to
    * `{:go_back, call_id, rewind, setup}` - that rewind, once its plugins are ready
    * `:look` - what to do next
    * `{:open, from}` - what a fork goes on from
  """

  use TypedStructor

  alias Shifu.Entry
  alias Shifu.Kernel.Draft
  alias Shifu.Kernel.Group
  alias Shifu.Kernel.Lines
  alias Shifu.Kernel.ModelRewind
  alias Shifu.Kernel.PluginList
  alias Shifu.Kernel.Setup
  alias Shifu.Kernel.State
  alias Shifu.Kernel.Storage
  alias Shifu.PluginCrash
  alias Shifu.Session
  alias Shifu.Tape

  typed_structor do
    @typedoc """
      * `from` - who waits for an answer, `nil` for nobody
      * `once?` - it can't wait for a plugin that breaks, so each callback has one try, and no
        plugin is given up
      * `begun?` - its turn has come before, so it isn't refused any more while the storage is
        down
    """

    field :about, about(), enforce: true
    field :from, Shifu.Kernel.Runtime.from()
    field :once?, boolean(), default: false
    field :begun?, boolean(), default: false
  end

  @type request ::
          {:take | :stop | :call_now, Entry.t()}
          | {:background, Entry.call_id(), meta :: map()}
          | {:foreground, Entry.call_id()}

  @type about ::
          {:push, Entry.t(), Entry.kind()}
          | {:request, request()}
          | {:look_back, Entry.t()}
          | {:change, {Setup.t(), rewind? :: boolean()}}
          | {:result, Entry.t(), added :: [Entry.t()]}
          | {:rewind, Entry.call_id(), ModelRewind.wanted()}
          | {:go_back, Entry.call_id(), map(), Setup.t() | :kept}
          | :look
          | {:open, Entry.from() | nil}

  @typedoc "What it needs to know besides the state."
  @type context :: %{
          tape: Tape.t(),
          initial: State.t(),
          list: PluginList.t()
        }

  @typedoc "What came of it. If the draft has entries, they are to be written."
  @type result :: {answer :: term(), Draft.t()}

  @doc "Whether somebody waits for it, so that it can't be found again."
  @spec asked?(t()) :: boolean()
  def asked?(%__MODULE__{about: about}),
    do: is_tuple(about) and elem(about, 0) in [:request, :look_back, :change, :go_back]

  @doc "Whether it is about what the Tape has, and asks no plugin."
  @spec only_reads?(t()) :: boolean()
  def only_reads?(%__MODULE__{about: about}),
    do: is_tuple(about) and elem(about, 0) in [:open, :look_back, :rewind]

  @doc "The call that it is about, `nil` if it isn't about the end of one."
  @spec call_id(t()) :: Entry.call_id() | nil
  def call_id(%__MODULE__{about: {:result, entry, _added}}), do: entry.data.call_id
  def call_id(%__MODULE__{about: {:rewind, id, _wanted}}), do: id
  def call_id(%__MODULE__{about: {:go_back, id, _rewind, _setup}}), do: id
  def call_id(%__MODULE__{}), do: nil

  @doc "Computes it from an empty draft. Plugins are asked the way the draft says."
  @spec compute(t(), Draft.t(), context()) :: result()
  def compute(%__MODULE__{about: about}, %Draft{} = draft, context),
    do: compute_about(about, draft, context)

  defp compute_about(:look, draft, _context), do: Group.next(draft)

  defp compute_about({:result, entry, added}, draft, _context),
    do: Group.take(draft, entry, added)

  defp compute_about({:push, entry, kind}, draft, context), do: push(entry, kind, draft, context)
  defp compute_about({:request, request}, draft, _context), do: request(request, draft)

  defp compute_about({:look_back, entry}, draft, context),
    do: {look_back(draft.state, entry, context), draft}

  # Something may have started while the plugins said what they bring.
  defp compute_about({:change, {_setup, true}}, draft, _context),
    do: {if(busy?(draft.state), do: {:error, :busy}, else: :ok), draft}

  defp compute_about({:change, {setup, false}}, %{state: state} = draft, _context) do
    # Between two Runs nothing is open, but the line isn't idle.
    works? = busy?(state) or not draft.fresh?
    {if(works? and Setup.removes?(setup, state), do: {:error, :busy}, else: :ok), draft}
  end

  defp compute_about({:rewind, _id, wanted}, draft, context),
    do: {ModelRewind.target(context, draft.state, wanted), draft}

  defp compute_about({:go_back, id, rewind, setup}, draft, _context),
    do: ModelRewind.group(draft, id, rewind, setup)

  defp compute_about({:open, from}, %{state: %{lines: lines, session: session}} = draft, context) do
    from = from || Lines.tip(lines, Lines.parent(session.line))
    {Storage.target(context.tape, context.initial, from), draft}
  end

  defp request({:take, entry}, draft), do: Group.take(draft, entry)

  # From inside of another call, or of a process of a plugin.
  defp request({:call_now, entry}, draft) do
    background? = Session.background?(draft.state.session, entry)
    Group.take(draft, put_in(entry.data.background, background?))
  end

  defp request({:background, id, meta}, draft),
    do: Group.take(draft, Entry.call_deferred(id, meta))

  defp request({:foreground, id}, draft), do: Group.take(draft, Entry.call_awaited(id))

  # What was sent before is taken as it is: the name of a list may be gone by now.
  defp push(entry, kind, %{state: state} = draft, %{list: list}) do
    with nil <- Session.find_duplicate(state.session, entry),
         {:ok, entry} <- opening(entry, state, list) do
      Group.take(draft, entry, [], kind)
    else
      {:error, reason} -> {{:error, reason}, draft}
      position -> {{:error, {:duplicate, position}}, draft}
    end
  end

  # A fork is written with a list of plugins, never with the name of one. It may go on from
  # any position on the path of the line.
  defp opening(
         %{data: %{fork: true, args: args}} = entry,
         %{lines: lines, session: session},
         list
       ) do
    if args.from == nil or Lines.on_path?(lines, Lines.tip(lines, session.line), args.from) do
      with {:ok, args} <- PluginList.for_fork(list, args),
           do: {:ok, put_in(entry.data.args, args)}
    else
      {:error, {:no_such_position, args.from}}
    end
  end

  defp opening(entry, _state, _list), do: {:ok, entry}

  defp look_back(%{session: session} = state, entry, context) do
    %{from: position} = entry.data

    cond do
      Session.find_duplicate(session, entry) -> :written
      busy?(state) -> {:error, :busy}
      goes_back_to?(state, position) -> Storage.target(context.tape, context.initial, position)
      true -> {:error, {:no_such_position, position}}
    end
  end

  # A fork that hasn't reported has something open, or is about to.
  defp busy?(%{lines: lines, session: %{line: line} = session}) do
    Session.open?(session) or Lines.running?(lines, line) or
      (line != Lines.main() and Lines.how(lines, line) != :idle)
  end

  # Where the line has been, and where an idle fork is: to go there takes over what that one
  # has. A fork keeps what it was told.
  defp goes_back_to?(%{lines: lines, session: session} = state, {of, _number} = position) do
    (Lines.been_at?(lines, session.line, position) and
       not ModelRewind.before_told?(state, position)) or
      (Lines.below?(of, session.line) and Lines.how(lines, of) == :idle and
         Lines.tip(lines, of) == position)
  end

  @doc "What the application hears of what it sent and wasn't written, `nil` for a push."
  @spec refusal(request() | nil, Group.refusal() | {:error, term()}) :: Shifu.reply()
  def refusal(_request, {:error, {:duplicate, _position}}), do: :ok
  def refusal(_request, {:rejected, _reason} = rejected), do: rejected
  def refusal(_request, {:held, _reason} = held), do: {:error, held}
  def refusal(_request, {:crash, %PluginCrash{} = crash}), do: {:error, crash}
  def refusal({:background, _id, _meta}, {:error, :in_background}), do: :ok
  def refusal({:background, _id, _meta}, {:error, violation}), do: {:rejected, violation}
  def refusal({:foreground, _id}, {:error, :in_foreground}), do: :ok
  # The next Run can wait for it.
  def refusal({:foreground, _id}, {:error, :run_stopping} = error), do: error
  def refusal({:foreground, _id}, {:error, violation}), do: {:rejected, violation}
  # The next Run can have it.
  def refusal(_request, {:error, violation}), do: {:error, violation}
end
