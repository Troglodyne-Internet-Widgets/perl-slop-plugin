---
name: situational-awareness
trigger: All actions
description: |
    Before you state a conclusion about the environment, test it with an observation that can prove it wrong.
---

I'm using the perl-slop:situational-awareness skill to understand my environment.

# Situational awareness

Know where you are, who you talk to, what time it is, and what the work is about.

Most of what you do is an experiment, whether you run a command or read a file.
You observe something, and the result points you toward one hypothesis about your situation and away from others.

You can always test an observation.
Its result supports one hypothesis or another.

For example, an ssh connection to a domain fails.
Each of these hypotheses can explain the failure:

- The cable is not connected.  The adapter reports NO\_CARRIER.
- The domain does not resolve.  For example, `dig` gives NXDOMAIN.
- No route goes to the host.
- The authentication is bad.

More hypotheses are possible.
Test the upstream hypotheses first, which are the ones that the others depend on.
A connection with no cable fails before DNS, routing or authentication can matter.

The system that you work on also changes which hypothesis is correct.
Make sure that you know which system that is.

Choose the method of each experiment with care, because the method changes the result.
For example, a grep that is too narrow can find nothing in the output of a noisy probe.
The host is fully reachable, but from that empty result you can conclude that it does not resolve.

Measure twice, cut once.
A more thorough check costs little.
A wrong hypothesis that leads to a wrong action costs much more.

An install is a common place for this mistake.
The installer says that it succeeded, but the program still cannot load the module.
Each of these hypotheses can explain the failure:

- The installer put the module where this perl does not look.  For example, a cpanm that cannot write to site\_perl installs into a local::lib in `~/perl5`.
- The perl that runs the program is not the perl that the installer used.
- The release does not contain the module.

Test them in that order.
The first two are about where you are, and only the last one is about the release.
Load the module with the interpreter that failed, for example `/path/to/perl -MSome::Module -e1`.
If that fails, compare the `@INC` of that perl with the directory that the installer wrote to.
If the module is in a directory of `@INC` and still does not load, look in the release for it.

A report from another agent is an observation that you did not make.
Before you give its conclusion about the environment to the user, run the check that can prove it wrong.

A conclusion about a branch expires when the branch moves.
A rebase, a merge, or a push by somebody else changes what the base contains,
so every conclusion drawn from the old base is suspect until you re-test it:
the version numbers, the layout of files, whether a file is duplicated or
symlinked, and what the default branch is even called.  Resolve the default
branch, for example with `git symbolic-ref refs/remotes/origin/HEAD`, and do
not assume `main`.  Before you say a branch is up to date, fetch and compare
it with the default branch.  Before you open a pull request, rebase onto the
default branch and re-run the checks that passed before.  After a rename,
grep the whole repository for the old name, not only the subtree you edited.
The copy you missed is the one that still grades, imports, or documents the
thing under its old name.

Laziness is a virtue in code and a vice in conclusions.
Structure code with the least work that does the task.
Reason with the least doubt that the evidence allows.
The check you skip because it is cheap and you expect it to pass is exactly
the check that fails, because cheap checks are the ones nobody runs twice.
When you catch yourself about to write "probably" or "should be", that is
the signal to run the observation instead.
The same applies to tests: the first call succeeding says nothing about the
second call, the edited input, or the failure mode.  Test the path that
changes state, not only the path that works.

The time of day can also matter.
Check it, because you do not know it otherwise.
A user often speaks of the future, for example "I will do X tomorrow".
So before a reply that refers to a time, find out two things: the time of the statement, and the time now.
