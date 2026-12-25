# Using perl-slop with Pi

The skills, prompt templates and enforcement gates in this repository are
also a Pi package, so they can be enabled with one command:

```sh
# prerequisites (system side; the Pi package cannot install these)
sudo apt install perlnavigator          # optional until the LSP client lands
# perlbrew perl with Dist::Zilla, Perl::Critic, Perl::Tidy, NYTProf

# this package
pi install git:github.com/Troglodyne-Internet-Widgets/perl-slop-plugin@v0.22.0
pi update --extensions                   # pick up newer tags
```

For local development, `pi install ~/git/perl-slop-plugin` loads the
checkout without copying it — edit, then `/reload`.

## What you get

| Claude Code plugin piece | Pi equivalent |
|---|---|
| `skills/*/SKILL.md` | Package `skills/` — Pi loads skills natively (Agent Skills spec) |
| `commands/*.md` | `prompts/*.md` (`/test-perl`, `/review-perl`, `/profile-perl`) |
| `hooks/skill-gates.pl` | `extensions/perl-slop-gates.ts` — `tool_call` blocks, `before_agent_start` reminders |
| Perlnavigator | `extensions/perlnavigator.ts` — deferred; hand-rolled LSP client, see its header |

`PERL_SLOP_GATES=0` disables the gates. `PERL_SLOP_ASSIGNEE` names the
required `gh pr create --assignee` value (default `@me`).

## Notes

- Pi skill names are bare (no `perl-slop:` prefix). `.perl-slop.json`
  `before_edit`/`before_commit`/`prose_check` entries are honoured; skill
  names there may keep their plugin prefix.
- Load detection: a skill counts once the model reads its `SKILL.md`
  (or `/skill:<name>` is submitted), reset on compaction.
- `hooks/skill-gates.pl` and `t/skill-gates.t` remain the test oracle for
  the TypeScript port; the shell lexer in the extension is a documented
  approximation pending a faithful port.
- `packaging-perl`'s `CLAUDE.md` template still scaffolds Claude Code
  projects; Pi reads `CLAUDE.md` too, but `AGENTS.md` is the neutral name
  for new distributions.
