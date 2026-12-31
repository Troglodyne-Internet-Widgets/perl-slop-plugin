# perl-slop-plugin

## Testing a skill

A skill has two things to test, and each needs a different kind of test.

The first is the files of the skill: its instructions, and the templates and scripts that ship with it. The tests in `t/` cover those, with no Claude session. Test what a program does with such a file, not what the file says. The `testing-perl` skill says why.

The second is what Claude makes with the skill. For packaging-perl, that is a distribution that builds, with a profile that enables the right policies. Only a run of Claude makes that output. So a case in `evals/` gives Claude a request, and `t/release-evals.t` runs the real tools on what the run built. A grader of `claude plugin eval` can only read a file, the trace or a tool call. So a check that must run a program goes in `t/release-evals.t`, not in a grader: in `check_distribution` for packaging-perl, and in `check_lists` for a test that must compare a list as a bag or pin its order.

Use the cheapest check that answers the question:

- If the text of a skill did not change, do not pay for an eval. `t/release-evals.t` runs only the skills whose files or cases changed since the last release.
- If only a template changed, scaffold a distribution from the templates by hand. Then run the checks on it with no Claude session: `CHECK_WORKSPACE=<dir that holds it> CHECK_CASE=<case> prove -v t/release-evals.t`.
- To try a change to the checks themselves, run them in the same way, on a workspace that you already have.
- If the text of a skill, or a case, changed, run the paid evals. The release runs them in any case.

## When a case fails

Find out first whether the run failed or the grader did. Do not change a skill, a fixture or a grader before you know which.

1. Read the output of `t/release-evals.t`. For a failed LLM grader, it prints the votes of the judge. It also says whether the judge saw the fixture unchanged. If it did, the run played no part, and the grader is the problem.
2. Try the grader on that file with `scripts/ask-judge GRADER FILE`. It sends the template of the real judge to haiku ten times, with no agent run. It takes about 20 seconds, and an agent run takes minutes and costs dollars.
3. Change the text of the grader until it gives 10 of 10 on each file that it must pass. Then write a file that it must fail, and make sure that it gives 10 of 10 there too.
4. Run that case alone, and make sure that it passes: `RELEASE_TESTING=1 EVAL_CASE=<case> EVAL_RUNS=3 prove -v t/release-evals.t`.

The judge answers in one word, with no reasoning, and some votes go the other way on the same file. One vote against out of three fails a run. These things make a grader reliable:

- Say exactly what counts against the file, with examples of each kind.
- Say what does not count, and say that the message of an assertion does not change that. A message such as "reports nothing" made a judge fail a file that tested no output.
- Put each rule as a condition first: "If any assertion inspects what X prints, give FAIL."
- Do not write PASS as "the file only does X". The judge then fails the file for each line that is not X, such as a `use_ok`.

`scripts/ask-judge` passes more often than the real judge. So a grader that fails even once there fails in the eval. But 10 of 10 there does not prove a grader: the real judge once failed a file that the script passed 10 of 10. So always finish with step 4. When a skill fails, the test keeps the result of its evals and prints its path. The `evidence` of each grader in it is the file that its judge saw. With `--why`, the judge gives its reason, and that steadies its votes. So read the reasons from such a run, but do not count its votes.

The output of the test can fail to show why a case failed. If it does, add a check that shows that cause to `t/release-evals.t` or to `scripts/`, in the same change as the fix. Then add a step for it to the list above. The next failure of that kind then takes minutes, not a series of paid runs.

## Releasing

A release changes two repositories: this one and the marketplace, `Troglodyne-Internet-Widgets/claude-plugins-marketplace`. The marketplace pins the plugin version, so a tag here does not reach installs by itself.

If a release adds a skill or a gate, or widens what a gate refuses, use a minor version. For fixes and wording, use a patch version.

Merge the changes to `master` first. Then run `scripts/release` from any checkout of this repository:

```
scripts/release --why 'the wording of testing-perl changed.'
scripts/release --minor --why 'a gate refuses more.'
scripts/release --message FILE
```

The script releases the tip of `origin/master`. It works in a temporary worktree and a temporary clone of the marketplace, so it changes no checkout. It stops at the first check that fails, before it pushes anything. These are its steps:

1. It runs the evals of the skills that changed since the last release, with `RELEASE_TESTING=1 prove -v t/release-evals.t`. If they fail, there is no release. `--skip-evals` leaves them out, and the message of the release then says so.
2. It sets the next version in `.claude-plugin/plugin.json`: the next patch version, the next minor version with `--minor`, or the version that `--version` gives. The commit changes nothing else.
3. It commits it as `Release X.Y.Z`. With `--why`, it writes the body: the reason, the subject of each commit since the last tag, and whether the evals ran. With `--message`, the file is the whole message, and its first line must be `Release X.Y.Z`.
4. It makes the annotated tag `perl-slop--vX.Y.Z`, and pushes `master` and the tag.
5. It sets the perl-slop `version` in `.claude-plugin/marketplace.json` of the marketplace, commits it as `perl-slop X.Y.Z`, and pushes `master` of the marketplace.
6. It runs `claude plugin marketplace update troglodyne-marketplace` and `claude plugin update perl-slop@troglodyne-marketplace`, each with standard input closed.

`--dry-run` makes the commits and the tag in the temporary copies, prints them, and pushes nothing. It also removes the tag again. After a release, restart Claude Code to load the new version.

The evals are paid Claude sessions. They need `claude` logged in, and `bubblewrap` and `socat` for the sandbox. The test runs only the skills whose files or cases changed since the last `perl-slop--v*` tag, and stops at its cost cap. If `bwrap` cannot make its sandbox, ask the user to run `scripts/setup-eval-sandbox`.

The script closes standard input on both `claude` commands. If you run the marketplace update from inside a Claude Code session with stdin open, it hangs. It looks like a slow clone until something kills it. With `</dev/null` it finishes in seconds.

An agent in auto mode cannot push to `master`, so the user runs the script.
