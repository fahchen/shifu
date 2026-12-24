defmodule Shifu.Examples.Files do
  @moduledoc """
  Lets a model create and change files below a directory, the option `:root`.

  `"new_file"` creates a file, `"edit_file"` replaces a text in one. Neither gets
  near a `.env`.

  Both can tell afterwards whether they were done, so a crash in between leaves no
  question open.
  """

  use Shifu.Plugin

  alias Shifu.Tool

  @tools ["new_file", "edit_file"]

  @impl Shifu.Plugin
  def init(_agent, opts) do
    root = Keyword.fetch!(opts, :root)

    new = %Tool{
      name: "new_file",
      description: "Creates a file. Fails if it exists.",
      schema: schema(["path", "content"]),
      run: fn args, _context -> new(path(root, args), args["content"]) end,
      recover: fn args, _ref, _context -> created(path(root, args), args["content"]) end
    }

    edit = %Tool{
      name: "edit_file",
      description: "Replaces a text that is in the file exactly once.",
      schema: schema(["path", "old", "new"]),
      run: fn args, _context -> edit(path(root, args), args["old"], args["new"]) end,
      recover: fn args, _ref, _context -> edited(path(root, args), args["old"], args["new"]) end
    }

    %{tools: [new, edit]}
  end

  @impl Shifu.Plugin
  def check_entry(_session, %{type: :call_requested, data: %{tool: tool, args: args}})
      when tool in @tools do
    parts = Path.split(args["path"])

    cond do
      ".." in parts or Path.type(args["path"]) != :relative -> {:deny, "outside of the project"}
      Enum.any?(parts, &String.starts_with?(&1, ".env")) -> {:deny, ".env is off limits"}
      true -> :ok
    end
  end

  def check_entry(_session, _entry), do: :ok

  defp schema(fields) do
    %{
      type: "object",
      properties: Map.new(fields, &{&1, %{type: "string"}}),
      required: fields,
      additionalProperties: false
    }
  end

  defp path(root, args), do: Path.join(root, args["path"])

  defp new(path, content) do
    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(path, content, [:exclusive]),
         do: {:ok, "created"}
  end

  defp created(path, content) do
    case File.read(path) do
      {:ok, ^content} -> {:ok, "created"}
      {:error, :enoent} -> :retry
      _somebody_elses_or_half_done -> :unknown
    end
  end

  # Writes a copy first, so there is never half a file.
  defp edit(path, old, new) do
    with {:ok, content} <- File.read(path),
         [before, later] <- String.split(content, old),
         :ok <- File.write(path <> ".new", [before, new, later]),
         :ok <- File.rename(path <> ".new", path) do
      {:ok, "edited"}
    else
      {:error, reason} -> {:error, reason}
      parts -> {:error, "the text is there #{length(parts) - 1} times"}
    end
  end

  defp edited(path, old, new) do
    with {:ok, content} <- File.read(path) do
      case {String.contains?(content, old), String.contains?(content, new)} do
        {true, false} -> :retry
        {false, true} -> {:ok, "edited"}
        _cannot_tell -> :unknown
      end
    end
  end
end
