# Fails unless a GitHub Release tag names one Hex package, that package's mix.exs has the
# same version, and its CHANGELOG has a heading for it.
#
#     elixir .github/release.exs shifu-v0.1.0
#     elixir .github/release.exs shifu_plugins-v0.1.0
defmodule Release do
  @root Path.expand("..", __DIR__)
  # Longer name first: `shifu` is a prefix of `shifu_plugins`.
  @packages ~w(shifu_plugins shifu)
  @version ~r/\A\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?\z/

  def run([tag]) do
    {package, version} = parse(tag)
    dir = Path.join(["packages", package])
    mix_version = mix_version(dir)
    changelog = Path.join([@root, dir, "CHANGELOG.md"])

    errors =
      []
      |> mismatch(mix_version, version, "#{dir}/mix.exs has #{mix_version}, the tag has #{version}")
      |> missing_changelog(changelog, version, dir)
      |> missing_package_file(dir)

    case errors do
      [] ->
        emit(package, dir, version)
        IO.puts("#{package} #{version} matches #{dir}/mix.exs and CHANGELOG.md.")

      errors ->
        IO.puts(Enum.join(Enum.reverse(errors), "\n"))
        System.halt(1)
    end
  end

  def run(_args) do
    IO.puts("usage: elixir .github/release.exs <package>-v<version>")
    System.halt(1)
  end

  defp parse(tag) do
    Enum.find_value(@packages, fn package ->
      prefix = package <> "-v"

      if String.starts_with?(tag, prefix) do
        version = String.replace_prefix(tag, prefix, "")

        if version =~ @version do
          {package, version}
        else
          fail("the tag #{tag} has no version of the form 0.1.0")
        end
      end
    end) || fail("the tag #{tag} isn't shifu-vX.Y.Z or shifu_plugins-vX.Y.Z")
  end

  defp mix_version(dir) do
    mix = Path.join([@root, dir, "mix.exs"])

    case Regex.run(~r/@version\s+"([^"]+)"/, File.read!(mix)) do
      [_, version] -> version
      _ -> fail("#{dir}/mix.exs has no @version")
    end
  end

  defp mismatch(errors, same, same, _message), do: errors
  defp mismatch(errors, _mix, _tag, message), do: [message | errors]

  defp missing_changelog(errors, path, version, dir) do
    text = File.read!(path)
    heading = "## [#{version}]"

    if Regex.match?(~r/^#{Regex.escape(heading)}(?:\s|$)/m, text) do
      errors
    else
      ["#{dir}/CHANGELOG.md has no heading #{heading}" | errors]
    end
  end

  defp missing_package_file(errors, dir) do
    mix = File.read!(Path.join([@root, dir, "mix.exs"]))

    if mix =~ ~r/files:.*CHANGELOG\.md/ do
      errors
    else
      ["#{dir}/mix.exs doesn't ship CHANGELOG.md in package.files" | errors]
    end
  end

  defp emit(package, dir, version) do
    case System.get_env("GITHUB_OUTPUT") do
      nil ->
        :ok

      path ->
        File.write!(path, "package=#{package}\ndir=#{dir}\nversion=#{version}\n", [:append])
    end
  end

  defp fail(message) do
    IO.puts(message)
    System.halt(1)
  end
end

Release.run(System.argv())
