defmodule Shifu.Plugins.Model.Provider do
  @moduledoc """
  Sends one request to a service that runs models.

  `Shifu.Plugins.Model` does what is the same for every service, and a provider the
  rest: the format of the request, the connection and the format of the answer.
  To use another service, write a provider and name it in the options of
  `Shifu.Plugins.Model`. If the service wants more back than text and tools, see
  `Shifu.Plugins.Model.Native`.
  """

  alias Shifu.Plugins.DefaultLoop
  alias Shifu.Plugins.Model.Conversation
  alias Shifu.Tool

  @typedoc "A tool the model may ask for, as in the `tools` of `Shifu.Session`."
  @type tool :: %{
          name: String.t(),
          description: String.t() | nil,
          input_schema: map(),
          output_schema: map()
        }

  @typedoc """
    * `params` - the arguments of the call: the name of the model and its settings
    * `system` - instructions that come before the conversation
    * `messages` - the conversation, never empty when the default loop asks
  """
  @type request :: %{
          params: map(),
          system: String.t() | nil,
          tools: [tool()],
          messages: [Conversation.message()]
        }

  @typedoc """
  A piece of the answer, as it comes in.

  `:reasoning` is what the model thinks before it answers, if the service shows
  that.
  """
  @type output :: {:text, String.t()} | {:reasoning, String.t()}

  @typedoc "What `c:init/1` makes of the options."
  @type config :: term()

  @doc """
  Checks the options, once when the Session starts. If they hold references to
  secrets or variables, `Shifu.Plugins.Model` calls it without them then, and again with the
  values for each request, see there.

  It raises if they are wrong. The message goes to the application and maybe to
  the log, so it must not contain a key. What has to be a secret should be a
  function anyway, see `Shifu.Plugins.Model.OpenAI`.
  """
  @callback init(opts :: keyword()) :: config()

  @doc """
  Asks the model and waits for the whole answer.

  An answer that broke off is an error. So is one with a tool call that can't be
  read, because the loop starts every call of an answer. The reason of an error
  is written to the Tape, so it must not contain a key.

  The request is sent again after an error. The reason can say that this is no
  use, or how long to wait, see `t:Shifu.Tool.failure/0`.

  The process may be killed at any time, when the call is stopped. The request
  should end with it.
  """
  @callback request(request(), emit :: (output() -> :ok), config()) ::
              {:ok, DefaultLoop.answer()} | {:error, Tool.failure()}
end
