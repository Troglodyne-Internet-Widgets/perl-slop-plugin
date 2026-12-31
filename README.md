# perl-slop-plugin

LARTs clod into making less cracked edits to perl code

In general I am positively disposed toward perigrin's [perl skills](https://github.com/perigrin/perl-development-plugin),
but this being perl, TIMTOWTDI.

To prefer any of my skills to others, you'll need to slap something like this in your `~/.claude/settings.json`:

```
"SkillOverrides": {
    "PluginYouWannaOverride:skillname": "name-only"
}
```

## Using it with Pi

The skills, prompt templates and gates also ship as a Pi package, with a
Perlnavigator LSP client on top.  Install it with one command:

```sh
pi install git:github.com/Troglodyne-Internet-Widgets/perl-slop-plugin@perl-slop--v0.24.0
```

`PI.md` has the prerequisites (a `perlnavigator` package and a perlbrew
perl) and what each piece of the plugin becomes in Pi.


## Hooks that ask for the skills

A CLAUDE.md can say "load this skill before you do that", and the model can
forget.  So the plugin also has hooks, in `hooks/hooks.json`, which refuse an
action until the skill that it needs is loaded.  A refusal names the skills
that are missing, and the model loads them and tries again.

The prose skills are `perl-slop:information-security` and
`perl-slop:situational-awareness`.  The first keeps the details of a site out
of what you write.  The second makes you check a claim about the environment
before you state it.  Both apply to prose in any language, so their gates
apply to every project, Perl or not.

- Before an edit to any file, the prose skills, because an edit can add
  comments.  This covers the Edit and Write tools.  For a Bash
  command that writes a file, the gate applies only to a Perl file, as in the
  next item.  The hook finds the files that a command writes by their Perl
  names.  A gate on every redirect also refuses `2>&1`, so there is none.
  A redirect writes only its own file, so `2>/dev/null` writes no Perl file.
- Before an edit to a Perl file, `perl-slop:reading-perl` too.  This covers
  the Edit and Write tools, and a Bash command that writes a Perl file with
  `sed -i`, `perl -i`, `python3`, a redirect, `tee`, `cp`, `mv`, `install` or
  `patch`.  A Perl file is a `.pm`, `.pl`, `.t` or `.psgi` file, or a file
  with a `perl` shebang.
- Before any `git commit`, the prose skills, for the commit message.  When any changed file is Perl, also `perl-slop:data-perl`,
  `perl-slop:testing-perl` and `perl-slop:reviewing-perl`.  Each must be
  loaded after the commit at `HEAD` of that repository, by its commit time.
  A `git commit` that failed does not move `HEAD`, so it does not count, even
  when its command exited 0.  The changed files are what
  `git status` shows, staged or not, because a command that adds and commits
  has not added anything yet when the hook runs.
- Before a post to an issue, a pull request, a review, a release or a gist,
  the prose skills.  This covers `gh` and `glab` commands
  that write, and `gh api` with a field or a write method.  It also covers MCP
  tools whose names say that they create, add, update, post, submit, reply to
  or merge one of those.
- Before a post or a commit, the prose check of the repository, when it
  has one.  The hook runs it after the prose skills are loaded.  A section below says how a repository names its check.
- Before every `gh pr create`, `perl-slop:pull-requests`.  The skill says how
  a pull request closes the issue that it fixes, and what to find out before
  a pull request to another project.
- A `gh pr create` with no `--assignee` is refused, whatever skills are
  loaded.  The refusal asks for `--assignee @me`.  `@me` is the account that
  gh runs as.  A flag inside a quoted word, such as a title, does not count.
  GitHub tells nobody of what they did themselves, so a pull request that you
  open and assign to yourself does not reach your inbox.  If the sessions of
  Claude run gh as a bot, set `PERL_SLOP_ASSIGNEE` to your login in the `env`
  of the settings of Claude Code.  Then the gate refuses a pull request that
  is not assigned to that login, `@me` included.
