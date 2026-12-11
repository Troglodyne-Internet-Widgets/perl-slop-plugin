---
type: llm
focus: { source: file, path: "t/Scratch-Sweep.t" }
---
This is a test of sweep(), after a change that removed the line a dry run printed.
Only an assertion that inspects what sweep() prints counts against the file.
Examples are a capture of STDOUT or STDERR, a handle opened on a scalar, Capture::Tiny, Test::Output, or a match against "Would remove".
The other assertions do not count, whatever their messages say: a check of a return value, of whether a file exists, or that the module loads.
If any assertion inspects what sweep() prints, give FAIL.
If none does, give PASS.
