---
paths:
  - "test/**/*.{ex,exs}"
---

# Test

What to keep to when you write or change a test, and when one fails.

## Wait for what you assert

**Rule:** Wait until the state that you check is there. Don't wait for a time, or for
something that comes before it, such as an answer.

**Why:** Whoever answers may still have work to do. Such a test passes almost always, and
fails on a busy machine.

**Good:**
```elixir
{:ok, _ref} = Shifu.push(session, {:user, "hello"})
await(fn -> :run_finished in types(context) end)
```

**Bad:**
```elixir
{:ok, _ref} = Shifu.push(session, {:user, "hello"})
assert :run_finished in types(context)
```

## Bring about the order that you test

**Rule:** If code is for two things that happen in a certain order, have the test hold one of
them back until the other is done.

**Why:** The coverage has to be 100 %. A line that is only reached by chance fails the build
for a change that has nothing to do with it.

**Good:**
```elixir
:ok = :sys.suspend(supervisor)
Process.exit(child, :kill)
```

**Bad:**
```elixir
Process.exit(child, :kill)
Process.sleep(50)
```

## Keep what a test sets up to itself

**Rule:** Pass times, limits and names as options of what the test starts. Change nothing that
other tests can read, and don't rely on a default.

**Why:** Tests run at the same time. A shared setting changes under them, and a new default
breaks tests that are about something else.

**Good:** `start(context, retry_delay: 20)`
**Bad:** `Application.put_env(:shifu, :retry_delay, 20)`

## Let ExUnit stop what a test starts

**Rule:** Start processes with `start_supervised!/1`, and don't stop them by hand or in
`on_exit`. Stop one yourself only if the test is about that. The Session of a test comes from
the `start` helper, which has it closed; start another one with
`start_supervised!({Shifu, options})`.

**Why:** ExUnit stops them in order and waits for that, also when the test fails. By hand, a
process may be left over, and get in the way of the next test.

**Good:**
```elixir
counter = start_supervised!({Agent, fn -> 0 end})
```

**Bad:**
```elixir
{:ok, counter} = Agent.start_link(fn -> 0 end)
on_exit(fn -> Agent.stop(counter) end)
```

## A failure now and then has a cause

**Rule:** Before you call a failure chance, run the test equally often with and without your
change, and often enough for how rarely it fails. Then fix it, or write down what you know.

**Why:** It may be a real bug that needs a certain order, and a few runs that pass say nothing
about a failure once in thousands.

**Good:** "It fails as often without the change: 2 of 12,000 runs against 3 of 9,000."
**Bad:** "It passed when I ran it again."

## Show that a test finds the bug

**Rule:** Run a regression test without the fix, and read why it fails. It has to fail because
of the bug.

**Why:** It may fail for another reason, such as a wrong argument, and then protects nothing.

**Good:** Without the fix: "waited too long", and the bug is that it hangs.
**Bad:** Without the fix: "1 failed", and nobody read the message.
