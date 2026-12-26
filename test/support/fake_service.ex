defmodule Shifu.FakeService do
  @moduledoc """
  A Req adapter that plays a service without opening a socket.

  It sends what the test spells out and nothing else: the status, the headers and
  every piece of the body, byte by byte as the service would write them. It adds no
  defaults, and knows nothing about JSON or events.

  A test gives one answer for each request it expects. One more request raises, and
  also fails the test when it ends. `start([])` is a service that nobody may ask. A
  function answers any number of requests by what they say.

  The process that called `start/1` gets these messages:

    * `{:request, number, request}` - the request as it would go out
    * `{:repeating, number, service}` - the service has come to a `:repeat`, which goes
      on until `stop/1`
    * `{:closed, number}` - whoever asked is gone or has heard enough, while the service
      was at a `:repeat` or `:until_closed`
  """

  @type header :: {String.t(), String.t()}
  @type request :: %{
          method: atom(),
          url: String.t(),
          headers: %{String.t() => [String.t()]},
          body: binary(),
          options: map()
        }
  @type step ::
          {:send, iodata()}
          | {:repeat, iodata()}
          | {:trailers, [header()]}
          | {:error, term()}
          | :until_closed
  @type answer :: [{:response, pos_integer(), [header()]} | step()] | [{:error, term()}]

  @doc "The options for `Req` with which a request comes here."
  @spec start([answer()] | (request() -> answer())) :: keyword()
  def start(answers) do
    count = :atomics.new(1, [])
    if is_list(answers), do: ExUnit.Callbacks.on_exit(fn -> check(count, answers) end)

    service = %{owner: self(), count: count, answers: answers}
    [adapter: __MODULE__, plugins: [&Req.Request.put_private(&1, :fake_service, service)]]
  end

  @doc "Ends a `:repeat`. The service goes on with the next step."
  @spec stop(pid()) :: :ok
  def stop(service) do
    send(service, :stop)
    :ok
  end

  @doc false
  @spec run(Req.Request.t()) :: {Req.Request.t(), Req.Response.t() | Exception.t()}
  def run(request) do
    %{owner: owner, count: count, answers: answers} =
      Req.Request.get_private(request, :fake_service)

    number = :atomics.add_get(count, 1, 1)
    seen = seen(request)
    asked = {:request, number, seen}

    case answer_to(answers, number, seen) do
      [{:response, status, headers} | steps] ->
        service = serve(steps, %{owner: owner, number: number, asked: asked})
        hear(service, {request, Req.Response.new(status: status, headers: headers)})

      [{:error, reason}] ->
        send(owner, asked)
        {request, %Req.TransportError{reason: reason}}
    end
  end

  defp seen(request) do
    %{
      method: request.method,
      url: URI.to_string(request.url),
      headers: Map.new(request.headers),
      body: IO.iodata_to_binary(request.body),
      options: request.options
    }
  end

  defp answer_to(answers, _number, seen) when is_function(answers, 1), do: answers.(seen)

  defp answer_to(answers, number, _seen),
    do: Enum.at(answers, number - 1) || raise("no answer in the test for request #{number}")

  # The error above may have gone unnoticed, as one of many that are tried again.
  defp check(count, answers) do
    number = :atomics.get(count, 1)
    if number > length(answers), do: raise("no answer in the test for request #{number}")
  end

  defp serve(steps, to) do
    to = Map.merge(to, %{reader: self(), ref: make_ref()})

    service =
      spawn(fn ->
        # Whoever asks may be ended from here on, so watch them before anybody knows.
        Process.monitor(to.reader)
        send(to.owner, to.asked)
        play(steps, to)
      end)

    {to.ref, service}
  end

  # Like `Req.Finch` with a function for `:into`, in the process that asks.
  defp hear({ref, pid} = service, {request, response}) do
    receive do
      {^ref, {:data, data}} ->
        case request.into.({:data, data}, {request, response}) do
          {:cont, heard} ->
            hear(service, heard)

          {:halt, heard} ->
            cancel(ref, pid)
            heard
        end

      {^ref, {:trailers, headers}} ->
        hear(service, {request, %{response | trailers: Map.new(headers)}})

      {^ref, :done} ->
        {request, response}

      {^ref, {:error, reason}} ->
        {request, %Req.TransportError{reason: reason}}
    end
  end

  defp play([], to), do: tell(to, :done)
  defp play([{:error, reason}], to), do: tell(to, {:error, reason})

  defp play([:until_closed], to) do
    receive do: (_closed -> closed(to))
  end

  defp play([{:repeat, data} | steps], to) do
    send(to.owner, {:repeating, to.number, self()})
    repeat(data, steps, to)
  end

  defp play([{:send, data} | steps], to) do
    tell(to, {:data, IO.iodata_to_binary(data)})
    play(steps, to)
  end

  defp play([{:trailers, headers} | steps], to) do
    tell(to, {:trailers, headers})
    play(steps, to)
  end

  defp repeat(data, steps, to) do
    tell(to, {:data, IO.iodata_to_binary(data)})

    receive do
      :stop -> play(steps, to)
      _closed -> closed(to)
    after
      1 -> repeat(data, steps, to)
    end
  end

  defp tell(to, message), do: send(to.reader, {to.ref, message})
  defp closed(to), do: send(to.owner, {:closed, to.number})

  defp cancel(ref, service) do
    monitor = Process.monitor(service)
    send(service, :cancel)
    receive do: ({:DOWN, ^monitor, :process, ^service, _reason} -> flush(ref))
  end

  defp flush(ref) do
    receive do
      {^ref, _part} -> flush(ref)
    after
      0 -> :ok
    end
  end
end
