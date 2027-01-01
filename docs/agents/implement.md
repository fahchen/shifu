# Implement

What to keep to when you write code.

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

## Change all that describes a behaviour together

**Rule:** When you add or change something that users see, change the code, its checks, its
docs, the spec and the changelog in one go.

**Why:** No test fails if one of them is left behind, so they contradict each other until
somebody notices.

**Good:** A new option with its check, its `@doc`, its place in the spec and a changelog line.
**Bad:** A new option, while the spec still gives the number as fixed.
