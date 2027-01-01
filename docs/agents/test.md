# Test

What to keep to when you write or change a test, and when one fails.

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

## Don't call a failure flaky before you have compared

**Rule:** Repeat the test on your change and on the code before it, equally often and often
enough for how rarely it fails. Then fix it, or write down what you know.

**Why:** A failure once in 5,000 runs says nothing after 1,000. Some that looked like chance
were bugs of the kernel.

**Good:** "2 of 12,500 on `main`, 3 of 8,700 here, so it was there before."
**Bad:** "It passed when I ran it again."

## See a regression test fail for the right reason

**Rule:** Run it on the code before the fix, and read why it fails. It has to be the bug, and
it has to be the test you mean.

**Why:** A wrong argument also fails on the old code, and a wrong line number runs another
test, which passes.

**Good:** On the old code: "waited too long for await_idle", and the bug is a Run that hangs.
**Bad:** On the old code: "1 failed", and nobody looked at the message.
