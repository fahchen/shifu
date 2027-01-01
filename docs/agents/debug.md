# Debug

What to do when a test fails, or a bug is found or reported, also in a review.

## Don't call a failure flaky before you have compared

**Rule:** Repeat the test on your change and on the code before it, equally often and often
enough for how rarely it fails. Then fix it, or write down what you know.

**Why:** A failure once in 5,000 runs says nothing after 1,000. Some that looked like chance
were bugs of the kernel.

**Good:** "2 of 12,500 on `main`, 3 of 8,700 here, so it was there before."
**Bad:** "It passed when I ran it again."

## A finding has the steps that lead to it

**Rule:** Say what happens in which order and what comes of it, and whether you have seen it
or read it from the code. Mark a guess as one. An answer names the commit, and what wasn't
checked.

**Why:** With the steps it becomes a test. A guess that is taken for a fact gets a fix for
something else.

**Good:** "1. The Run takes both. 2. The write of the task fails. 3. … A test shows it: the
only input of the fork is the push."
**Bad:** "This looks racy."

## See a regression test fail for the right reason

**Rule:** Run it on the code before the fix, and read why it fails. It has to be the bug, and
it has to be the test you mean.

**Why:** A wrong argument also fails on the old code, and a wrong line number runs another
test, which passes.

**Good:** On the old code: "waited too long for await_idle", and the bug is a Run that hangs.
**Bad:** On the old code: "1 failed", and nobody looked at the message.

## Look for the same mistake the other way round

**Rule:** Once a bug is understood, look where else the same cause applies: with the roles
swapped, in a fork, and in the code next to it.

**Why:** A fix of only the case that was reported leaves the next one to be found by users.

**Good:** An outer call waited for an inner one that it had left. So try an inner call that
waits for the outer one, too: it also hung.
**Bad:** The reported case has a test, and the PR is done.
