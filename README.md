# Shifu

An event-sourced agent runtime for Elixir/OTP.

- [`packages/shifu`](packages/shifu/README.md): the kernel. It writes the Tape, runs calls, recovers and stops.
- [`packages/shifu_plugins`](packages/shifu_plugins/README.md): the plugins that come with it, such as the default loop, models, files and secrets. **Begin here to build an agent.**
- [`examples`](examples): plugins to copy from and scripts to run, which aren't published.

To run an example in a clone of the repository, with a model that is made up, use [mise](https://mise.jdx.dev) or set `SHIFU_LOCAL=1`:

```sh
mise install
cd examples
mix deps.get
mix run scripts/approval.exs
```

The others are `pause_and_resume.exs`, `compaction.exs`, `fork.exs` and `research.exs`. In `tic_tac_toe.exs` you play against a real model, which needs a `DEEPSEEK_API_KEY`. Two more need it too: in `universes.exs` three forks answer each question, and you choose which one goes on, and in `dungeon.exs` you can take back a turn or kill the Session in the middle of one, and play on. `mix test` runs the scenarios and recovery tests of the examples.

`mise run precommit` runs all checks of all three.

Each Hex package has its own [changelog](CHANGELOG.md). How a version is published is in [docs/releasing.md](docs/releasing.md).

## License

Apache License 2.0, see [LICENSE](LICENSE).
