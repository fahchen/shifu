# Rules for writing and reviewing code

What is particular to this repository. Read it before you write or review code here.

1. **The spec decides.** `docs/architecture/` says how it is, `docs/tdr/` why. Follow what is
   marked （已定）. List in the PR what you built from a （提案）.
2. **A change of the spec waits for the maintainer.** If a PR changes these two folders, or
   the code has to differ from them, say so at the top of its description, and don't merge
   before the maintainer has reviewed it.
3. **Ask what the spec leaves open,** one question at a time, each with a concrete example.
4. **A new ability goes into a plugin or the application.** The kernel changes only if its
   public interface isn't enough to write it there. Even the model and the secrets are
   plugins.
5. **No compatibility code.** Until the first release a breaking change is fine. What is
   replaced goes completely, also from `examples`, `stress`, `bench` and the docs. Only
   superseded TDRs keep old names.
6. **Decisions are on the Tape, and replay only reads them.** Worked out again from the
   plugins and options of today, they can come out different: with another `max_retries`, a
   call that went on would now have been given up.
7. **Go through every case of a call:** in the foreground and the background, in a fork, from
   inside another call, tried again, stopped, timed out. For a new entry: a crash just before
   and just after it is written, and plugins that were changed since.
8. **Errors and logs never show values.** Arguments, results and options may hold secrets.
   `Shifu.Kernel.Crash` takes them out.
9. **No `:proc_lib`, and no `receive` of your own** where a `GenServer` or a `Task` can do it.
10. **Whoever wrote the code doesn't review it.** One review, of the whole diff, once it is
    finished.
11. **PRs and commits are in English,** without `Co-Authored-By` and "Generated with" lines.

Add only what somebody who knows Elixir and has read the spec would still get wrong here.
