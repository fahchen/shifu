defmodule Shifu.Examples.Files do
  @moduledoc """
  Lets a model create and change files below a directory, the option `:root`.

  `"new_file"` creates a file, `"edit_file"` replaces a text in one. Neither gets
  near a `.env`. An edit is there as a whole or not at all, so whoever has to know
  what became of one can look.
  """

  use Shifu.Plugin, on_crash: :fail_run

  alias Shifu.Tool

  @tools ["new_file", "edit_file"]

  @impl Shifu.Plugin
  def init(_thread, opts) do
    root = Keyword.fetch!(opts, :root)

    new = %Tool{
      name: "new_file",
      description: "Creates a file. Fails if it exists.",
      input_schema: schema(["path", "content"]),
      output_schema: %{type: "string"},
      run: fn args, _context -> new(path(root, args), args["content"]) end
    }

    edit = %Tool{
      name: "edit_file",
      description: "Replaces a text that is in the file exactly once.",
      input_schema: schema(["path", "old", "new"]),
      output_schema: %{type: "string"},
      run: fn args, _context -> edit(path(root, args), args["old"], args["new"]) end
    }

    %{tools: [new, edit]}
  end

  @impl Shifu.Plugin
  def check_entry(_session, %{type: :call_requested, data: %{tool: tool, args: args}})
      when tool in @tools do
    # Some file systems take `.ENV` for the same file.
    parts = args["path"] |> String.downcase() |> Path.split()

    cond do
      ".." in parts or Path.type(args["path"]) != :relative -> {:deny, "outside of the project"}
      Enum.any?(parts, &String.starts_with?(&1, ".env")) -> {:deny, ".env is off limits"}
      true -> :ok
    end
  end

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

  # Writes a copy first, so there is never half a file.
  defp edit(path, old, new) do
    with {:ok, content} <- File.read(path),
         {:ok, %{mode: mode}} <- File.stat(path),
         [before, later] <- String.split(content, old),
         :ok <- File.write(path <> ".new", [before, new, later]),
         :ok <- File.chmod(path <> ".new", mode),
         :ok <- File.rename(path <> ".new", path) do
      {:ok, "edited"}
    else
      {:error, reason} -> {:error, reason}
      parts -> {:error, "the text is there #{length(parts) - 1} times"}
    end
  end
end
