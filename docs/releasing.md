# Releasing

`shifu` and `shifu_plugins` are published to Hex on their own. Each has its version in
`mix.exs`, its [changelog](../CHANGELOG.md), and a Git tag of the form `<package>-v<version>`.
`examples` isn't published.

A GitHub Release starts [the Release workflow](../.github/workflows/release.yml). It checks
that the tag, `mix.exs` and `CHANGELOG.md` agree, tests the package, builds the docs, and
runs `mix hex.publish --yes`. `shifu_plugins` is tested against `shifu` from Hex, not from
this repository.

## Versions

Give each package the version that its own changes need. A fix in the plugins doesn't bump
the kernel, and a kernel release doesn't bump the plugins unless they need the new kernel.

While `shifu` is below 1.0, `shifu_plugins` depends on `{:shifu, "~> 0.1"}`, which takes
every 0.x release of the kernel. Once `shifu` reaches 1.0, switch the dependency to `~> 1.0`.

When a change needs both packages, release `shifu` first, wait until that version is on Hex,
then release `shifu_plugins`.

## Before the first release

1. Create a Hex account, turn on two-factor authentication, and generate a key that can
   publish. Until the packages exist, the key needs the `publish` permission, not only
   `publish:shifu`. After they exist, a key limited to `publish:shifu` and
   `publish:shifu_plugins`, plus `api:read`, is enough.
2. Add that key as the repository secret `HEX_API_KEY`.
3. New packages on Hex wait for approval by default. After the workflow publishes, approve
   the staged release on Hex, or turn staged publishing off for the package.

Don't put the key in the repository, and don't run `mix hex.publish` from a laptop as the
usual path: the Release is what publishes.

## Release `shifu`

On `main`, after the checks pass:

1. Set `@version` in `packages/shifu/mix.exs`.
2. In `packages/shifu/CHANGELOG.md`, turn `## [Unreleased]` into `## [X.Y.Z] - YYYY-MM-DD`,
   leave a new empty `## [Unreleased]` above it, and point the compare links at the new tag.
3. Merge that change.
4. Create the GitHub Release from `main`:

```sh
gh release create shifu-v0.1.0 --target main --title "shifu 0.1.0" --notes-file packages/shifu/CHANGELOG.md
```

Use the version you set. The workflow fails if the tag, `mix.exs` and the changelog heading
don't match.

Wait until the Release workflow has published `shifu` and that version is on
[Hex](https://hex.pm/packages/shifu). Then `shifu_plugins` can be released against it.

## Release `shifu_plugins`

1. Set `@version` in `packages/shifu_plugins/mix.exs`. Keep `{:shifu, "~> 0.1"}` until
   `shifu` reaches 1.0, then switch it to `~> 1.0`. The `shifu` version the tests need has
   to be on Hex already.
2. Update `packages/shifu_plugins/CHANGELOG.md` the same way as for the kernel.
3. Merge that change.
4. Create the GitHub Release from `main`:

```sh
gh release create shifu_plugins-v0.1.0 --target main --title "shifu_plugins 0.1.0" --notes-file packages/shifu_plugins/CHANGELOG.md
```

The workflow sets `mise_env: release`, which loads `mise.release.toml` and unsets
`SHIFU_LOCAL`, so the tests and the package use `shifu` from Hex. Hex refuses a package
that still has a path dependency.

## If a publish fails

Hex allows a revert or a replace for a short time after a publish. Don't reuse a version
that Hex has already accepted. Fix the problem, bump the version, and create a new Release.
