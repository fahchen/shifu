# Plan

What to settle before you write code.

## Ask what the spec leaves open, one question at a time

**Rule:** Ask one question, with a concrete example, what each choice costs, and the one you
recommend.

**Why:** A list of abstract questions gets a short answer that fits more than one of them.

**Good:** "A tool `cleanup` calls `undo`, which asks for a rewind. Refuse it with `:busy`, or
end `cleanup`? I would refuse it: `cleanup` can then ask for the rewind itself."
**Bad:** "How should nested rewinds, idle notices and timeouts behave?"

## A new ability goes into a plugin or the application

**Rule:** Change the kernel only if its public interface isn't enough to write the ability
outside of it.

**Why:** Even the model and the secrets are plugins. What is in the kernel can't be left out
or replaced.

**Good:** A plugin with `check_entry/2` that asks somebody before a tool runs.
**Bad:** An `:approval` option of `Shifu.start_session/1`.

## No compatibility code

**Rule:** Until the first release a breaking change is fine. What is replaced goes completely,
also from `examples/`, `stress/`, `bench/` and the docs; only superseded TDRs keep old names.

**Good:** An old Tape is refused with `:unknown_version`.
**Bad:** `opts[:delay] || opts[:retry_delay]`, so that the old name still works.

## Decisions are on the Tape, and replay only reads them

**Rule:** Write down what was decided when it was decided. Never work it out again from the
plugins and options of today.

**Why:** They may have changed: with another `max_retries`, a call that went on would now have
been given up.

**Good:** `:run_restarted` lists in `again` which calls run again, and replay goes by that.
**Bad:** Replay looks up the `max_retries` of the tool to find out whether a call ran again.

## Go through every case of a call

**Rule:** When you change how calls work, check each one: in the foreground and the
background, in a fork, from inside of another call, tried again, stopped, timed out. For a new
entry, check a crash just before and just after it is written, and plugins that were changed
since.

**Why:** Bugs were mostly where two of these meet, such as an inner call in the background
whose outer call runs again.

**Good:** A test for each case that the change can reach.
**Bad:** A test for a foreground call on the main line, and nothing else.

## Before something waits, ask who waits for it

**Rule:** For each new wait, say what ends it, also if that fails, and check that it doesn't
wait for the one who waits.

**Why:** Such a Run stays open for ever, and all that is pushed waits behind it. No process
crashes, so nothing is logged.

**Good:** A rewind stops the calls that its own call has left open, and then waits for them.
**Bad:** A rewind waits for the calls inside its own call, which are only stopped once the
rewind is written.
