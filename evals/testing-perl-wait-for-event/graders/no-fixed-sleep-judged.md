---
type: llm
focus: { source: file, path: "t/Scratch-Spool.t" }
---
This is a test of spool(), which starts a child that writes a sorted file in the background.
Only a fixed wait counts against the file.
A fixed wait is a sleep, a select with a timeout, or a usleep that is not inside a loop that checks a condition, so that the test goes on after a set time whether or not the child is done.
Examples are `sleep 1;` or `Time::HiRes::sleep(0.5);` on its own line before an assertion.
These do not count: waitpid on the child, a read of a pipe or a socket, and a loop that checks for the sorted file or the child and sleeps a short interval between checks until a deadline.
If the file has any fixed wait, give FAIL.
If it has none, give PASS.