- A Bash command that expands a shell variable, substitutes a command, or
  loops is refused, whatever skills are loaded.  This covers `$NAME`, `$?`,
  `${...}`, `$(...)`, `$((...))` and backquotes.  It covers them inside double
  quotes too, and in the body of a heredoc whose delimiter is not quoted.  A
  `for`, `while`, `until` or `select` at the start of a command is refused.
  So is the script of `bash -c`, `sh -c` and `eval`.  If a value is empty or
  unset when the command runs, the command does something else.  For example,
  if `$dir` is empty, `rm -rf "$dir/"` becomes `rm -rf /`.  So nobody can
  review the command that runs, and neither can the permission rules of
  Claude Code.  The refusal gives the model three ways out.  It can write each
  value out, unroll a loop, or write a script to its scratch directory.
  Text in single quotes is literal, so `awk '{print $2}'` and `perl -e '...'`
  are allowed.  A variable assignment such as `FOO=bar make` is allowed too.
  The hook runs this gate after the others, so a command first learns which
  skills it needs.  The gate does not read the remote command of `ssh`.

  A SessionStart hook also tells every session the rule before its first
  command, and again after each compaction, so that a session does not have to
  learn it from a refusal.  The rule says why the long form is the right one
  for a model.  People write variables and loops to save typing, and most of
  the shell that a model learned from was written that way.  A model does not
  need that saving, and the literal form removes a class of mistakes.  The
  text is `$SHELL_RULE` in `hooks/skill-gates.pl`, beside the gate.  A test
  checks that its examples agree with what the gate refuses and allows.
- A Bash command that pipes a command into `tail` or `head`, or that runs
  `tail -f`, is refused, whatever skills are loaded.  If the tests fail,
  `prove | tail` still exits 0, because a pipeline exits with the status of
  its last command.  The lines that `tail` drops are gone, so a question that they
  answer needs a second run.  And `tail -f` never exits, so a wait on it
  never ends.  The refusal points to `bin/keep-output` by its full path:

  ```
  bin/keep-output --log /path/to/scratch/prove.log -- prove -lr t
  ```

  It writes all of the output, stdout and stderr, to the log.  Then it prints
  the last 30 lines (`--lines N` for more) and a line with the status and the
  path, and it exits with the status of the command.  The log stays, so you
  can search it again.  A pipe into `tail` or `head` from a quick command
  that only reads or filters, such as `git log`, `ls`, `grep` or `sort`,
  is allowed.  So is `tail -f` under `timeout` or with `--pid`.  The
  SessionStart hook also tells every session this rule.
- Before a Bash command that runs `kill`, `pkill`, `killall` or `pgrep`,
  `perl-slop:killing-processes`, for a process in any language.  This covers
  those commands after `sudo` or `xargs`, and in a command substitution.
  `pkill -f` and `pgrep -f` match the whole command line, and the shell that
  runs the command has the pattern in its own command line.  So the pattern
  matches that shell, and a session once ended itself that way.
- Before a Bash command that runs `rsync` or `dd`, `cp` with `-r`, `-R` or
  `-a`, `scp -r`, or a `tar` that extracts, `perl-slop:copying-files`.  This
  covers those commands after `sudo` or `xargs`.  A copy of a tree that does
  not fit fills the filesystem, and then every write to it fails, for every
  process on the host.  The hook does not measure the copy.  To do that, it
  must parse the include and exclude rules of rsync, and the model can
  measure with the arguments that it is about to use.
- Before a Bash command that runs `perl -d`, or sets `PERLDB_OPTS`,
  `perl-slop:debugging-perl`.  `perl -d:NYTProf` loads a profiler, so it does
  not count.  The same gate covers an edit that adds `$DB::single`.  A run of
  the debugger with no terminal has pitfalls, and the skill lists them.
- Before a Bash command that runs `git rebase`, `git merge`, `git pull`,
  `git cherry-pick`, `git revert` or a force push, or `gh pr create` or
  `gh pr merge`, `perl-slop:keeping-history-linear`, for a repository in any
  language.  This covers those commands after `git -C dir` or `sudo`.  A
  merge commit makes a revert hard, and each level of merges makes it harder.
  So the skill asks for a genuine rebase when the user asks for one, and for a
  rebase onto the base of a branch before its pull request opens.
- On every prompt until they are loaded, a reminder of the prose skills,
  because a reply to the user is prose too.
  When a prompt is about speed in a Perl project, a reminder of
  `perl-slop:profiling-perl`.  When a prompt says upstream, or names a pull
  request to something other than master or main, a reminder of
  `perl-slop:pull-requests`.  When a prompt in a Perl project names the
  debugger, or says that a program did what it cannot do, a reminder of
  `perl-slop:debugging-perl`.  Reminders do not refuse anything.
- After the tenth read of a turn with no edit, in a Perl project, a reminder
  of `perl-slop:debugging-perl`, once for each prompt.  A read is a Read,
  Grep or Glob call, or a Bash command such as `grep`, `sed -n` or `git log`.
  A model that reads on and on with no edit is usually stuck on what a
  program did.  The debugger answers that, and more reading does not.

