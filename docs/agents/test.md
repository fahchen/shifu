# Test

What to keep to when you write or change a test.

## Wait for the state, not for the answer before it

**Rule:** An answer says that one thing is done, not that the Session is at rest. Before you
change or look at something else, wait for that with `await/1`, `rest/1` or `await_idle/1`.

**Why:** After an answer there may be one more try, or the Tape is still to be read again. The
test then fails once in some hundred runs.

**Good:**
```elixir
assert {:error, :conflict} = Shifu.append(session, "a1", entry)
await(fn -> match?(%{position: {"main", 5}}, Shifu.status(session)) end)
```

**Bad:**
```elixir
assert {:error, :conflict} = Shifu.append(session, "a1", entry)
assert %{position: {"main", 5}} = Shifu.status(session)
```

## Get to a race on purpose

**Rule:** If a line is only reached when two things happen in a certain order, write a test
that brings about that order: hold a process with `:sys.suspend/1`, or have a tool or the
Tape wait for a message.

**Why:** The coverage has to be 100 %. A line that is covered by chance turns CI red for a
change that has nothing to do with it.

**Good:**
```elixir
:ok = :sys.suspend(supervisor)
Process.exit(plugin, :kill)
```

**Bad:**
```elixir
Process.exit(plugin, :kill)
Process.sleep(50)
```

## Keep times short through options, for one Session

**Rule:** Give a test a short delay or limit as an option of its Session. Never change the
application environment for it, and don't rely on a default.

**Why:** The tests run at the same time and share that environment, and a new default would
break those that rely on the old one.

**Good:** `start(context, plugins: plugins, plugin_restart_delay: 20)`
**Bad:** `Application.put_env(:shifu, :plugin_restart_delay, 20)`

## The Session ID is what keeps tests apart

**Rule:** Give each Session in a test an ID of its own, and have an assertion on a log look
for that ID. Add no `name` option and no `Registry` for each test.

**Why:** All names of processes come from the ID. `capture_log` also gets what the other tests
log.

**Good:** `assert log =~ "the storage of #{context.id} broke"`
**Bad:** `assert log == ""`, or the ID `"s_1"` in two files.

## No exceptions for an environment

**Rule:** Code and tests do the same everywhere. Don't look at `CI`, `MIX_ENV` or the like to
do less, or something else.

**Why:** What is left out there is no longer checked, and a failure can't be repeated locally.

**Good:** All combinations run locally and in CI.
**Bad:** `if System.get_env("CI"), do: Enum.take(crashes, 3), else: crashes`
