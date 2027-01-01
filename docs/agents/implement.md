# Implement

What to keep to in the code of `lib/` and `examples/`.

## No `:proc_lib`, and no `receive` of your own in `lib/`

**Rule:** Use a `GenServer`, a `Task`, or what the standard library has to stop and wait for a
process. If a caller has to wait for several things, give that to a small `GenServer` and call
it.

**Why:** A `receive` by hand has to get monitors, late messages and a dead partner right each
time.

**Good:**
```elixir
{:ok, waiter} = Waiter.start()
{:ok, pid} = start_tree(waiter: waiter)
Waiter.await(waiter, pid)
```

**Bad:**
```elixir
receive do
  {^ref, answer} -> answer
  {:DOWN, ^monitor, :process, _pid, reason} -> {:error, reason}
end
```

## An exit reason doesn't say who is to blame

**Rule:** Before you report that something broke, ask the supervisor right above the process
whether it is ending, and don't count on the order in which `:DOWN` messages come.

**Why:** A supervisor ends several processes at once. Whoever watches one of them may hear of
it first, and blame a plugin that did nothing wrong.

**Good:** The supervisor of the tasks is asked about a callback that is gone. While it ends,
it doesn't answer, and nobody is blamed.
**Bad:** `{:DOWN, ref, :process, _pid, reason}` is reported as a crash of the plugin at once.

## Errors and logs of Shifu never show values

**Rule:** Say what is wrong and name the tool, the option or the plugin, but leave out
arguments, results and options. Take the arguments out of a stacktrace with
`Shifu.Kernel.Crash`.

**Why:** They may hold secrets, and an error can end up on the Tape and with the model.

This doesn't go for the message of an exception that a tool raises. It stays as it is, and
whoever raises it decides what is in it.

**Good:** `{:invalid_tool_call, "search", "arguments are not a JSON object"}`
**Bad:** `{:invalid_tool_call, "search", "{\"token\": \"made-up-token"}`

## A new option is complete only everywhere at once

**Rule:** Add an option together with its check, its `@doc`, its place in the spec, a line in
`CHANGELOG.md`, and how a fork gets it.

**Why:** Nothing fails if one is missing, so it is found in a review or not at all.

**Good:** One commit that adds `:leftover_timeout` in all of these places.
**Bad:** An option in the code and its `@doc`, while the spec still gives the number as fixed.
