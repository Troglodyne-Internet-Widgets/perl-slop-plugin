# Using perl-slop with Pi

The skills, prompt templates and enforcement gates in this repository are
also a Pi package, so they can be enabled with one command:

```sh
# prerequisites (system side; the Pi package cannot install these)
sudo apt install perlnavigator          # the LSP tools need it
# perlbrew perl with Dist::Zilla, Perl::Critic, Perl::Tidy, NYTProf

# this package
pi install git:github.com/Troglodyne-Internet-Widgets/perl-slop-plugin@perl-slop--v0.24.0
pi update --extensions                   # pick up newer tags
```

For local development, `pi install ~/git/perl-slop-plugin` loads the
checkout without copying it. Edit, then run `/reload`.

## What you get

| Claude Code plugin piece | Pi equivalent |
|---|---|
| `skills/*/SKILL.md` | Package `skills/` — Pi loads skills natively (Agent Skills spec) |
| `commands/*.md` | `prompts/*.md` (`/test-perl`, `/review-perl`, `/profile-perl`) |
| `hooks/skill-gates.pl` | `extensions/perl-slop-gates.ts` — `tool_call` blocks, `before_agent_start` reminders |
| Perlnavigator | `extensions/perlnavigator.ts` — a hand-rolled JSON-RPC LSP client, spawned as `perlnavigator --stdio`. Seven tools: `perl_diagnostics`, `perl_definition`, `perl_hover`, `perl_completion`, `perl_symbols`, `perl_workspace_symbol`, `perl_format` (return-only, so applying a format still goes through the edit gates) |

`PERL_SLOP_GATES=0` disables the gates. `PERL_SLOP_ASSIGNEE` names the
required `gh pr create --assignee` value (default `@me`).

## Editing files in Pi

The edit tool takes `oldText` and `newText` as parameters. The
parameter layer unescapes backslashes the way JSON does. Double each
literal backslash exactly once in the parameter. Over-doubling or
under-doubling fails the match. The `write` tool preserves bytes
without this step.

Rendered tool output inserts a space after `<<<` that the file does
not contain. Do not copy rendered text that contains `<<<` into an
edit. The bytes are the fact, not the rendering. If an edit fails to
match, check the bytes first with `od` or `grep -F`. Re-typing the
same rendered text repeats the failure.

Keep edits short and single-purpose on regex-heavy lines. For a
change full of backslashes, write a small script and run it. The
`write` tool writes the script byte for byte, and the run either
succeeds or fails on the real file.

## Notes

- Pi skill names are bare (no `perl-slop:` prefix). `.perl-slop.json`
  `before_edit`/`before_commit`/`prose_check` entries are honoured; skill
  names there may keep their plugin prefix.
- Load detection: a skill counts once the model reads its `SKILL.md`
  (or `/skill:<name>` is submitted), reset on compaction.
- `hooks/skill-gates.pl` and `t/skill-gates.t` remain the test oracle for
  the TypeScript port. The shell lexer in the extension is a faithful port
  of `shell_commands()`, verified against the Perl original on a 116-case
  differential corpus.
- The Perlnavigator client answers `workspace/configuration` itself, so
  the perlbrew perl, the `.perlcriticrc`/`.perltidyrc` profiles and the
  `lib/` include path travel inside the extension instead of editor
  settings. `bin/perlnavigator-client.pl` is the standalone Perl
  reference client for the same protocol.
- `packaging-perl` scaffolds `AGENTS.md`, which Pi and Claude both read
  first.
- `t/pi-gates.t` runs the Pi harnesses in `t/pi/` under `prove`, skipping
  where Node, a Pi install, or `perlnavigator` is missing.
