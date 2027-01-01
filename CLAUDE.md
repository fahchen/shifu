# Shifu

Event-sourced agent runtime for Elixir/OTP.

## Rules by stage

What is particular to this repository. Read the file before you begin with the stage:

- **Plan**, what to build and where: `docs/agents/plan.md`
- **Implement**, code in `lib/` or `examples/`: `docs/agents/implement.md`
- **Test**, a test that you write or change: `docs/agents/test.md`
- **Debug**, a test that fails, or a bug: `docs/agents/debug.md`

To review code, read all four.

A new rule has a **Rule**, a **Why** and a **Good** and a **Bad** example. Add only what
somebody who knows Elixir and has read the spec has got wrong here more than once.

## Pre-commit

Elixir and Erlang versions are in `mise.toml`. Run `mise install` to get them.

While you write code, run only the tests that the change touches. Once the feature is
written, run `mix precommit` once before you push. It runs:

- `compile --warnings-as-errors`
- `deps.unlock --unused`
- `format`
- `credo --strict`
- `dialyzer`
- `test --cover` (coverage threshold is 100%, so an uncovered branch fails the build)

Do not push if `mix precommit` fails. Fix all issues first.

If a check can't run in your environment, run the others and name the one that didn't run in the commit message and the PR.

## Conventions

- Credo disables: never disable credo at file level or for an entire rule. Only use inline disables (`credo:disable-for-next-line` or `credo:disable-for-lines:N`) with a reason comment on the line above explaining why
- Semantic commit messages: `feat:`, `fix:`, `chore:`, `refactor:`, `test:`, `docs:`
- Small commits: one logical change per commit, not multiple unrelated changes bundled together
- Submit changes as PRs, not direct commits to main
- Commits, PRs and answers to reviews are in English, without `Co-Authored-By`, "Generated with" or a link to a session
