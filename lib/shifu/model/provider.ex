defmodule Shifu.Model.Provider do
  @moduledoc """
  Sends one request to a service that runs models.

  `Shifu.Model` does what is the same for every service, and a provider the
  rest: the format of the request, the connection and the format of the answer.
  To use another service, write a provider and name it in the options of
  `Shifu.Model`.
  """

  alias Shifu.DefaultLoop
  alias Shifu.Model.Conversation

  @typedoc """
  A tool the model may ask for.

  `parameters` is a JSON Schema. The name is that of the executor. Other keys
  are for the provider, such as `strict`.
  """
  @type tool :: %{
          required(:name) => String.t(),
          optional(:description) => String.t(),
          optional(:parameters) => map(),
          optional(atom()) => term()
        }

  @typedoc """
    * `params` - the arguments of the call: the name of the model and its settings
    * `system` - instructions that come before the conversation
    * `turns` - the conversation, never empty when the default loop asks
  """
  @type request :: %{
          params: map(),
          system: String.t() | nil,
          tools: [tool()],
          turns: [Conversation.turn()]
        }

  @typedoc """
  A piece of the answer, as it comes in.

  `:reasoning` is what the model thinks before it answers, if the service shows
  that.
  """
  @type output :: {:text, String.t()} | {:reasoning, String.t()}

  @doc """
  Asks the model and waits for the whole answer.

  An answer that broke off is an error. So is one with a tool call that can't be
  read, because the loop starts every call of an answer. The reason of an error
  is written to the Tape, so it must not contain a key.

  The process may be killed at any time, when the call is stopped. The request
  should end with it.
  """
  @callback request(request(), emit :: (output() -> :ok), opts :: keyword()) ::
              {:ok, DefaultLoop.answer()} | {:error, reason :: term()}
end
