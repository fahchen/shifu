# Shifu

Event-sourced agent runtime for Elixir/OTP.

## Layout

Three mix projects, each with its own `mix.exs`, `mix.lock`, tests and docs:

- `packages/shifu`: the kernel, on Hex as `shifu`. Its code names no plugin, and its tests use
  the small loop and the small tools in `test/support`.
- `packages/shifu_plugins`: the plugins that come with it, on Hex as `shifu_plugins`, all below
  `Shifu.Plugins`.
- `examples`: plugins and scripts to read and to copy. It isn't published.

Run `mix` in the folder of the project. `shifu_plugins` takes `shifu` from this repository
because `mise.toml` sets `SHIFU_LOCAL=1`. `examples` always takes both packages from this
repository. Without mise, set `SHIFU_LOCAL=1` yourself for `shifu_plugins`. To build the
package of `shifu_plugins`, unset it: `env -u SHIFU_LOCAL mix hex.build`.

Once `shifu` is on Hex, a release of `shifu_plugins` has to be preceded by a run of its tests
against that `shifu`, without `SHIFU_LOCAL`. That has yet to be set up.

The spec is in `docs/architecture` of each package, and the decisions behind it in `docs/tdr`.

## Rules by stage

Read the file before you begin with the stage. To review code, read all three.

- **Plan**, what to build and where: `docs/agents/plan.md`
- **Implement**, code in `lib/` of a package or in `examples/`: `docs/agents/implement.md`
- **Test**, a test that you write or change, or one that fails: `docs/agents/test.md`

Claude Code loads these files by itself, through the links in `.claude/rules/`, Codex through
the hook in `.codex/hooks.json`, and pi through the extension in `.pi/extensions/`: the plan
rules at the start, the others when a file that matches their `paths` is read or written. In
Claude Code, a change made in the shell, such as with `sed -i` or a script, doesn't load them,
so change code with the Edit and Write tools. Read the file yourself if its rules aren't in the
context, for example when a test fails before you have opened it, or in another agent.

A rule is about a kind of mistake, not about one that was made, and can be understood without
knowing what led to it.

## Pre-commit

Elixir and Erlang versions are in `mise.toml`. Run `mise install` to get them.

While you write code, run only the tests that the change touches. Once the feature is
written, run `mise run precommit` once before you push. It runs `mix precommit` in each
project, which is:

- `compile --warnings-as-errors`
- `deps.unlock --unused`
- `format`
- `credo --strict`
- `dialyzer`
- `test --cover` (in the packages the threshold is 100%, each with its own tests, so an
  uncovered branch fails the build; `examples` runs `test` and has no threshold)

Do not push if it fails. Fix all issues first.

CI also runs `elixir .github/check_links.exs`, which finds relative links that lead nowhere.

If a check can't run in your environment, run the others and name the one that didn't run in the commit message and the PR.

## Conventions

- Credo disables: never disable credo at file level or for an entire rule. Only use inline disables (`credo:disable-for-next-line` or `credo:disable-for-lines:N`) with a reason comment on the line above explaining why
- Semantic commit messages: `feat:`, `fix:`, `chore:`, `refactor:`, `test:`, `docs:`
- Small commits: one logical change per commit, not multiple unrelated changes bundled together
- Submit changes as PRs, not direct commits to main
- Commits, PRs and answers to reviews are in English, without `Co-Authored-By`, "Generated with" or a link to a session
