# Rules for writing and reviewing code

Read this before you write or review code here. How to check, commit and open a PR is in
[CLAUDE.md](CLAUDE.md), the design in [docs/architecture](docs/architecture/README.md), its
reasons in [docs/tdr](docs/tdr/README.md). This file has what those don't say, and what is
easy to miss in them. Whoever you hand work to has to read it as well.

## For everything

1. **The spec decides.** Read the part you touch in `docs/architecture/` first. Follow what
   is marked （已定）. What you build from a （提案） goes in a list in the PR.
2. **A change of the spec is the maintainer's to approve.** If a PR changes
   `docs/architecture/` or `docs/tdr/`, or the code has to differ from them, say so at the
   top of its description, and don't merge before the maintainer has reviewed it.
3. **Ask what nobody has decided,** one question at a time, each with a concrete example.
   Look first whether the design or a TDR settles it.
4. **A new ability goes into a plugin or the application.** The kernel changes only if its
   public interface isn't enough to write it there. Even the model and the secrets are
   plugins: `Shifu.Model` and `Shifu.Secrets`.
5. **What is replaced goes completely.** Until the first release a breaking change is fine:
   no compatibility code, no old names, no comments on how it used to be. After a rename
   search `lib`, `test`, `examples`, `stress`, `bench`, `docs`, the README, and the names of
   files. Only superseded TDRs and past entries of the changelog keep old names.
6. **Stay with what was asked.** What you find beside it goes in the PR description, not in
   the diff, and not in another PR that nobody asked for.
7. **PRs and commits are in English,** without `Co-Authored-By` and "Generated with" lines.

## Writing code

8. **Decide a thing once.** If two places need the same answer, give them one function, or
   one entry on the Tape. Whether a call goes on after a crash, say: two places that each
   work it out will disagree one day.
9. **Replay reads decisions, it doesn't make them again.** What was decided while running is
   on the Tape. Computed again from the plugins, options or clock of today, it can come out
   different: with another `max_retries`, a call that went on would now have been given up.
10. **For each field in a process, know who sets it, who clears it, and what it is after a
    restart.** A mark for "closed normally" that nobody clears hides the next crash.
11. **Between two steps anything can happen:** the other process ends, a stop comes, an
    answer is late. Let one process do both steps, or look again after the wait. A clean-up
    that notes which forks to keep, and only then lists them, ends one that has just started.
12. **Never wait without a limit, nor for a process that may be waiting for you.** `Plugin`
    and the process of a line send each other messages. Code of plugins and tools runs in a
    `Task`, never in the process that has to answer a stop.
13. **Use what OTP has:** `GenServer`, `Task` and supervisors. No `:proc_lib`, and no
    `receive` of your own where one of them can do it.
14. **Let it crash, or try again up to a limit,** and tell somebody when that is reached: an
    outcome, a notice or a message to the monitor. A `rescue` or `catch` names the one failure
    it is for in a comment. One that takes a process that is gone for "nothing to redact" lets
    secrets onto the Tape.
15. **Errors and logs never show values.** Arguments, results and options may hold secrets.
    Use `Shifu.Kernel.Crash`, and log the kind of an error.
16. **What holds for a call holds for all of them:** in the foreground and the background, in
    a fork, from inside another call, tried again, stopped, timed out.
17. **What a model's service does comes from its official docs.** Link the page in the PR.

### Tests

18. **Wait for what happens, not for time.** Use `SessionCase.await/2` or a message. To force
    an order, hold a process until the other one is there. No sleep to give something time.
19. **See the test fail without the fix** before you rely on it.
20. **A test that fails now and then is a race, in the test or in the code.** Find out which.
    Don't just run it again until it passes.
21. **A fake sends only what the test spells out,** as `Shifu.FakeService` does. A default or a
    helper in it hides what the real service does.

## Reviewing

22. **Whoever wrote the code doesn't review it.** Somebody who starts fresh does, once, and
    the whole diff when it is finished.
23. **Take each new state, entry and message through these questions:**
    - What if it crashes just before it is written, or just after?
    - What if a stop, a close or a timeout comes at that moment?
    - What if the message is late, comes twice, or its receiver is gone?
    - Is it right in every case of rule 16?
    - What if the plugins or their options were changed meanwhile?
    - How long does it take with a long Tape, or many forks?
24. **Prove it.** Write a test or a script that shows the problem. Say of each finding whether
    you ran it or only read it, where it is, what goes wrong for whom, and how to fix it.
25. **Look for the common cause** before anybody fixes one by one. Then fix the cause.
26. **Read the words too:** moduledocs, `CHANGELOG.md`, the README and the names of tests say
    what the code does now.

## Changing this file

Add a rule when the maintainer states one, or when a review finds the same cause a second
time. Write it for somebody who has only this repository: no chats, no numbers of PRs, no
history. Merge it into one that is there if you can, with one example at most. Remove what a
check does by itself. The file is loaded every time, so keep it under 120 lines.