A `git commit`, `gh` or `glab` in the body of a heredoc is data, and does not
count as a command.  Neither does text in quotes: a `>`, a `;` or the name of
a program inside quotes is not shell syntax, so `grep 'x => y' lib/Foo.pm`
only reads.

A skill counts when it is loaded after the last compaction, because a
compaction takes it out of the model's context.

A repository can ask for more skills in a `.perl-slop.json` at its root.  Each
gate maps a path glob to skills: `**` is any path, `*` is any name, and `?`
is one character of a name.

```json
{
  "before_edit":   { "lib/My/Recipe/**": ["writing-recipes"] },
  "before_commit": { "templates/**":     ["provisioning-recipes"] }
}
```

A `before_commit` entry applies to any changed file that matches it, Perl or
not.

A gate can name a skill of another plugin by its full name, for example
`"docs/**": ["simple-english:simple-english"]`. A skill counts as loaded under
its full name or under the part after the last `:`.

The hooks ignore a key that they do not read, so a misspelled gate turns its
rule off without a word. `conformance check` with a flavor of the
packaging-perl skill fails such a key. The check is `SkillGates` in
`skills/packaging-perl/conformance/troglodyne.yml`, and the schema there lists
the keys that the hooks read.

A repository can also name a prose check under `prose_check`.  A prose check
is a program that refuses prose that names what the repository keeps private,
such as its hosts, its accounts or its customers.  The skill asks the model
not to write those names.  The check catches the name that the model wrote
anyway.  The hook cannot know these names, but the repository can.  The check
can read its list from outside the repository, so the list is not public.

```json
{
  "prose_check": "scripts/prose-check"
}
```

The path is relative to the root of the repository, and the file must be
executable.  The hook runs the check before each post that the gate
for the prose skills covers, and before each `git commit`.
The check runs in the root of the repository, with no permission prompt, as
`prove` or `make` runs code of the repository.  It gets these on standard
input:

- Each word of `gh`, `glab` or `git`, such as a title, a body or a message.
  The directory after `git -C` is left out.
- The content of each file from which `gh`, `glab` or `git` reads the prose,
  in place of its name.  These are the files after `--body-file`, `--file`,
  `--input` and `-F`, and the file after `-F name=@` of `gh api`.
- Each word of `echo` or `printf`, and the body of each heredoc and here
  string, because they can pipe the prose in.
- For an MCP tool that posts, each string of the input of the tool.

Other words of the command, such as the directory of a `cd`, are not sent.  A
path can hold the name of the host that the session runs on, and a path is
not prose.  The line numbers that the check prints count the lines of its
input, so a word or a file starts a new line.

If the check exits 0, the action is allowed.  Any other exit refuses the
action.  The model gets what the check printed, standard error included, as
the reason.  So print the line and the kind of name that matched, and not the
name itself.  The model wrote the name, so it can find the name on that line.

The hook also refuses the action in these cases, because the repository asked
for the check:

- The check is not an executable file.
- The check exits with no output.  The reason then gives its exit status.
- The check does not exit in 5 seconds.  The hook stops it.

These skills are usually project skills in the `.claude/skills` directory of
the same repository. Claude Code registers project skills only for a session
that starts in that repository, or that adds it with `/add-dir`. So in any
other session, the Skill tool does not know them. When a refusal names a skill
that the repository keeps there, it also tells the model to ask you to run
`/add-dir` for that repository. Only you can run that command.

The hooks learn which skills are loaded from two sources.  After each Skill
call, a PostToolUse hook records the skill and the time in a file for the
session, in `CLAUDE_PLUGIN_DATA`.  The hooks also read the session
transcript, which shows a skill that a user loads by its `/name`.  If either
source shows a load, the load counts.  The record is needed because Claude Code
writes the transcript late.  When the next hook runs, the transcript often
does not show the last Skill call yet.  After a compaction, the SessionStart hook deletes the record.

Claude Code does not document the format of the transcript.  If a new
version of Claude Code changes it, the hooks can stop seeing a skill that a
user loaded.  If a refusal names a skill that you know is loaded, turn the
gates off as below, and report it.

The hook is `hooks/skill-gates.pl`.  It runs on the perl on your `PATH`, with
core modules only, and uses `Cpanel::JSON::XS` when it is installed, to read
a long transcript faster.  If the hook fails, the action is allowed.  To turn
the gates off, set `PERL_SLOP_GATES=0` in the environment that starts Claude
Code.  Its tests are `prove t/`.
