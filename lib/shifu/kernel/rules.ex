defmodule Shifu.Kernel.Rules do
  @moduledoc """
  What the kernel checks before anything else gets to see an entry.

  These hold for every entry on a Tape, whoever it comes from.
  """

  alias Shifu.Entry
  alias Shifu.Plugin
  alias Shifu.Session
  alias Shifu.Session.Call

  @typedoc """
  Why an entry can't be written.

    * `{:duplicate, position}` - it is on the Tape already
    * `:stopping` - the Run or the call is being stopped
    * `:run_stopping` - the Run that is to wait for the call is being stopped
    * `:not_open` - there is no such call, or it is finished
    * `:in_background` - the call is in the background already
    * `:in_foreground` - the call is in the foreground already
    * `:no_run` - a call is requested without a Run, or the Run that is to end isn't open
    * `:run_open` - there is a Run already
    * `:busy` - the Run still waits for a call
  """
  @type violation ::
          {:duplicate, Entry.position()}
          | :stopping
          | :run_stopping
          | :not_open
          | :in_background
          | :in_foreground
          | :no_run
          | :run_open
          | :busy

  @keys %{
    run_started: [:fresh, :kind, :meta],
    run_restarted: [:again, :kept, :meta, :reason, :run],
    run_finished: [:meta, :reason, :run, :status],
    input_received: [:content, :input_id, :meta, :source],
    call_requested: [:args, :background, :meta, :source, :tool],
    call_deferred: [:call_id, :meta],
    call_awaited: [:call_id, :meta],
    call_finished: [:call_id, :meta, :outcome, :value],
    stop_requested: [:meta, :stop_id, :target],
    assigns_changed: [:assigns, :beside, :by, :entry_id, :meta],
    custom_recorded: [:beside, :by, :data, :entry_id, :meta, :name],
    plugins_changed: [:forks, :given, :meta, :plugins, :tools],
    fork_started: [:from, :meta],
    thread_rewound: [:from, :meta, :rewind_id],
    fork_reported: [:at, :calls, :fork, :meta, :outcome, :value],
    fork_closed: [:calls, :meta, :reason],
    session_closed: [:meta]
  }

  # What a plugin may rewrite. Everything else says what the entry is.
  @content [:args, :background, :content, :value, :data, :meta, :assigns]

  @doc "Whether the entry may be written next."
  @spec check(Session.t(), Entry.t()) :: :ok | {:error, violation()}
  def check(%Session{} = session, %Entry{} = entry) do
    case Session.find_duplicate(session, entry) do
      nil -> check(session, entry.type, entry.data)
      position -> {:error, {:duplicate, position}}
    end
  end

  @doc """
  Whether a term is an entry with the data its type asks for.

  Entries built by hand may not be.
  """
  @spec well_formed?(term()) :: boolean()
  def well_formed?(%Entry{type: type, data: data, version: version} = entry)
      when is_map(data) and is_integer(version) do
    keys = Map.keys(data)
    # Only a call that is about a fork has `:fork`.
    keys = if type == :call_requested, do: keys -- [:fork], else: keys

    Enum.sort(keys) == @keys[type] and is_map(data.meta) and
      is_map(Map.get(data, :assigns, %{})) and data[:background] in [nil, true, false] and
      Entry.known_version?(entry)
  end

  def well_formed?(_other), do: false

  @doc "Whether two entries differ in nothing but their content."
  @spec same_identity?(Entry.t(), Entry.t()) :: boolean()
  def same_identity?(%Entry{} = one, %Entry{} = other) do
    one.type == other.type and one.version == other.version and
      Map.drop(one.data, @content) == Map.drop(other.data, @content)
  end

  defp check(%{run: nil}, :run_started, _data), do: :ok
  defp check(_session, :run_started, _data), do: {:error, :run_open}

  # One from inside of another call goes with that.
  defp check(session, :call_requested, %{source: {:call, holder}} = data) do
    case open_call(session, holder) do
      nil -> {:error, :not_open}
      %Call{stopping: true} -> {:error, :stopping}
      %Call{mode: :background} -> if(data.background, do: :ok, else: {:error, :no_run})
      %Call{} -> :ok
    end
  end

  defp check(%{run: nil}, :call_requested, _data), do: {:error, :no_run}
  defp check(%{run: %{stopping: true}}, :call_requested, _data), do: {:error, :stopping}

  defp check(session, :call_deferred, data) do
    case open_call(session, data.call_id) do
      nil -> {:error, :not_open}
      %Call{mode: :background} -> {:error, :in_background}
      %Call{stopping: true} -> {:error, :stopping}
      %Call{} -> :ok
    end
  end

  defp check(session, :call_awaited, data) do
    case open_call(session, data.call_id) do
      nil -> {:error, :not_open}
      %Call{stopping: true} -> {:error, :stopping}
      %Call{mode: :foreground} -> {:error, :in_foreground}
      %Call{} -> may_await(session)
    end
  end

  defp check(session, :call_finished, data),
    do: if(open_call(session, data.call_id), do: :ok, else: {:error, :not_open})

  defp check(_session, :stop_requested, %{target: :run}), do: :ok

  defp check(session, :stop_requested, data) do
    case open_call(session, data.target) do
      nil -> {:error, :not_open}
      %Call{stopping: true} -> {:error, :stopping}
      %Call{} -> :ok
    end
  end

  # With any other status, what is still open ends with the Run.
  defp check(%{run: %{id: run}} = session, :run_finished, %{run: run, status: status}),
    do: if(status == :completed and Plugin.busy?(session), do: {:error, :busy}, else: :ok)

  defp check(%{run: %{id: run}}, :run_restarted, %{run: run}), do: :ok

  defp check(_session, type, _data) when type in [:run_finished, :run_restarted],
    do: {:error, :no_run}

  defp check(_session, _type, _data), do: :ok

  defp may_await(%{run: nil}), do: {:error, :no_run}
  defp may_await(%{run: %{stopping: true}}), do: {:error, :run_stopping}
  defp may_await(_session), do: :ok

  defp open_call(session, call_id) do
    case session.calls do
      %{^call_id => %Call{outcome: nil} = call} -> call
      _other -> nil
    end
  end
end
