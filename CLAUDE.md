# Shifu

Event-sourced agent runtime for Elixir/OTP.

## Pre-commit

Run `mix precommit` before every commit. It runs:

- `compile --warnings-as-errors`
- `deps.unlock --unused`
- `format`
- `credo --strict`
- `dialyzer`
- `test --cover` (coverage threshold is 100%, so an uncovered branch fails the build)

Do not commit if `mix precommit` fails. Fix all issues first.

CI runs the same checks on every pull request, with the versions in `.tool-versions`.

## Conventions

- Credo disables: never disable credo at file level or for an entire rule. Only use inline disables (`credo:disable-for-next-line` or `credo:disable-for-lines:N`) with a reason comment on the line above explaining why
- Semantic commit messages: `feat:`, `fix:`, `chore:`, `refactor:`, `test:`, `docs:`
- Small commits: one logical change per commit, not multiple unrelated changes bundled together
- Submit changes as PRs, not direct commits to main
