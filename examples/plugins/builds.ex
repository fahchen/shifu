defmodule Shifu.Examples.Builds do
  @moduledoc """
  Lets the model start builds that run on some service, for hours if need be.

      plugins: [{Builds, service: {MyBuilds, account}}, DefaultLoop]

  The call only starts a build. It returns its number and is over. From then on
  `Shifu.Examples.Builds.Watcher` looks after it, and what becomes of it is an
  input.
  """

  use Shifu.Plugin

  alias Shifu.Tool.Context

  @schema NimbleOptions.new!(
            service: [type: {:tuple, [:atom, :any]}, required: true, redact: true]
          )

  @impl Shifu.Plugin
  def init(thread, opts) do
    {module, account} = service = NimbleOptions.validate!(opts, @schema)[:service]

    start = %Shifu.Tool{
      name: "start_build",
      description: "Starts a build. Its result comes later, as a message.",
      input_schema: %{
        type: "object",
        properties: %{"branch" => %{type: "string"}},
        required: ["branch"]
      },
      output_schema: %{type: "object", properties: %{build: %{type: "integer"}}},
      timeout: 60_000,
      run: fn args, context ->
        case module.start(account, args["branch"], Context.idempotency_key(context)) do
          {:ok, build} -> {:ok, %{build: build}}
          {:error, :no_answer} -> {:unknown, :no_answer}
          {:error, reason} -> {:error, reason}
        end
      end
    }

    %{tools: [start], children: [{__MODULE__.Watcher, thread: thread, service: service}]}
  end
end
