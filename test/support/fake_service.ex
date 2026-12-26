defmodule Shifu.FakeService do
  @moduledoc """
  A Req adapter that returns scripted responses without opening a socket.

  Each request uses the next script, reusing the last script when requests exceed
  the list. Requests and stream lifecycle events are sent to the process that
  called `start/1`.
  """

  @type header :: {String.t(), String.t()}
  @type step ::
          {:stream, pos_integer(), [header()]}
          | {:response, pos_integer(), iodata(), [header()]}
          | {:send, iodata()}
          | {:repeat, iodata()}
          | {:trailers, [header()]}
          | {:error, term()}
          | :until_closed
  @type script :: [step()] | (map() -> [step()])

  @spec start([script()]) :: %{url: String.t(), options: keyword()}
  def start(scripts) do
    owner = self()

    state =
      ExUnit.Callbacks.start_supervised!(
        Supervisor.child_spec({Agent, fn -> {scripts, 0} end}, id: make_ref())
      )

    plugin = fn request ->
      Req.Request.put_private(request, :shifu_fake_service, {owner, state})
    end

    %{url: "http://example.test", options: [adapter: __MODULE__, plugins: [plugin]]}
  end

  def run(request) do
    {owner, state} = Req.Request.get_private(request, :shifu_fake_service)
    {number, script} = next_script(state, request)
    # First this: whoever asks may be ended as soon as the answer begins.
    send(owner, {:request, number, request_map(request)})
    response(request, script, number, owner)
  end

  def stop(pid) do
    send(pid, :stop)
    :ok
  end

  @spec stream(pos_integer(), [header()]) :: step()
  def stream(status \\ 200, headers \\ [{"content-type", "text/event-stream"}]),
    do: {:stream, status, headers}

  @spec events([map() | String.t()]) :: step()
  def events(events), do: {:send, Enum.map(events, &["data: ", event(&1), "\n\n"])}

  @spec respond(pos_integer(), iodata(), [header()]) :: step()
  def respond(status, body, headers \\ []), do: {:response, status, body, headers}

  defp next_script(state, request) do
    {number, script} =
      Agent.get_and_update(state, fn {scripts, count} ->
        index = min(count, length(scripts) - 1)
        {{count + 1, Enum.at(scripts, index, [])}, {scripts, count + 1}}
      end)

    script = if is_function(script, 1), do: script.(request_map(request)), else: script
    {number, script}
  end

  defp response(request, script, number, owner) do
    {status, headers, steps, has_response?} = script_response(script)

    case steps do
      [{:error, reason} | _remaining] when not has_response? ->
        {request, %Req.TransportError{reason: reason}}

      _steps ->
        async_response(request, status, headers, steps, number, owner)
    end
  end

  defp script_response([{:stream, status, headers} | steps]), do: {status, headers, steps, true}

  defp script_response([{:response, status, body, headers} | steps]),
    do: {status, headers, [{:send, body} | steps], true}

  defp script_response(steps), do: {200, [], steps, false}

  defp async_response(request, status, headers, steps, number, owner) do
    ref = make_ref()
    caller = self()
    producer = spawn(fn -> produce(caller, owner, ref, steps, number) end)

    async = %Req.Response.Async{
      pid: caller,
      ref: ref,
      stream_fun: fn ^ref, message ->
        case message do
          {^ref, {:data, _chunk}} -> send(producer, {ref, :next})
          {^ref, {:trailers, _trailers}} -> send(producer, {ref, :next})
          _message -> :ok
        end

        parse_message(ref, message)
      end,
      cancel_fun: fn ^ref ->
        send(producer, :cancel)
        :ok
      end
    }

    {request, Req.Response.new(status: status, headers: headers, body: async)}
  end

  defp produce(caller, owner, ref, steps, number) do
    monitor = Process.monitor(caller)
    produce_steps(caller, owner, ref, steps, number, monitor)
  end

  defp produce_steps(caller, owner, ref, [{:send, data} | steps], number, monitor) do
    send(caller, {ref, {:data, IO.iodata_to_binary(data)}})

    wait(caller, owner, ref, number, monitor, fn ->
      produce_steps(caller, owner, ref, steps, number, monitor)
    end)
  end

  defp produce_steps(caller, owner, ref, [{:repeat, data} | steps], number, monitor) do
    send(owner, {:repeating, number, self()})
    repeat(caller, owner, ref, IO.iodata_to_binary(data), steps, number, monitor)
  end

  defp produce_steps(caller, owner, ref, [{:trailers, headers} | steps], number, monitor) do
    send(caller, {ref, {:trailers, headers}})

    wait(caller, owner, ref, number, monitor, fn ->
      produce_steps(caller, owner, ref, steps, number, monitor)
    end)
  end

  defp produce_steps(caller, _owner, ref, [{:error, reason} | _remaining], _number, _monitor),
    do: send(caller, {ref, {:error, reason}})

  defp produce_steps(caller, owner, _ref, [:until_closed | _remaining], number, monitor),
    do: wait(caller, owner, nil, number, monitor)

  defp produce_steps(caller, _owner, ref, [], _number, _monitor),
    do: send(caller, {ref, :done})

  defp repeat(caller, owner, ref, data, steps, number, monitor) do
    send(caller, {ref, {:data, data}})

    wait(
      caller,
      owner,
      ref,
      number,
      monitor,
      fn -> repeat(caller, owner, ref, data, steps, number, monitor) end,
      fn -> produce_steps(caller, owner, ref, steps, number, monitor) end
    )
  end

  defp wait(caller, owner, ref, number, monitor, next \\ nil, stop \\ nil) do
    receive do
      {^ref, :next} when is_function(next, 0) -> next.()
      :stop when is_function(stop, 0) -> stop.()
      :cancel -> send(owner, {:closed, number})
      {:DOWN, ^monitor, :process, ^caller, _reason} -> send(owner, {:closed, number})
    end
  end

  defp parse_message(ref, {ref, {:data, data}}), do: {:ok, [data: data]}
  defp parse_message(ref, {ref, {:trailers, headers}}), do: {:ok, [trailers: headers]}
  defp parse_message(ref, {ref, :done}), do: {:ok, [:done]}

  defp parse_message(ref, {ref, {:error, reason}}),
    do: {:error, %Req.TransportError{reason: reason}}

  defp request_map(request) do
    body = if request.body, do: IO.iodata_to_binary(request.body), else: ""

    %{
      method: request.method |> Atom.to_string() |> String.upcase(),
      path: request.url.path,
      headers:
        Map.new(request.headers, fn {name, value} -> {name, IO.iodata_to_binary(value)} end),
      body: body,
      options: request.options
    }
  end

  defp event(event) when is_binary(event), do: event
  defp event(event), do: JSON.encode!(event)
end
