defmodule Shifu.Plugins.Files do
  @moduledoc """
  Lets a model read, create and change text files below a directory.

      plugins: [{Shifu.Plugins.Files, root: "/srv/app"}, ...]

  `read_file` returns what is in a file, or the lines from `start_line` through `end_line`.
  Lines are counted from 1, and both ends are included. `new_file` creates a file, and
  `edit_file` replaces a text that is in it exactly once. An edit is there as a whole or not
  at all, so whoever has to know what became of one can look. Edits of one file wait for
  each other.

  ## Options

    * `:root` - the directory. Required, and not an empty string.
    * `:max_bytes` - how large a file may be to be read or edited, 100,000 by default. A range
      of lines may be read from a larger file, as long as those lines are within the limit.
      What is read goes on the Tape and to the model.

  ## What it keeps the model from

  Paths are relative to the root. `..`, an absolute path and a symbolic link don't lead out of
  it, and a link with an absolute target is refused wherever that is. Anything whose name
  begins with `.env` is off limits, also through a link.

  That is all. It is no sandbox: another process that changes the files at the same moment can
  get around it, and so can a tool that runs commands. To refuse more, or to have somebody
  approve an edit, deny or hold the call in `c:Shifu.Plugin.check_entry/2` of a plugin of your
  own.
  """

  use Shifu.Plugin

  alias Shifu.Plugins.Options
  alias Shifu.Tool

  @impl Shifu.Plugin
  def init(_thread, opts) do
    opts = Options.validate!(opts, [:root, max_bytes: 100_000])
    root = Options.fetch!(opts, :root)
    max = opts[:max_bytes]

    # An empty one would be the directory that the node runs in.
    if not is_binary(root) or root == "",
      do: raise(ArgumentError, ":root has to be a string that isn't empty")

    if not (is_integer(max) and max > 0),
      do: raise(ArgumentError, ":max_bytes has to be a positive integer")

    root = Path.expand(root)

    %{
      tools: [
        read_tool(root, max),
        tool("new_file", "Creates a file. Fails if it exists.", ["path", "content"], fn args ->
          with {:ok, path} <- locate(root, args), do: new(path, args["content"])
        end),
        tool(
          "edit_file",
          "Replaces a text that is in the file exactly once.",
          ["path", "old", "new"],
          fn args ->
            with {:ok, path} <- locate(root, args), do: edit(path, args["old"], args["new"], max)
          end
        )
      ]
    }
  end

  defp read_tool(root, max) do
    %Tool{
      name: "read_file",
      description:
        "Returns what is in a text file. start_line and end_line, counted from 1 and " <>
          "including both, return only those lines.",
      input_schema: %{
        type: "object",
        properties: %{
          "path" => %{type: "string"},
          "start_line" => %{type: "integer", minimum: 1},
          "end_line" => %{type: "integer", minimum: 1}
        },
        required: ["path"],
        additionalProperties: false
      },
      output_schema: %{type: "string"},
      run: fn args, _context ->
        with {:ok, path} <- locate(root, args), do: read_file(path, max, args)
      end
    }
  end

  defp tool(name, description, fields, run) do
    %Tool{
      name: name,
      description: description,
      input_schema: %{
        type: "object",
        properties: Map.new(fields, &{&1, %{type: "string"}}),
        required: fields,
        additionalProperties: false
      },
      output_schema: %{type: "string"},
      run: fn args, _context -> run.(args) end
    }
  end

  # Where it really is, with all links followed.
  defp locate(root, %{"path" => path}) do
    case Path.safe_relative(path, root) do
      {:ok, real} ->
        if secret?(path) or secret?(real),
          do: {:error, ".env is off limits"},
          else: {:ok, Path.join(root, real)}

      :error ->
        {:error, "outside of the project"}
    end
  end

  # Some file systems take `.ENV` for the same file.
  defp secret?(path),
    do: path |> String.downcase() |> Path.split() |> Enum.any?(&String.starts_with?(&1, ".env"))

  defp read_file(path, max, args) do
    if Map.has_key?(args, "start_line") or Map.has_key?(args, "end_line") do
      with {:ok, range} <- range(args), do: read_range(path, max, range)
    else
      read(path, max)
    end
  end

  defp range(args) do
    start = Map.get(args, "start_line", 1)
    finish = Map.get(args, "end_line")

    cond do
      not line?(start) -> {:error, "start_line has to be a positive integer"}
      not (is_nil(finish) or line?(finish)) -> {:error, "end_line has to be a positive integer"}
      is_integer(finish) and start > finish -> {:error, "start_line is after end_line"}
      true -> {:ok, {start, finish}}
    end
  end

  defp line?(number), do: is_integer(number) and number >= 1

  defp read_range(path, max, {start, finish}) do
    with {:ok, %{type: :regular}} <- File.stat(path),
         {:ok, content} <- File.read(path) do
      ranged(content, start, finish, max)
    else
      {:ok, _other} -> {:error, "not a file"}
      {:error, reason} -> {:error, reason}
    end
  end

  defp ranged(content, start, finish, max) do
    lines = lines(content)
    last = finish || length(lines)
    chosen = lines |> Enum.slice((start - 1)..(last - 1)//1) |> IO.iodata_to_binary()

    cond do
      chosen == "" and start > length(lines) ->
        {:error, "the range starts past the end of the file"}

      not String.valid?(chosen) ->
        {:error, "not a text file"}

      byte_size(chosen) > max ->
        {:error, "#{byte_size(chosen)} bytes are more than #{max}"}

      true ->
        {:ok, chosen}
    end
  end

  # Keeps the newline of each line, and a last line that has none.
  defp lines(""), do: []

  defp lines(content) do
    parts = String.split(content, "\n")

    if String.ends_with?(content, "\n"),
      do: with_breaks(Enum.drop(parts, -1), true),
      else: with_breaks(parts, false)
  end

  defp with_breaks([last], ends_with_break?),
    do: [if(ends_with_break?, do: last <> "\n", else: last)]

  defp with_breaks([line | rest], ends_with_break?),
    do: [line <> "\n" | with_breaks(rest, ends_with_break?)]

  # Reading anything but a file, such as a pipe, may never end.
  defp read(path, max) do
    with {:ok, %{type: :regular, size: size}} when size <= max <- File.stat(path),
         {:ok, content} <- File.read(path) do
      if String.valid?(content), do: {:ok, content}, else: {:error, "not a text file"}
    else
      {:ok, %{type: :regular, size: size}} -> {:error, "#{size} bytes are more than #{max}"}
      {:ok, _other} -> {:error, "not a file"}
      {:error, reason} -> {:error, reason}
    end
  end

  defp new(path, content) do
    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(path, content, [:exclusive]),
         do: {:ok, "created"}
  end

  # Two edits in one answer run at the same time, and the later one would undo the other.
  defp edit(path, old, new, max) do
    :global.trans({{__MODULE__, path}, self()}, fn -> replace(path, old, new, max) end, [node()])
  end

  defp replace(path, old, new, max) do
    with {:ok, content} <- read(path, max),
         {:ok, %{mode: mode}} <- File.stat(path),
         [before, later] <- String.split(content, old),
         :ok <- swap(path, [before, new, later], mode) do
      {:ok, "edited"}
    else
      {:error, reason} -> {:error, reason}
      parts -> {:error, "the text is there #{length(parts) - 1} times"}
    end
  end

  # Writes a copy first, so there is never half a file.
  defp swap(path, content, mode) do
    copy = "#{path}.#{Base.encode16(:crypto.strong_rand_bytes(4))}.new"

    with :ok <- File.write(copy, content, [:exclusive]),
         :ok <- File.chmod(copy, mode),
         :ok <- File.rename(copy, path) do
      :ok
    else
      error ->
        _gone = File.rm(copy)
        error
    end
  end
end
