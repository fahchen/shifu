defmodule Shifu.Kernel.Requests do
  @moduledoc """
  What the agent or the branch has asked the `Shifu.Kernel.TapeWriter` and not
  heard back. How long that may take is up to the agent, see `Shifu.Kernel.Limits`.
  """

  use TypedStructor

  alias Shifu.Kernel.Names
  alias Shifu.Kernel.TapeWriter

  typed_structor do
    field :session_id, String.t(), enforce: true
    field :asked, :gen_server.request_id_collection(), enforce: true
  end

  @doc "Nothing is asked yet."
  @spec new(String.t()) :: t()
  def new(session_id),
    do: %__MODULE__{session_id: session_id, asked: :gen_server.reqids_new()}

  @doc "Sends a request. A writer that is missing answers with an error by itself."
  @spec ask(t(), TapeWriter.request(), term()) :: t()
  def ask(%__MODULE__{} = requests, request, label) do
    writer = Names.via({:tape_writer, requests.session_id})
    %{requests | asked: :gen_server.send_request(writer, request, label, requests.asked)}
  end

  @doc """
  Whether the message answers a request. `{:error, reason}` is the answer for a
  writer that is gone.
  """
  @spec answer(t(), message :: term()) :: {:ok, label :: term(), answer :: term(), t()} | :none
  def answer(%__MODULE__{} = requests, message) do
    case :gen_server.check_response(message, requests.asked, true) do
      {response, label, asked} -> {:ok, label, read(response), %{requests | asked: asked}}
      _not_an_answer -> :none
    end
  end

  defp read({:reply, answer}), do: answer
  defp read({:error, {reason, _writer}}), do: {:error, reason}
end
