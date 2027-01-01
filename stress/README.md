# Stress scripts

For the final acceptance. They are not part of `mix precommit`, which only formats
them and runs Credo on them. Each prints its seed and takes it again with `--seed`.
A failure prints the seed and the Tape, and exits with 1.

```sh
# Starts and closes of one ID by 4 processes, callers killed in between.
mix run stress/start_close.exs --histories 10000

# 50 Sessions with forks that go on and are closed, and calls that are moved to the
# background and back, while their processes are killed at random, for 30 minutes.
mix run stress/faults.exs --duration 1800 --sessions 50

# The same on a storage that fails, hangs and writes late.
mix run stress/storage_faults.exs --duration 1800 --sessions 50

# One Session with 100,000 entries on its main line, 10 rewinds and 10 forks: times and
# memory.
mix run stress/long_session.exs --entries 100000 --tape jsonl
mix run stress/long_session.exs --entries 100000 --tape memory
```

The seed gives the same choices again, not the same timing of the processes. With
`--log` the reports of what was killed are printed as well. The other arguments are
at the top of each script.

## A watchdog

No script hangs for ever. It halts the node with 1 when a Session has done nothing
for `--stall` seconds (60: no history finished, no entry written), or when the whole
run takes longer than `--limit` seconds. The latter is `--duration` and two minutes
where it isn't given. It prints the seed, what was waited for, where each process of
the Session is, and its Tape. To see it at work, on a storage whose appends never
end:

```sh
mix run stress/storage_faults.exs --stuck --stall 10 --duration 30 --sessions 1
```
