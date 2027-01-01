# Plan

What to settle before you write code.

## Build outside of the kernel first

**Rule:** Write a new ability as a plugin or in the application. Change the kernel only if its
public interface isn't enough for that.

**Why:** A plugin can be left out or replaced. What is in the kernel is there for everybody.

**Good:** A plugin that asks somebody before a tool runs.
**Bad:** An option of the kernel for approvals.

## Replace completely

**Rule:** Until the first release, write no code for old names, options or formats. Remove
what is replaced everywhere, also from examples, scripts and docs.

**Why:** Two ways to do the same thing have to be tested and explained for ever.

**Good:** `opts[:retry_delay]`
**Bad:** `opts[:retry_delay] || opts[:delay]`

## Record a decision, don't work it out again

**Rule:** If a decision depends on something that can change, such as options, code or the
time, write the outcome to the Tape. Replay only reads it.

**Why:** Worked out again later, it can come out different, and then the state no longer fits
what has happened.

**Good:** The entry says that the call is tried again.
**Bad:** Replay compares the number of failures with the limit that is configured now.

## Go through the combinations, not only the cases

**Rule:** List the states that a change can meet, and check them in pairs: foreground or
background, main line or fork, nested, tried again, stopped, timed out, and a crash before and
after each write.

**Why:** Each case alone mostly works. Bugs are where two of them meet.

**Good:** "Nested and in the background, while the outer call is tried again."
**Bad:** "Works in the foreground, and works in the background."

## Every wait has an end

**Rule:** For each wait, say what ends it, also when that fails, and check that the other side
doesn't wait for this one, directly or through others.

**Why:** Two that wait for each other don't crash and log nothing. Everything behind them just
stops.

**Good:** Stop what is left over, then wait until it has ended.
**Bad:** Wait for what is left over, which is only stopped after the wait.
