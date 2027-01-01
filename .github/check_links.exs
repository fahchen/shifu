# Fails if a link in a Markdown file leads to a file or a heading of this repository that isn't
# there. A README that goes into a package names them by their URL on GitHub, so those count too.
#
#     elixir .github/check_links.exs
defmodule CheckLinks do
  @root Path.expand("..", __DIR__)
  @own ~r"^https://github\.com/fahchen/shifu/(blob|tree)/main/"
  @link ~r/(?<!!)\[[^\]]*\]\(([^)\s]+)\)|^\[[^\]]+\]:\s*(\S+)/mu

  def run do
    args = ["-C", @root, "-c", "core.quotePath=false", "ls-files", "-co", "--exclude-standard"]
    {names, 0} = System.cmd("git", args ++ ["*.md"])

    files = for name <- String.split(names, "\n", trim: true), File.regular?(path(name)), do: name

    case for(file <- files, link <- links(file), broken?(file, link), do: "#{file}: #{link}") do
      [] ->
        IO.puts("The links in #{length(files)} files are fine.")

      broken ->
        IO.puts(Enum.join(broken, "\n"))
        System.halt(1)
    end
  end

  defp path(name), do: Path.join(@root, name)

  # Without blocks of code, where a # is no heading.
  defp text(path), do: String.replace(File.read!(path), ~r/^ *```.*?^ *```/msu, "")

  defp links(file) do
    text = file |> path() |> text() |> String.replace(~r/`[^`\n]*`/u, "")
    for [_all | groups] <- Regex.scan(@link, text), do: List.last(groups)
  end

  defp broken?(file, link) do
    here = String.replace(link, @own, @root <> "/")

    if here =~ ~r/^[a-z]+:/ do
      false
    else
      [to | anchor] = here |> URI.decode() |> String.split("#", parts: 2)
      target = if to == "", do: path(file), else: Path.expand(to, Path.dirname(path(file)))

      not File.exists?(target) or
        (anchor != [] and Path.extname(target) == ".md" and hd(anchor) not in anchors(target))
    end
  end

  # The anchors that GitHub gives the headings. One that is there again gets a number.
  defp anchors(path) do
    headings = Regex.scan(~r/^#+ +(.+?) *$/mu, text(path), capture: :all_but_first)

    {anchors, _seen} =
      Enum.map_reduce(headings, %{}, fn [heading], seen ->
        anchor =
          heading
          |> String.replace(~r/\[([^\]]*)\]\([^)]*\)/u, "\\1")
          |> String.downcase()
          |> String.replace(~r/[^\w\- ]/u, "")
          |> String.replace(" ", "-")

        count = Map.get(seen, anchor, 0)
        name = if count == 0, do: anchor, else: "#{anchor}-#{count}"
        {name, Map.put(seen, anchor, count + 1)}
      end)

    anchors
  end
end

CheckLinks.run()
