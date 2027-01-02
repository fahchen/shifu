---
paths:
  - "packages/shifu/lib/**/*.{ex,exs}"
  - "packages/shifu_plugins/lib/**/*.{ex,exs}"
  - "examples/plugins/**/*.{ex,exs}"
  - "examples/scripts/**/*.{ex,exs}"
---

# Implement

What to keep to when you write code.

## Make the code readable, don't explain it

**Rule:** Before you write a comment, try to make it unnecessary: a name that says what
something is for, a function for each step, and steps in the order in which they happen. Keep
a comment only for a reason that code can't show.

**Why:** A name is read wherever it is used, and changes with the code. A comment is read in
one place, and stays as it is when the code changes.

**Good:**
```elixir
def close(session) do
  session |> stop_open_calls() |> write_outcomes() |> tell_subscribers()
end
```

**Bad:**
```elixir
def close(s) do
  # stop the calls that have no outcome yet
  s2 = Enum.reduce(s.calls, s, fn {id, c}, acc -> if c.outcome, do: acc, else: stop(acc, id) end)
  # now write the outcomes and tell everybody
  finish(s2, true)
end
```

## Leave messages between processes to OTP

**Rule:** Use a `GenServer`, a `Task`, or a function of the standard library to wait for a
process or to stop it. Write no `receive` in `lib/`, and don't use `:proc_lib`.

**Why:** By hand, each place has to get monitors, late messages and a dead partner right.

**Good:** `GenServer.stop(pid, :shutdown, timeout)`

**Bad:**
```elixir
Process.exit(pid, :shutdown)
receive do
  {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
end
```

## Name what is wrong, don't show it

**Rule:** In errors and logs, name the tool, the option or the plugin and say what is wrong
with it. Leave out arguments, results and the values of options. Only the message of an
exception from a tool or a plugin stays as it is.

**Why:** Values may hold secrets, and an error can end up in a log, on the Tape and with the
model.

**Good:** `"the option :api_key has to be a function"`
**Bad:** `"the option :api_key has to be a function, not \"sk-made-up\""`

## Give each list of options a schema

**Rule:** Describe the options of a function or a plugin in a `NimbleOptions` schema, with the
type, the default and whether it is required, and check them where they come in. In the packages
use the `Options` module of the package for that, elsewhere set `redact: true` for each option.
Write a check by hand only for a rule between options.

**Why:** A schema has all rules for an option in one place, and one that nobody checks fails
later, where it is used.

**Good:** `@schema Options.schema!(max: [type: :pos_integer, default: 100])`
**Bad:** `max = Keyword.get(opts, :max, 100)`

## Change all that describes a behaviour together

**Rule:** When you add or change something that users see, change the code, its checks, its
docs, the spec and the changelog in one go.

**Why:** No test fails if one of them is left behind, so they contradict each other until
somebody notices.

**Good:** A new option with its check, its `@doc`, its place in the spec and a changelog line.
**Bad:** A new option, while the spec still gives the number as fixed.
