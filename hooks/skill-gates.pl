#!/usr/bin/env perl
package PerlSlop::SkillGates;

use 5.014;
use strict;
use warnings;    ## no critic (RequireFatalWarnings) -- main() allows the action when decide() dies, so a fatal warning would turn a refusal into an allow
use re '/aasx';

use Cwd            ();
use File::Basename ();
use File::Path     ();
use File::Spec     ();
use File::Temp     ();
use JSON::PP       ();    ## no critic (PreferredModules) -- core, so the hook runs on any perl; see $JSON_CLASS
use List::Util     ();
use POSIX          ();
use Time::HiRes    ();
use Time::Local    ();

=head1 NAME

hooks/skill-gates.pl - refuse an edit, a commit, a post, a signal or a copy until the skills that it needs are loaded, and a Bash command that expands a variable

=head1 DESCRIPTION

Claude Code runs this as a hook of the perl-slop plugin, for C<PreToolUse> on
Edit, Write, C<MultiEdit>, C<NotebookEdit>, Bash and MCP tools, and for
C<UserPromptSubmit>.  It reads the hook's JSON on standard input, and prints a
decision as JSON, or nothing to allow.  F<README.md> says what each gate asks for and why.

It also runs for C<PostToolUse> on the Skill tool, to record the load, and for
C<SessionStart>, to tell the session how to write a Bash command and, after a
compaction, to forget the loads before it.  See
L</record_load(\%input)>.  It runs for C<PostToolUse> on Bash, Read, Grep and Glob
to count the reads of a turn.  See C<read_nudge>.

Before a post or a commit, it also runs the prose check that a repository
names in F<.perl-slop.json>.  See C<prose_check_gate>.

A skill counts as loaded when the transcript shows a Skill call for it, or
the text of the skill that a user's C</name> loads, or when this hook recorded
the load.  Each counts only after the last compaction.

Claude Code registers the skills of a project only for a session that starts
in it, or that adds it with C</add-dir>.  So when a gate asks for a skill that
another repository keeps, its refusal tells the model to ask the user for that
C</add-dir>.

It uses core modules only, because it runs on whatever perl the machine has.
It exits 0 whatever happens, so a fault in it allows the action rather than
stopping work.  C<PERL_SLOP_GATES=0> in the environment turns it off.

=cut

# edit and commit are for Perl.  prose is for anything written in any
# language, and for anything said to anyone.  signal is for any process,
# and copy for a copy of any tree.
# pr is for any pull request.
# debug is for a run of the perl debugger.
# history is for a command that shapes the history of a git branch.
# The plugin that this hook belongs to, whose skills are loaded when it runs.
our $PLUGIN = 'perl-slop';

our %BASE = (
    edit    => ['perl-slop:reading-perl'],
    commit  => [qw{perl-slop:data-perl perl-slop:testing-perl perl-slop:reviewing-perl}],
    prose   => [ 'perl-slop:information-security', 'perl-slop:situational-awareness' ],
    signal  => ['perl-slop:killing-processes'],
    copy    => ['perl-slop:copying-files'],
    pr      => ['perl-slop:pull-requests'],
    debug   => ['perl-slop:debugging-perl'],
    history => ['perl-slop:keeping-history-linear'],
);

our $CONFIG_NAME = '.perl-slop.json';

# The tools that change a file, and the tools that only read one.
our %EDIT_TOOL = map { $_ => 1 } qw{Edit Write MultiEdit NotebookEdit};
our %READ_TOOL = map { $_ => 1 } qw{Read Grep Glob};

# How long the prose check of a repository can take.  The hook itself has 10
# seconds in hooks.json, and it also reads the transcript.
our $PROSE_CHECK_SECONDS = 5;

# The flags of gh, glab and git that name a file that holds the prose: the
# body of an issue or a pull request, the input of gh api, or the message of
# a commit.
our %PROSE_FILE_FLAG   = map { $_ => 1 } qw{--body-file --file --input -F};
our $PROSE_FILE_OPT_RX = qr/\A--(?:body-file|file|input)=(.+)\z/s;

# A field of gh api that reads its value from a file, as in -F body=@notes.md.
our $FIELD_FROM_FILE_RX = qr/\A[^=\s]+=@(.+)\z/s;

# The transcript can be tens of megabytes, and JSON::PP is slow on long lines.
# So an XS parser when there is one, and the core one when there is not.
our $JSON_CLASS = ( eval { require Cpanel::JSON::XS; 1 } ? 'Cpanel::JSON::XS' : 'JSON::PP' );

our $PERL_EXT_RX = qr/[.](?:pm|pl|t|psgi)\z/;

# Every pattern in this file is compiled with /x, from the use re at the top,
# so a literal blank in one is written [ ] and a literal # is written [#].  It
# is compiled with /s too, so a . matches a newline, and \N is a character
# that is not one.

# A variable assignment that comes before a program, as in A=1 make.
our $ASSIGNMENT_RX = qr/ \w+=\S* /;

# A program that runs the program after it, and the reserved words and
# brackets that a program can follow.
our $RUNNER_RX  = qr/ sudo | env | xargs | nohup | nice | time | exec | command | timeout\s+\S+ /;
our $KEYWORD_RX = qr/ then | do | else | [\{!] /;

# One of those, with its own switches and assignments and the blanks after it.
our $WRAPPER_RX = qr/ (?:$RUNNER_RX|$KEYWORD_RX) (?:\s+(?:-\S+|$ASSIGNMENT_RX))* \s+ /;

# The switch of find that runs a program.
our $FIND_EXEC_RX = qr/ \s-(?:exec|execdir|ok|okdir)\s+ /;

# Where the program starts in the bare words of one command: after any
# variable assignments and the programs that run another, or after the -exec
# of find.  An argument that names a program, as in grep python, is not one.
our $PROGRAM_RX = qr{
    (?: \A (?:$ASSIGNMENT_RX\s+)* $WRAPPER_RX*
      | $FIND_EXEC_RX
    )
    (?:\S*/)?
};

# A command that writes the files that it names.  perltidy is left out,
# because it changes layout and not what the code does.  The -i of perl can
# follow other switches in one word, as in -pi, but not a switch whose argument
# is the rest of the word, as the -I of -Ilib is.  sed -i and perl -i count
# after any wrapper, since their switch says that they write, but a bare name
# counts only where the program starts.  A redirection is not here, because it
# writes only its own file.  See shell_commands.
our $SED_IN_PLACE_RX    = qr{ (?:\A|\s|/) sed\s+(?:-\w*\s+)*-\w*i };
our $PERL_IN_PLACE_RX   = qr{ (?:\A|\s|/) perl[\d.]*\s+(?:-\w+\s+)*-(?![IMmdDexXCV])\w*i };
our $WRITING_PROGRAM_RX = qr{ $PROGRAM_RX (?:python[\d.]*|tee|cp|mv|install|patch)(?![\w.-]) };
our $WRITES_RX          = qr{ $SED_IN_PLACE_RX | $PERL_IN_PLACE_RX | $WRITING_PROGRAM_RX };

# Where a new command can start in a Bash command line.
# A newline starts a command as much as a semicolon does.  Without it here,
# every gate read only the first line of a multi-line command: `echo hi\ngit
# commit -m x` was not a commit, and the same on the far side of a heredoc was
# not either.
our $COMMAND_START_RX = qr/(?:\A|[;&|(\n]|\bthen\b|\bdo\b)\s*/;

# A Bash command that posts to an issue, a pull request, a release or a gist.
# The verbs of gh and glab that post, the switches of gh api that send a field
# or a body, and the methods that write.
our $GH_VERB_RX       = qr/ create | comment | edit | review | close | reopen | merge /;
our $GLAB_VERB_RX     = qr/ create | note | update | close | reopen | merge /;
our $WRITE_METHOD_RX  = qr/ POST | PATCH | PUT /;
our $API_SEND_FLAG_RX = qr/ -[fF] | --(?:raw-)?field | --input | -X\s*$WRITE_METHOD_RX | --method[=\s]+$WRITE_METHOD_RX /;
our $GH_ISSUE_POST_RX = qr{ gh\s+(?:issue|pr)\s+$GH_VERB_RX };
our $GH_RELEASE_RX    = qr{ gh\s+(?:release|gist)\s+(?:create|edit) };
our $GLAB_POST_RX     = qr{ glab\s+(?:issue|mr)\s+$GLAB_VERB_RX };
our $GH_POST_RX       = qr{ (?: $GH_ISSUE_POST_RX | $GH_RELEASE_RX | $GLAB_POST_RX )(?![\w-]) };
our $GH_API_SEND_RX   = qr{ gh\s+api\b [^;&|\n]*? \s (?:$API_SEND_FLAG_RX)(?![\w-]) };
our $PUBLISH_RX       = qr{
    $COMMAND_START_RX $GH_POST_RX
  | $COMMAND_START_RX $GH_API_SEND_RX
};

# An MCP tool that posts to an issue, a pull request, a review or a comment,
# such as mcp__github__add_issue_comment.  Tools that only read are left out.
# A tool name has no newline, but \N keeps the pattern from crossing one.
our $PUBLISH_VERB_RX   = qr/ create | add | update | edit | post | submit | reply | merge /;
our $PUBLISH_THREAD_RX = qr/ issue | pull | merge_request /;
our $PUBLISH_ITEM_RX   = qr/ comment | review | discussion | release | note /;
our $PUBLISH_NOUN_RX   = qr/ $PUBLISH_THREAD_RX | $PUBLISH_ITEM_RX /;
our $PUBLISH_TOOL_RX   = qr/\Amcp__\N*(?:$PUBLISH_VERB_RX\N*$PUBLISH_NOUN_RX|$PUBLISH_NOUN_RX\N*$PUBLISH_VERB_RX)/i;

# sudo and xargs before the program that they run, with their switches.
our $SUDO_RX  = qr/ sudo\s+(?:-\S+\s+)* /;
our $XARGS_RX = qr/ xargs\s+(?:-\S+\s+)* /;

# A Bash command that signals a process, or picks processes by pattern.  pgrep
# is here because a pattern it matches is how the wrong PID gets chosen.
our $SIGNAL_RX = qr{
    $COMMAND_START_RX
    $SUDO_RX?
    $XARGS_RX?
    (?:kill|pkill|killall|pgrep)(?![\w-])
};

# A Bash command that copies a tree, so that it can fill a disk.  A cp without
# -r, -R or -a copies files that the command names, and is left out.  A short
# flag can be in a cluster, as in cp -pr or tar xzf, and tar takes its first
# word without the dash.  A capital X is the exclude file of tar, not -x.
# Under /aa, [[:alpha:]] is A-Z and a-z, and [[:alnum:]] adds 0-9.
our $WORDS_BEFORE_FLAG_RX = qr/(?:[^;&|\n]*?\s)?/;
our $CP_TREE_FLAG_RX      = qr{ -[[:alpha:]]*[rRa] | --(?:recursive|archive)(?![\w-]) };
our $TAR_EXTRACT_FLAG_RX  = qr{ -[[:alpha:]]*x | --(?:extract|get)(?![\w-]) };
our $CP_TREE_RX           = qr{ cp\s+  $WORDS_BEFORE_FLAG_RX $CP_TREE_FLAG_RX };
our $SCP_TREE_RX          = qr{ scp\s+ $WORDS_BEFORE_FLAG_RX -[[:alnum:]]*r };
our $TAR_EXTRACT_RX       = qr{ tar\s+ (?: [[:alpha:]]*x[[:alpha:]]*\s | $WORDS_BEFORE_FLAG_RX $TAR_EXTRACT_FLAG_RX ) };
our $COPY_RX              = qr{
    $COMMAND_START_RX
    $SUDO_RX?
    $XARGS_RX?
    (?: (?:rsync|dd)(?![\w-])
      | $CP_TREE_RX
      | $SCP_TREE_RX
      | $TAR_EXTRACT_RX
    )
};

# A Bash command that shapes the history of a branch: one that joins, moves or
# undoes commits, a push that replaces what the remote has, and the opening and
# merging of a pull request.  The switches of git, such as -C dir, can come
# before its command.  A force push is -f in a cluster, --force and its two
# safer forms, or a refspec that starts with +.
our $GIT_PROGRAM_RX = qr{ git (?: \s+-[Cc]\s+\S+ | \s+--[\w-]+(?:=\S+)? )* \s+ };
our $FORCE_PUSH_RX  = qr{ push\s+ $WORDS_BEFORE_FLAG_RX (?: -[[:alpha:]]*f(?![\w-]) | --force(?:-with-lease|-if-includes)?(?![\w-]) | \+\S ) };
our $HISTORY_GIT_RX = qr{ (?:rebase|merge|pull|cherry-pick|revert)(?![\w-]) | $FORCE_PUSH_RX };
our $HISTORY_RX     = qr{
    $COMMAND_START_RX
    $SUDO_RX?
    (?: $GIT_PROGRAM_RX $HISTORY_GIT_RX
      | gh\s+pr\s+(?:create|merge)(?![\w-])
    )
};

# A Bash command that runs the perl debugger.  -d:Module loads a module such as
# Devel::NYTProf in place of the debugger, so it is left out.  A switch that
# takes no argument can come before the d in one word, as in -wd, and -de 0
# starts the debugger on an expression.
our $DEBUG_WRAPPER_RX = qr/ sudo | setsid | timeout\s+\S+ | env /;
our $PERL_PROGRAM_RX  = qr{ (?:\S*/)?perl[\d.]* };
our $PERL_DEBUG_RX    = qr{ $PERL_PROGRAM_RX\s+ (?:[^\s;&|]+\s+)*? -[wWXcnpastTUl]*d[eE]?(?=\s|\z) };
our $DEBUGGER_RX      = qr{
    $COMMAND_START_RX
    (?:$ASSIGNMENT_RX\s+)*
    (?:$DEBUG_WRAPPER_RX\s+)*
    $PERL_DEBUG_RX
  | \bPERLDB_OPTS=
};

# A turn that reads this many times with no edit, in a Perl project, gets a
# reminder of debugging-perl.  Each Read, Grep and Glob is one read, and so is
# a Bash command that only shows files or history.
our $READS_BEFORE_NUDGE = 10;
our $READ_PROGRAM_RX    = qr/ grep | rg | ag | cat | head | tail | ls | find | perldoc | sed\s+-n /;
our $GIT_READ_RX        = qr/ git\s+(?:-C\s+\S+\s+)?(?:grep|log|show|blame|diff|status) /;
our $READ_COMMAND_RX    = qr{
    \A\s* (?:cd\s+\S+\s*&&\s*)?
    (?: $READ_PROGRAM_RX | $GIT_READ_RX )(?![\w-])
};

# A pipeline that waits on a command through tail or head.  The pipeline exits
# with the status of tail, so a failure looks like a success, and the lines that
# tail drops are gone.  A quick command that only reads or filters, such as git
# log or sort, can feed one: its status is rarely the question, and it costs
# nothing to run again.  tail -f never ends, unless timeout or --pid ends it.
our $TRIM_RX           = qr/ $PROGRAM_RX (?:tail|head)(?![\w.-]) /;
our $GIT_LIST_VERB_RX  = qr/ ls-files | ls-tree | rev-list | shortlog | reflog | cat-file /;
our $GIT_REF_VERB_RX   = qr/ branch | tag | for-each-ref /;
our $GIT_LIST_RX       = qr/ git\s+(?:-C\s+\S+\s+)?(?:$GIT_LIST_VERB_RX|$GIT_REF_VERB_RX) /;
our $TEXT_FILTER_RX    = qr/ sort | uniq | cut | tr | awk | jq | sed | wc | column | nl | paste /;
our $PRINTER_RX        = qr/ echo | printf | seq | yes | ps | printenv /;
our $FILTER_RX         = qr/ $TEXT_FILTER_RX | $PRINTER_RX /;
our $QUICK_RX          = qr/ $PROGRAM_RX (?:$READ_PROGRAM_RX|$GIT_READ_RX|$GIT_LIST_RX|$FILTER_RX)(?![\w-]) /;
our $FOLLOW_FLAG_RX    = qr/ -[[:alpha:]]*[fF][[:alnum:]]* | --follow(?:=\S+)? /;
our $FOLLOW_RX         = qr/ $PROGRAM_RX tail (?:\s+\S+)*? \s+ (?:$FOLLOW_FLAG_RX) (?=\s|\z) /;
our $BOUNDED_FOLLOW_RX = qr/ \A (?:$ASSIGNMENT_RX\s+)* (?:\S*\/)?timeout\s | \s--pid(?:=|\s) /;

# A prompt that says that a program did what its code says it cannot do, or
# that names the debugger.
our $DEBUGGER_WORD_RX = qr{ \bdebugger\b | \bperl\s+-d\b | \$DB::single\b | \bstumped\b }i;
our $STOP_VERB_RX     = qr{ refused | died | failed | stopped | caught | rejected }i;
our $SHOULD_HAVE_RX   = qr{ \bshould(?:n't|\s+not)?\s+have\s+$STOP_VERB_RX\b }i;
our $HOW_DID_IT_RX    = qr{ \bhow\s+(?:did|does|could|can)\s+(?:it|that|this)\b }i;
our $GOT_PAST_RX      = qr{ \b(?:get\s+(?:past|through)|slip|pass(?:es|ed)?)\b }i;
our $DID_INDEED_RX    = qr{ \bit\s+did\s+(?:indeed|in\s+fact|actually)\b }i;
our $STUCK_RX         = qr{
    $DEBUGGER_WORD_RX
  | $SHOULD_HAVE_RX
  | $HOW_DID_IT_RX (?:[^.?!]{0,40}?) $GOT_PAST_RX
  | \bbug\s+is\s+real\b
  | $DID_INDEED_RX
}i;

# A loop at the start of one command, in its bare words, after any reserved
# word that can come before it, as the do of an outer loop can.
our $RESERVED_RX = qr/ (?:then|do|else|elif|time|[!{]) \s+ /xs;
our $LOOP_RX     = qr/ \A $RESERVED_RX* (for|while|until|select) (?=\s|\z) /xs;

# A shell that runs the word after its -c, and eval, which runs its words.
our $INNER_SHELL_RX = qr/ $PROGRAM_RX (?:ba|da|[kz])? sh \s+ (?:-\S+\s+)*? -[[:alpha:]]*c (?=\s|\z) /xs;
our $EVAL_RX        = qr/ $PROGRAM_RX eval (?=\s|\z) /xs;

# How to write a Bash command that expansion_gate refused.
our $EXPANSION_ADVICE = join q{  },
  'Do not put shell variables, command substitutions or loops in a Bash call.',
  'A value that is empty or unset when it runs changes what the command does, as rm -rf "$dir/" becomes rm -rf / when $dir is empty.',
  'Write each path and value out literally.',
  'Read the output of one command, then write the value into the next.',
  'Unroll a loop into one command for each item, in one call or in several.',
  'If the command needs logic, write a short script to your scratch directory, with the values in it, and run that file.',
  'A $ in single quotes, as in awk \'{print $2}\', is literal and allowed.';

# What every session is told at its start, so that it writes a Bash command
# that expansion_gate allows, and does not have to learn the rule from a refusal.
our $SHELL_RULE = <<'EOF';
# Shell commands

This rule is for the commands that you run with the Bash tool.  It is not for a
script that you write for people or for a program to use, such as a script in a
repository or a template.  Write those as usual, with variables and loops, and
quote each variable.

Do not put a shell variable, a command substitution or a loop in a Bash call.
A value that is empty or unset when the command runs changes what the command
does.  For example, `rm -rf "$dir/"` becomes `rm -rf /` when `$dir` is empty.
The perl-slop plugin refuses such a command.

People use variables and loops to save themselves typing, and most of the
shell that you learned from was written by people who hate tedious work.  You
do not need that saving.  To write a command out once for each item costs you
nothing.  Each literal command is also one that the user and the permission
rules can read before it runs.  So do the tedious form every time:

- Unroll a loop into one plain command for each item, in one call or in
  several.
- Read the output of one command, then write the value literally into the
  next.  Do not keep it in a variable.
- If a command needs logic, write a short script to your scratch directory,
  with the values written into it, and run that file.
- To change a file, use the Read and Edit tools.

A `$` in single quotes is literal and allowed, as in `awk '{print $2}'`.  So is
an assignment in front of a command, as in `FOO=bar make`.
EOF

# What every session is told at its start, so that it waits on a command in a
# way that waiter_gate allows.  session_rules puts in the path of keep-output.
our $WAITER_RULE = <<'EOF';
# Waiting on a command

Do not pipe a build, a test run or any slow command into `tail` or `head`,
and do not run `tail -f`.  The pipeline exits with the status of `tail`, so
a failure looks like a success, and the lines that `tail` drops are gone.
`tail -f` never exits.  The perl-slop plugin refuses such a command.

Run the command under keep-output instead:

    KEEP_OUTPUT --log <scratch dir>/prove.log -- prove -lr t

It writes all of the output to the log, prints the last 30 lines
(`--lines N` for more), and exits with the status of the command.  Then
grep or read the log as often as you need, rather than run the command again.
EOF

# The start of a gh pr create, in the bare words of one command.
our $PR_CREATE_RX = qr/${COMMAND_START_RX}gh\s+pr\s+create(?![\w-])/;

# A token of a Bash command outside quotes, in the order that shell_commands
# tries them: a line continuation, an escape, a quote, a command or process
# substitution, a backquote, a redirection, the end of a command, a bracket,
# blanks, a run of anything else, or a single character that is none of them.
our $REDIRECT_TOKEN_RX = qr{ &>>? | >> | >[|&] | <<< | <<-? | <[&>] | [<>] };
our $END_TOKEN_RX      = qr{ && | \|\| | ;; | \|& | [;&|\n] };
our $OPEN_TOKEN_RX     = qr{ \\\n | \\. | ['"`] | [\$<>]\( };
our $SHELL_TOKEN_RX    = qr{\G(
    $OPEN_TOKEN_RX
  | $REDIRECT_TOKEN_RX
  | $END_TOKEN_RX
  | [()]
  | [ \t]+
  | [^\\'"`\$<>&|;()\s]+
  | .
)};

# A token inside double quotes: an escape, the end of the quotes or a
# backquote, a command substitution, or a run of anything else.
our $QUOTED_TOKEN_RX = qr/\G(\\[\\"\$`\n]|["`]|\$\(|[^\\"\$`]+|.)/;

# What follows a $ that expands a parameter: a name, a digit, a special
# parameter, or the brace of ${...}.
our $PARAMETER_TAIL_RX = qr/ [[:alpha:]_]\w* | [[:digit:]?#\@*!\$-] | \{ /xs;
our $PARAMETER_RX      = qr/ \A ($PARAMETER_TAIL_RX) /xs;

# The redirections that write the file that follows them.  >& writes one only
# when what follows it is not a descriptor, as the 1 of 2>&1 is.
our $WRITE_REDIRECT_RX = qr/\A(?:>|>>|>\||&>|&>>|<>)\z/;
our $DESCRIPTOR_RX     = qr/\A(?:\d+|-)\z/;

# The delimiter of a heredoc.  << before a number is a shift, as in $((1<<2)).
our $HEREDOC_END_RX = qr/\A[[:alpha:]_][\w.-]*\z/;

# What shell_commands does with each token outside quotes that is not part of a
# word.  Each is called with the state of the parse and the token.
our %SHELL_ACTION = (
    "\\\n" => sub { },
    q{'}   => sub { my ($parse) = @_; $parse->{text} =~ m/\G([^']*)'?/gc; shell_add( $parse, $1, 1 ) },    ## no critic (ProhibitCaptureWithoutTest) -- the match cannot fail, because it takes the empty string
    q{"}   => sub { my ($parse) = @_; shell_add( $parse, q{}, 1 ); push @{ $parse->{frames} }, { kind => q{"} } },
    '`'    => sub { my ($parse) = @_; shell_frame($parse) eq '`' ? shell_close($parse) : shell_substitute( $parse, '`' ) },
    '$'    => sub { my ($parse) = @_; shell_parameter($parse);   shell_add( $parse, '$', 0 ) },
    '('    => sub { my ($parse) = @_; shell_end_command($parse); push @{ $parse->{frames} }, { kind => '(' } },
    ')'    => \&shell_close_bracket,
    "\n"   => sub { my ($parse) = @_; shell_end_command($parse); shell_bodies($parse) },
    '$('   => sub { shell_substitute( $_[0], '$(' ) },
    (
        map {
            $_ => sub { shell_open( $_[0], '$(' ) }
        } '<(',
        '>('
    ),
    ( map { $_ => \&shell_end_command } qw{; & && || ;;} ),
    ( map { $_ => \&shell_pipe } qw{| |&} ),
    ( map { $_ => \&shell_redirect } qw{> >> >| >& &> &>> < << <<- <<< <& <>} ),
);

# An --assignee among the arguments of gh pr create, and the logins it names.
our $ASSIGNEE_RX = qr/(?<!\S)(?:--assignee(?:=|\s+|\z)|-a\s*)(\S*)/;

# A prompt about a pull request to somebody else's project.
our $PR_TO_RX    = qr/\b(?:PR|pull\s+request)s?\s+(?:to|on|for)\s+/i;
our $UPSTREAM_RX = qr/\bupstream\b|$PR_TO_RX(?!(?:master|main)\b)\w/i;

# A prompt about speed.
our $SLOW_WORD_RX  = qr/ slow(?:er|ly|ness)? | profil\w* /i;
our $TIMEOUT_RX    = qr/ time[ds]?[ -]?out | timing[ ]out /i;
our $TAKES_LONG_RX = qr/ performance | takes?[ ](?:too[ ])?long | faster /i;
our $SLOW_RX       = qr/\b(?:$SLOW_WORD_RX|$TIMEOUT_RX|$TAKES_LONG_RX)\b/i;

our $SKILL_DIR_RX = qr{Base[ ]directory[ ]for[ ]this[ ]skill:[ ]\S*/([^/\s]+)\s};

exit main() unless caller;

=head1 SUBROUTINES

=head2 main()

Reads the hook's input, prints the decision, and returns 0.

=cut

sub main {
    return 0 if ( $ENV{PERL_SLOP_GATES} // q{} ) eq '0';

    my $input = read_json( \*STDIN );
    return 0 if ref $input ne 'HASH';

    my $out = eval { decide($input) };
    print JSON::PP->new->canonical->encode($out) if $out;
    return 0;
}

=head2 decide(\%input)

Returns what to print for this hook event, or undef to allow it and say
nothing.

    my $output = decide(\%input);

=cut

sub decide {
    my ($input) = @_;

    my $event = $input->{hook_event_name} // q{};
    return prompt_reminder($input) if $event eq 'UserPromptSubmit';
    return record_load($input)     if $event eq 'PostToolUse' && ( $input->{tool_name} // q{} ) eq 'Skill';
    return read_nudge($input)      if $event eq 'PostToolUse';
    return session_start($input)   if $event eq 'SessionStart';
    return                         if $event ne 'PreToolUse';

    my $tool = $input->{tool_name}  // q{};
    my $args = $input->{tool_input} // {};

    if ( $EDIT_TOOL{$tool} ) {
        my $file = $args->{file_path} // $args->{notebook_path} // return;
        if ( adds_breakpoint($args) ) {
            my $out = debug_gate($input);
            return $out if $out;
        }
        return edit_gate( $input, [ [ $file, $args->{content} ] ] );
    }

    if ( $tool eq 'Bash' ) {
        my $command = $args->{command} // return;
        return bash_gate( $input, $command ) // waiter_gate($command) // expansion_gate($command);
    }

    if ( $tool =~ $PUBLISH_TOOL_RX ) {
        return publish_gate($input) // prose_check_gate( $input->{cwd} // Cwd::getcwd(), join( "\n", strings_in($args) ) );
    }
    return;
}

=head2 bash_gate(\%input, $command)

The refusal of the first gate that asks for something before the Bash
C<$command>: a skill, the prose check of the repository, or an assignee.
Undef when none does.  C<decide> runs C<expansion_gate> after it, so a
command learns first what it needs, and then how to write it.

    my $output = bash_gate(\%input, $command);

=cut

sub bash_gate {
    my ( $input, $command ) = @_;
    my $dir = command_dir( $command, $input->{cwd} );
    if ( is_commit($command) ) {
        my $out = commit_gate( $input, $dir ) // prose_check_gate( $dir, command_prose( $command, $dir ) );
        return $out if $out;
    }
    if ( is_signal($command) ) {
        my $out = signal_gate($input);
        return $out if $out;
    }
    if ( is_copy($command) ) {
        my $out = copy_gate($input);
        return $out if $out;
    }
    if ( is_debugger($command) ) {
        my $out = debug_gate($input);
        return $out if $out;
    }
    if ( is_history($command) ) {
        my $out = history_gate($input);
        return $out if $out;
    }
    if ( defined pr_create_args($command) ) {
        my $out = pr_gate($input);
        return $out if $out;
    }
    if ( is_publish($command) ) {
        my $out = publish_gate($input) // prose_check_gate( $dir, command_prose( $command, $dir ) );
        return $out            if $out;
        return assignee_gate() if is_unassigned_pr($command);
        return;
    }
    my @files = written_perl_files( $command, $dir );
    return edit_gate( $input, [ map { [$_] } @files ] ) if @files;
    return;
}

=head2 prose_check_gate($dir, $prose)

Refuses a post or a commit whose C<$prose> the repository at C<$dir> rejects.
A repository names its check under C<prose_check> in F<.perl-slop.json>: a
path to an executable, relative to its root.  The check gets C<$prose> on
standard input and runs in the root.  If it exits 0, the action is allowed.
Any other exit refuses it, with what the check printed as the reason.  A
check that is not an executable file, or that does not exit in
C<$PROSE_CHECK_SECONDS>, refuses too, because the repository asked for it.

    my $output = prose_check_gate($dir, $prose);

=cut

sub prose_check_gate {
    my ( $dir, $prose ) = @_;

    my $root  = checkout_root($dir)          // return;
    my $named = config($root)->{prose_check} // return;
    return if ref $named;

    my $check = File::Spec->rel2abs( $named, $root );
    my $about = "The prose check of $root, $named,";
    return deny("$about is not an executable file.  Ask the user to fix it or to take it out of $CONFIG_NAME.  Do not post or commit another way.") if !-f $check || !-x $check;    ## no critic (ValuesAndExpressions::ProhibitFiletest_f ValuesAndExpressions::ProhibitFiletest_rwxRWX) -- exec needs a plain file with the execute bit, and a directory can have that bit too

    my ( $status, $said ) = run_prose_check( $check, $root, $prose );
    return if $status == 0;

    $said =~ s/\s+\z//;
    $said = $status < 0 ? "it gave no answer in $PROSE_CHECK_SECONDS seconds" : "it exited $status with no reason" if $said eq q{};
    return deny( "$about refused this:\n$said\n" . 'Take out what it names, then try again.  If the check is wrong, ask the user.  Do not post or commit another way.' );
}

=head2 run_prose_check($check, $root, $prose)

Runs the program at C<$check> in C<$root>, with C<$prose> on standard input,
and returns its exit status and what it printed, standard error included.
The status is -1 when it did not exit in C<$PROSE_CHECK_SECONDS>, and is then
killed, or when it could not start.  A check that a signal ended has 128 plus
the number of the signal, as a shell reports it.

    my ($status, $output) = run_prose_check($check, $root, $prose);

=cut

sub run_prose_check {
    my ( $check, $root, $prose ) = @_;

    my $in = File::Temp->new;
    print {$in} $prose;
    close($in) or return ( -1, "could not write its input: $!" );

    my $pid = open( my $out, '-|' ) // return ( -1, "could not start: $!" );    ## no critic (ProhibitPipeOpen InputOutput::RequireBriefOpen) -- a fork with core perl, whose output is read under an alarm, so the handle stays open for the read
    if ( !$pid ) {
        open( STDIN, '<', $in->filename ) or POSIX::_exit(127);
        open( STDERR, '>&', \*STDOUT )    or POSIX::_exit(127);
        chdir($root)                      or POSIX::_exit(127);
        exec {$check} $check              or POSIX::_exit(127);                 ## no critic (logicLAB::ProhibitShellDispatch) -- running the check that the repository names is what this child is for
    }

    my $said = eval {
        local $SIG{ALRM} = sub { die "timeout\n" };
        Time::HiRes::alarm($PROSE_CHECK_SECONDS);
        local $/ = undef;
        my $text = <$out> // q{};
        Time::HiRes::alarm(0);
        $text;
    };
    if ( !defined $said ) {
        kill 'KILL', $pid;
        close($out);    ## no critic (InputOutput::RequireCheckedSyscalls) -- the check was killed, so close is false, and the status is -1 whatever it says
        return ( -1, q{} );
    }
    close($out);        ## no critic (InputOutput::RequireCheckedSyscalls) -- false for any nonzero exit, and $? is what this returns
    return ( $? & 127 ? 128 + ( $? & 127 ) : $? >> 8, $said );
}

=head2 command_prose($command, $dir)

The prose of a Bash command that posts or commits, one word or body on each
line:

=over

=item *

Each word of a C<gh>, C<glab> or C<git> in it, such as a title, a body or a
message.  In place of a file that the prose is read from, the content of that
file: the file after C<--body-file>, C<--file>, C<--input> or C<-F>, or after
C<-F name=@> of C<gh api>.  A relative file is relative to C<$dir>.  The
directory after C<git -C> is left out.

=item *

Each word of an C<echo> or a C<printf>, which can pipe the prose in.

=item *

The body of each heredoc and each here string.

=back

Other words, such as the directory of a C<cd>, are paths and not prose, and
are left out.  A path can hold the name of the host that the session runs on.

    my $prose = command_prose($command, $dir);

=cut

sub command_prose {
    my ( $command, $dir ) = @_;

    my @prose;
    foreach my $simple ( shell_commands($command) ) {
        push @prose, @{ $simple->{input} };
        my $program = bare_text( $simple->{words} ) =~ m{\A(?:\S*/)?(gh|glab|git|echo|printf)(?!\S)} ? $1 : next;
        my @words   = map { $_->{text} } @{ $simple->{words} };
        my $reads   = $program ne 'echo' && $program ne 'printf';
        while ( defined( my $word = shift @words ) ) {
            if ( $program eq 'git' && $word eq '-C' ) {
                shift @words;
                next;
            }
            my $file;
            if ( $reads && $PROSE_FILE_FLAG{$word} ) {
                my $value = shift(@words) // next;
                if    ( $value =~ $FIELD_FROM_FILE_RX ) { $file = $1 }
                elsif ( index( $value, '=' ) >= 0 )     { push @prose, $value }
                else                                    { $file = $value }
            }
            elsif ( $reads && $word =~ $PROSE_FILE_OPT_RX ) {
                $file = $1;
            }
            else {
                push @prose, $word;
            }
            next if !defined $file || $file eq '-';
            open( my $fh, '<', File::Spec->rel2abs( $file, $dir ) ) or next;
            push @prose, do { local $/ = undef; <$fh> }
              // q{};
            close($fh);    ## no critic (InputOutput::RequireCheckedSyscalls) -- the file is read, and the check judges what was read whatever close says
        }
    }
    return join "\n", @prose;
}

=head2 strings_in($data)

Every string in C<$data>, a structure of hashes and arrays such as the input
of an MCP tool, in the order of its keys.

    my @strings = strings_in($data);

=cut

sub strings_in {
    my ($data) = @_;

    my ( @strings, @todo );
    @todo = ($data);
    while (@todo) {
        my $item = shift @todo;
        if    ( ref $item eq 'HASH' )         { unshift @todo, @{$item}{ sort keys %$item } }
        elsif ( ref $item eq 'ARRAY' )        { unshift @todo, @$item }
        elsif ( defined $item && !ref $item ) { push @strings, $item }
    }
    return @strings;
}

=head2 edit_gate(\%input, \@files)

Refuses an edit to any of C<@files> until C<perl-slop:information-security> and
C<perl-slop:situational-awareness> are loaded, for a file in any language, and C<perl-slop:reading-perl> too, for
a Perl file, and until the skills that F<.perl-slop.json> names under
C<before_edit> for its path are loaded.  Each item of C<@files> is a path and,
for a Write, the content that it writes.

    my $output = edit_gate(\%input, \@files);

=cut

sub edit_gate {
    my ( $input, $files ) = @_;

    my ( %needed, @perl, %roots );
    $needed{$_} = 1 for @{ $BASE{prose} };
    foreach my $pair (@$files) {
        my ( $file, $content ) = @$pair;
        my $root = checkout_root($file);
        $roots{$root} = 1 if defined $root;
        if ( is_perl( $file, $content ) ) {
            $needed{$_} = 1 for @{ $BASE{edit} };
            push @perl, $file;
        }
        $needed{$_} = 1 for configured( $root, 'before_edit', relative( $root, $file ) );
    }

    my $loaded  = loaded_skills($input);
    my @missing = grep { !defined is_loaded( $loaded, $_ ) } sort keys %needed;
    return if !@missing;

    my @named = @perl ? @perl : map { $_->[0] } @$files;
    return deny( "Load @{[ list(@missing) ]} with the Skill tool before an edit to " . join( ', ', @named ) . ', then make the edit again.  A skill counts once it is loaded after the last compaction.' . add_dir_advice( [ sort keys %roots ], @missing ) . plugin_advice(@missing) );
}

=head2 commit_gate(\%input, $dir)

Refuses a commit in the checkout at C<$dir> until the skills it needs are
loaded after the commit at its C<HEAD>.  Those are
C<perl-slop:information-security> and C<perl-slop:situational-awareness> for
any commit, because every commit has a message, the three finishing skills when any changed file is Perl, and the
skills that F<.perl-slop.json> names under C<before_commit> for each changed
path.

The last commit is the one at C<HEAD>, by its commit time, and not a
C<git commit> in the transcript.  A command that runs C<git commit> and then
something else exits with the status of the last command, so its result in
the transcript does not say whether the commit happened.  Only a commit that
happened moves C<HEAD>.

    my $output = commit_gate(\%input, $dir);

=cut

sub commit_gate {
    my ( $input, $dir ) = @_;

    my $root    = checkout_root($dir) // return;
    my @changed = changed_files($root);

    my %needed = map { $_ => 1 } @{ $BASE{prose} };
    foreach my $path (@changed) {
        next if !is_perl( File::Spec->catfile( $root, $path ) );
        $needed{$_} = 1 for @{ $BASE{commit} };
        last;
    }
    $needed{$_} = 1 for map { configured( $root, 'before_commit', $_ ) } @changed;

    my $loaded  = loaded_skills($input);
    my $since   = head_time($root) // -1;
    my @missing = grep { ( is_loaded( $loaded, $_ ) // -2 ) <= $since } sort keys %needed;
    return if !@missing;

    return deny( "Before this commit, load @{[ list(@missing) ]} with the Skill tool and apply each to the " . 'changes, then commit again.  Each must be loaded after the last commit in this repository, ' . 'and after the last compaction.' . add_dir_advice( [$root], @missing ) . plugin_advice(@missing) );
}

=head2 plugin_advice(@missing)

A sentence for each plugin other than this one that owns a skill of
C<@missing>, named as C<plugin:skill>: if the Skill tool does not know the
skill, the plugin is not enabled in this session, and only the user can install
and enable it.  It tells the model to stop and ask, rather than to find another
way to make the change.  An empty string when there is none.

    my $text = plugin_advice(@missing);

=cut

sub plugin_advice {
    my (@missing) = @_;

    my %of;
    foreach my $skill (@missing) {
        my ( $plugin, $name ) = split m/:/, $skill, 2;
        next if !defined $name || $plugin eq q{} || $plugin eq $PLUGIN;
        push @{ $of{$plugin} }, $skill;
    }
    return join q{}, map { "  If the Skill tool does not know @{[ list( @{ $of{$_} } ) ]}, the plugin $_ is not enabled in this session.  Stop, and ask the user to install and enable it.  Do not change the repository, or make the change another way, to get past this gate." } sort keys %of;
}

=head2 add_dir_advice(\@roots, @missing)

A sentence for each repository at one of C<@roots> that keeps any of
C<@missing> in its F<.claude/skills>: if the Skill tool does not know them, ask
the user to run C</add-dir> for that repository, which only the user can run.
An empty string when there is none.

    my $text = add_dir_advice(\@roots, @missing);

=cut

sub add_dir_advice {
    my ( $roots, @missing ) = @_;

    my @said;
    foreach my $root (@$roots) {
        my @kept;
        foreach my $skill (@missing) {
            push @kept, $skill if -e File::Spec->catfile( $root, '.claude', 'skills', $skill, 'SKILL.md' );
        }
        next if !@kept;
        push @said, "  If the Skill tool does not know @{[ list(@kept) ]}, ask the user to run /add-dir $root, which loads the skills of that repository, then load them.";
    }
    return join( q{}, @said );
}

=head2 publish_gate(\%input)

Refuses a post to an issue, a pull request, a review, a release or a gist
until C<perl-slop:information-security> and C<perl-slop:situational-awareness>
are loaded.

    my $output = publish_gate(\%input);

=cut

sub publish_gate {
    my ($input) = @_;
    return load_gate( $input, $BASE{prose}, 'a post to an issue, a pull request, a review, a release or a gist', 'post again' );
}

=head2 signal_gate(\%input)

Refuses a command that signals a process, or that picks processes by pattern,
until C<perl-slop:killing-processes> is loaded.

    my $output = signal_gate(\%input);

=cut

sub signal_gate {
    my ($input) = @_;
    return load_gate( $input, $BASE{signal}, 'a command that signals a process or picks processes by pattern', 'run it again' );
}

=head2 copy_gate(\%input)

Refuses a command that copies a tree until C<perl-slop:copying-files> is
loaded.  The hook does not measure the copy, because to do that it must parse
the include and exclude rules of rsync, and a wrong parse blocks a good copy
or passes a bad one.  The model can measure with the arguments that it is
about to use.

    my $output = copy_gate(\%input);

=cut

sub copy_gate {
    my ($input) = @_;
    return load_gate( $input, $BASE{copy}, 'a command that copies a tree', 'measure the copy and the free space, and run it again' );
}

=head2 debug_gate(\%input)

Refuses a command that runs the perl debugger, or an edit that adds
C<$DB::single>, until C<perl-slop:debugging-perl> is loaded.

    my $output = debug_gate(\%input);

=cut

sub debug_gate {
    my ($input) = @_;
    return load_gate( $input, $BASE{debug}, 'a run of the perl debugger, or a breakpoint in the code', 'try it again' );
}

=head2 history_gate(\%input)

Refuses a command that shapes the history of a git branch, or that opens or
merges a pull request, until C<perl-slop:keeping-history-linear> is loaded.

Returns the refusal as a HashRef, or undef when the skill is loaded.

    my $output = history_gate(\%input);

=cut

sub history_gate {
    my ($input) = @_;
    return load_gate( $input, $BASE{history}, 'a command that shapes the history of a branch, or opens or merges a pull request', 'run it again' );
}

=head2 is_history($command)

Whether a Bash command runs C<git rebase>, C<git merge>, C<git pull>,
C<git cherry-pick>, C<git revert> or a force push, or C<gh pr create> or
C<gh pr merge>, at its start, after a separator, after C<sudo>, or in a command
substitution.  Text in quotes or in the body of a heredoc does not count.

Returns 1 when it does, and an empty string otherwise.

    my $bool = is_history($command);

=cut

sub is_history {
    my ($command) = @_;
    return bare_command($command) =~ $HISTORY_RX ? 1 : q{};
}

=head2 is_debugger($command)

Whether the Bash C<$command> runs the perl debugger, or sets C<PERLDB_OPTS>.
C<-d:Module> loads a module in place of the debugger, so it does not count.

    my $bool = is_debugger($command);

=cut

sub is_debugger {
    my ($command) = @_;
    return bare_command($command) =~ $DEBUGGER_RX;
}

=head2 adds_breakpoint(\%tool_input)

Whether the input of an Edit, Write or C<MultiEdit> puts C<$DB::single> into a
file.

    my $bool = adds_breakpoint(\%tool_input);

=cut

sub adds_breakpoint {
    my ($args) = @_;
    my @edits  = ref $args->{edits} eq 'ARRAY' ? grep { ref eq 'HASH' } @{ $args->{edits} } : ();
    my @text   = grep { defined } $args->{content}, $args->{new_string}, $args->{new_source}, map { $_->{new_string} } @edits;
    return List::Util::any { m/\$DB::single\b/ } @text;
}

=head2 read_nudge(\%input)

The C<PostToolUse> output that reminds the model of C<perl-slop:debugging-perl>
once for a prompt, after the turn read C<$READS_BEFORE_NUDGE> times with no
edit, in a Perl project.  A model that reads on and on without an edit is
usually stuck on what the program did.  Undef otherwise, or when the skill is
loaded.

The transcript is written late, so the count can lag by a call or two.  So it
fires at the first call that sees enough reads, and a file in
C<CLAUDE_PLUGIN_DATA> records the prompt that it fired for.

    my $output = read_nudge(\%input);

=cut

sub read_nudge {
    my ($input) = @_;

    my $tool = $input->{tool_name} // q{};
    return if !$READ_TOOL{$tool} && $tool ne 'Bash';
    my $root = checkout_root( $input->{cwd} // q{.} ) // return;
    return if !looks_like_perl_project($root);

    my ( $reads, $prompt_at ) = reads_this_turn( $input->{transcript_path} );
    return if $reads < $READS_BEFORE_NUDGE;

    my $file = nudge_file( $input->{session_id} ) // return;
    return if ( read_first_line($file) // q{} ) eq $prompt_at;

    return if defined is_loaded( loaded_skills($input), $BASE{debug}[0] );

    File::Path::make_path( File::Basename::dirname($file) );
    open( my $fh, '>', $file ) or return;
    print {$fh} "$prompt_at\n";
    close($fh);    ## no critic (InputOutput::RequireCheckedSyscalls) -- a record that did not get written only lets the reminder come again, and this one still goes out

    return {
        hookSpecificOutput => {
            hookEventName     => 'PostToolUse',
            additionalContext => "This turn read the code $reads times with no edit.  If the program did something that the code seems not to allow, " . 'stop reading and load perl-slop:debugging-perl, then run the program to that branch under perl -d.',
        },
    };
}

=head2 reads_this_turn($transcript_path)

The number of reads since the last prompt of the user, after the last
compaction, and the timestamp of that prompt as the transcript writes it.  An
Edit, Write, C<MultiEdit> or C<NotebookEdit> sets the count back to 0.

    my ($reads, $prompt_at) = reads_this_turn($transcript_path);

=cut

sub reads_this_turn {
    my ($path) = @_;

    return ( 0, q{} ) if !defined $path;
    open( my $fh, '<', $path ) or return ( 0, q{} );    ## no critic (InputOutput::RequireBriefOpen) -- the transcript can be tens of megabytes, so it is read a line at a time
    seek_past_compaction($fh);

    my $json = $JSON_CLASS->new;
    my ( $reads, $prompt_at ) = ( 0, q{} );
    while ( my $line = <$fh> ) {
        my $tool_use = index( $line, '"tool_use"' ) >= 0;
        my $prompt   = !$tool_use && index( $line, '"type":"user"' ) >= 0 && index( $line, '"tool_result"' ) < 0;
        next if !$tool_use && !$prompt;

        my $entry = eval { $json->decode($line) } or next;
        if ($prompt) {
            ( $reads, $prompt_at ) = ( 0, $entry->{timestamp} // q{} );
            next;
        }
        my $content = entry_content($entry);
        foreach my $block ( grep { ref eq 'HASH' && ( $_->{type} // q{} ) eq 'tool_use' } @{ ref $content eq 'ARRAY' ? $content : [] } ) {
            my $name  = $block->{name} // q{};
            my $input = $block->{input};
            if ( $EDIT_TOOL{$name} ) {
                $reads = 0;
            }
            elsif ( $READ_TOOL{$name} || ( $name eq 'Bash' && ( $input->{command} // q{} ) =~ $READ_COMMAND_RX ) ) {
                $reads++;
            }
        }
    }
    close($fh);    ## no critic (InputOutput::RequireCheckedSyscalls) -- the lines are read, and what they say does not change with what close says
    return ( $reads, $prompt_at );
}

=head2 nudge_file($session_id)

The file in which C<read_nudge> records the prompt that it last fired for, or
undef for a session id that cannot be a file name.

    my $path = nudge_file($session_id);

=cut

sub nudge_file {
    my ($session_id) = @_;
    my $loads = loads_file($session_id) // return;
    ( my $file = $loads ) =~ s/loads-([\w-]+)[.]jsonl\z/nudge-$1.txt/;
    return $file;
}

=head2 read_first_line($path)

The first line of the file at C<$path>, without its newline, or undef when
there is no such file.

    my $line = read_first_line($path);

=cut

sub read_first_line {
    my ($path) = @_;
    open( my $fh, '<', $path ) or return;
    my $line = <$fh>;
    close($fh);    ## no critic (InputOutput::RequireCheckedSyscalls) -- the line is read, and it does not change with what close says
    chomp $line if defined $line;
    return $line;
}

=head2 pr_gate(\%input)

Refuses a pull request, to any repository, until C<perl-slop:pull-requests>
is loaded.

    my $output = pr_gate(\%input);

=cut

sub pr_gate {
    my ($input) = @_;
    return load_gate( $input, $BASE{pr}, 'a pull request', 'run it again' );
}

=head2 assignee_gate()

Refuses a C<gh pr create> that does not assign the pull request to the account
that C<PERL_SLOP_ASSIGNEE> names, or to anybody when it names none.  Without it,
the refusal asks for C<@me>, the account that C<gh> runs as.  A session whose C<gh>
runs as a bot names the reviewer there, because GitHub tells nobody of what they
did themselves.

    my $output = assignee_gate();

=cut

sub assignee_gate {
    my $wanted = wanted_assignee();
    return deny( "Pass --assignee $wanted to gh pr create, then run it again.  " . 'PERL_SLOP_ASSIGNEE names the account that reviews these pull requests.' ) if $wanted ne q{};
    return deny( 'Pass --assignee @me to gh pr create, then run it again.  ' . '@me is the account that gh runs as, so the pull request reaches the inbox of the user.' );
}

=head2 expansion_gate($command)

Refuses a Bash command that expands a parameter, substitutes a command, or
loops, whatever skills are loaded.  See C<command_expansions>.  A value that
is empty or unset when the command runs changes what it does, as
C<rm -rf "$dir/"> does when C<$dir> is empty, and nobody reviewed the command
that it became.  The refusal says how to write the command without them.

    my $output = expansion_gate($command);

=cut

sub expansion_gate {
    my ($command) = @_;
    my @found = command_expansions($command) or return;
    return deny( 'This command has ' . list(@found) . ".  $EXPANSION_ADVICE" );
}

=head2 waiter_gate($command)

Refuses a Bash command that waits on a command through a pipe to C<tail> or
C<head>, or that runs C<tail -f>.  The first loses the exit status of the
command and every line that C<tail> drops; the second never ends.  The refusal
points to F<bin/keep-output> of this plugin, which keeps all the output in a
file, prints the end of it, and exits as the command did.  A pipe into C<tail>
from a quick command that only reads or filters, such as C<git log> or
C<sort>, is allowed, and so is C<tail -f> under C<timeout> or with C<--pid>.
This gate refuses whatever skills are loaded.

    my $output = waiter_gate($command);

=cut

sub waiter_gate {
    my ($command) = @_;
    my $why;
    foreach my $simple ( shell_commands($command) ) {
        my $bare = bare_text( $simple->{words} );
        if ( $bare =~ $FOLLOW_RX && $bare !~ $BOUNDED_FOLLOW_RX ) {
            $why = 'This command runs tail -f, which never exits, so a wait on it never ends either.';
            last;
        }
        if ( $bare =~ $TRIM_RX && slow_upstream($simple) ) {
            $why = 'This command pipes a command into tail or head.  The pipeline exits with the status of tail, not of the command, so a failure looks like a success.  And the lines that tail drops are gone, so a question that they answer means a second run.';
            last;
        }
    }
    return if !defined $why;
    my $tool = keep_output_path();
    return deny(
        "$why  Run the command under keep-output instead: $tool --log <your scratch directory>/<name>.log -- <command> <args>.  It writes all of the output, stdout and stderr, to the log, prints its last 30 lines (--lines N for more), and exits with the status of the command.  Then grep or read the log for anything else, as often as you need, rather than run the command again.  For a pipeline, give it as sh -c '...'.  Do not pipe keep-output into anything.  To see how far a running command has got, read its log with tail -n 50 <log>, without -f."
    );
}

=head2 slow_upstream(\%simple)

Whether a command that C<%simple> reads through a pipe is one that can take a
while or whose status matters: any command before it in the pipeline that is
not a quick read or filter, as C<$QUICK_RX> says.  A command with no words,
such as the end of a bracket, counts as slow, since what it ran is not known.

    my $bool = slow_upstream($simple);

=cut

sub slow_upstream {
    my ($simple) = @_;
    while ( my $before = $simple->{after} ) {
        return 1 if bare_text( $before->{words} ) !~ $QUICK_RX;
        $simple = $before;
    }
    return 0;
}

=head2 keep_output_path()

The absolute path of F<bin/keep-output> beside this hook, for a refusal to
name.  Claude Code does not put the F<bin/> of a plugin on the path of a Bash
command, so the refusal gives the whole path.

    my $path = keep_output_path();

=cut

sub keep_output_path {
    my $path = File::Spec->catfile( File::Basename::dirname(__FILE__), File::Spec->updir, 'bin', 'keep-output' );
    return Cwd::abs_path($path) // $path;
}

=head2 command_expansions($command)

What a Bash command expands or loops over, once each, in order: each
parameter, such as C<$HOME>, C<$?> or C<${...}>, each command substitution and
arithmetic expansion, and a loop that starts a command.  Text in single quotes,
or in the body of a heredoc with a quoted delimiter, is literal and does not
count.  The script of C<bash -c>, C<sh -c> or C<eval> counts, because that
shell expands it when it runs.

    my @names = command_expansions('echo "$HOME"');    # ('$HOME')

=cut

sub command_expansions {
    my ($command) = @_;
    my ( @names, @scripts );
    @scripts = ($command);
    while ( defined( my $script = shift @scripts ) ) {
        foreach my $simple ( shell_commands($script) ) {
            push @names, @{ $simple->{expansions} };
            push @names, ( $1 eq 'until' ? 'an' : 'a' ) . " $1 loop" if bare_text( $simple->{words} ) =~ $LOOP_RX;
            my $inner = inner_script( $simple->{words} );
            push @scripts, $inner if defined $inner;
        }
    }
    my %seen;
    return grep { !$seen{$_}++ } @names;
}

=head2 inner_script(\@words)

The script that one command hands to another shell: the word after the C<-c>
of C<bash>, C<sh>, C<dash>, C<ksh> or C<zsh>, or the words of C<eval> joined
with spaces.  Undef for any other command.

    my $script = inner_script($simple->{words});

=cut

sub inner_script {
    my ($words) = @_;
    my $after = words_after( $words, $INNER_SHELL_RX );
    if ($after) {
        my ($script) = map { $_->{text} } @$after;
        return $script;
    }
    $after = words_after( $words, $EVAL_RX ) // return;
    return join q{ }, map { $_->{text} } @$after;
}

=head2 wanted_assignee()

The login that C<PERL_SLOP_ASSIGNEE> names, or the empty string.

    my $login = wanted_assignee();

=cut

sub wanted_assignee {
    return $ENV{PERL_SLOP_ASSIGNEE} // q{};
}

=head2 load_gate(\%input, \@skills, $action, $retry)

Refuses C<$action> until each of C<@skills> is loaded after the last
compaction.  The refusal tells the model to load them, then to C<$retry>.

    my $output = load_gate(\%input, \@skills, $action, $retry);

=cut

sub load_gate {
    my ( $input, $skills, $action, $retry ) = @_;

    my $loaded  = loaded_skills($input);
    my @missing = grep { !defined is_loaded( $loaded, $_ ) } @$skills;
    return if !@missing;

    return deny( "Load @{[ list(@missing) ]} with the Skill tool before $action, then $retry.  " . 'A skill counts once it is loaded after the last compaction.' );
}

=head2 prompt_reminder(\%input)

Adds a reminder of C<perl-slop:information-security> and
C<perl-slop:situational-awareness> to every prompt until they are loaded, because a reply to the user is prose too.  Adds a reminder of
C<perl-slop:pull-requests> to a prompt that names upstream, or a pull request
to something other than master or main, when that skill is not loaded.  Adds a reminder of
C<perl-slop:profiling-perl> to a prompt about speed, in a Perl project, when
that skill is not loaded.  Adds a reminder of C<perl-slop:debugging-perl> to a
prompt that names the debugger, or says that a program did what it cannot do,
in a Perl project, when that skill is not loaded.

    my $output = prompt_reminder(\%input);

=cut

sub prompt_reminder {
    my ($input) = @_;

    my $loaded = loaded_skills($input);
    my ( $prompt, $cwd ) = @{$input}{qw{prompt cwd}};
    my @context;
    if ( my @missing = grep { !defined is_loaded( $loaded, $_ ) } @{ $BASE{prose} } ) {
        push @context, "Load @{[ list(@missing) ]} before you reply, and before you write any code, comment, " . 'commit message, issue or pull request.';
    }
    if ( ( $prompt // q{} ) =~ $UPSTREAM_RX && !defined is_loaded( $loaded, 'perl-slop:pull-requests' ) ) {
        push @context, 'This can be about a pull request to another project.  If it is, load ' . 'perl-slop:pull-requests before you search, change or write anything for it.';
    }
    if ( is_about_speed( $prompt, $cwd ) && !defined is_loaded( $loaded, 'perl-slop:profiling-perl' ) ) {
        push @context, 'This is about speed.  Load perl-slop:profiling-perl before concluding ' . 'anything, and measure before and after a change.';
    }
    if ( is_about_stuck( $prompt, $cwd ) && !defined is_loaded( $loaded, 'perl-slop:debugging-perl' ) ) {
        push @context, 'This can be about a program that did what its code seems not to allow.  If it is, load ' . 'perl-slop:debugging-perl, and run the program to that branch under perl -d rather than read on.';
    }
    return if !@context;

    return {
        hookSpecificOutput => {
            hookEventName     => 'UserPromptSubmit',
            additionalContext => join( '  ', @context ),
        },
    };
}

=head2 is_about_speed($prompt, $cwd)

Whether C<$prompt> is about speed, and C<$cwd> is in a Perl project.

    my $bool = is_about_speed($prompt, $cwd);

=cut

sub is_about_speed {
    my ( $prompt, $cwd ) = @_;
    return if ( $prompt // q{} ) !~ $SLOW_RX;
    my $root = checkout_root( $cwd // q{.} ) // return;
    return looks_like_perl_project($root);
}

=head2 is_about_stuck($prompt, $cwd)

Whether C<$prompt> names the debugger, or says that a program did what its
code says it cannot do, and C<$cwd> is in a Perl project.

    my $bool = is_about_stuck($prompt, $cwd);

=cut

sub is_about_stuck {
    my ( $prompt, $cwd ) = @_;
    return if ( $prompt // q{} ) !~ $STUCK_RX;
    my $root = checkout_root( $cwd // q{.} ) // return;
    return looks_like_perl_project($root);
}

=head2 deny($reason)

The C<PreToolUse> output that refuses the call.  Claude Code gives C<$reason> to
the model.

    my $output = deny($reason);

=cut

sub deny {
    my ($reason) = @_;
    return {
        hookSpecificOutput => {
            hookEventName            => 'PreToolUse',
            permissionDecision       => 'deny',
            permissionDecisionReason => $reason,
        },
    };
}

=head2 list(@names)

The names joined for a sentence: C<a>, C<a and b>, C<a, b and c>.

    my $text = list(@names);

=cut

sub list {
    my (@names) = @_;
    return $names[0] if @names == 1;
    return join( ', ', @names[ 0 .. $#names - 1 ] ) . " and $names[-1]";
}

=head2 is_loaded(\%loaded, $name)

The time, in epoch seconds, when C<$name> was last loaded, or undef.  A name
with a plugin prefix is also satisfied by the bare name, which is how the text
of a skill names its own directory.

    my $line = is_loaded(\%loaded, $name);

=cut

sub is_loaded {
    my ( $loaded, $name ) = @_;
    my ($bare) = $name =~ m/([^:]+)\z/;
    my @at     = grep { defined } $loaded->{$name}, $loaded->{$bare};
    return if !@at;
    return List::Util::max(@at);
}

=head2 loaded_skills(\%input)

The skills loaded in the session of the hook's C<%input>, each by the time
when it was last loaded.  See C<session>.

    my $loaded = loaded_skills(\%input);

=cut

sub loaded_skills {
    my ($input) = @_;
    my ( $path, $session_id ) = @{$input}{qw{transcript_path session_id}};
    return session( $path, $session_id )->{loaded};
}

=head2 session($transcript_path, $session_id)

What is known since the last compaction: C<loaded>, each skill by the time
when it was last loaded, in epoch seconds.  It reads the transcript, and adds
the loads that C<record_load> wrote for C<$session_id>.

The transcript alone is not enough.  Claude Code writes it some time after the
fact, so the Skill calls since the last Bash call are often not in it when the
next hook runs.  A load that only the transcript can show is then missed, and
the gate refuses a commit whose skills were loaded a moment before.

    my $state = session($transcript_path, $session_id);

=cut

sub session {
    my ( $path, $session_id ) = @_;

    my %state = ( loaded => {} );
    my $since = transcript_loads( \%state, $path );
    recorded_loads( \%state, $session_id, $since );
    return \%state;
}

=head2 transcript_loads(\%state, $transcript_path)

Adds to C<$state{loaded}> each load that the transcript shows after its last
compaction.  Returns the time of that compaction, or 0 when there is none.

    my $since = transcript_loads(\%state, $transcript_path);

=cut

sub transcript_loads {
    my ( $state, $path ) = @_;

    return 0 if !defined $path;
    open( my $fh, '<', $path ) or return 0;    ## no critic (InputOutput::RequireBriefOpen) -- the transcript can be tens of megabytes, so it is read a line at a time
    my $since = seek_past_compaction($fh);

    my $json = $JSON_CLASS->new;
    while ( my $line = <$fh> ) {
        next if !worth_decoding($line);
        my $entry   = eval { $json->decode($line) } or next;
        my $content = entry_content($entry);
        my $at      = entry_time($entry);

        if ( defined $content && !ref $content ) {
            note_skill_text( $state, $content, $at );
        }
        elsif ( ref $content eq 'ARRAY' ) {
            note_block( $state, $_, $at ) for grep { ref eq 'HASH' } @$content;
        }
    }
    close($fh);    ## no critic (InputOutput::RequireCheckedSyscalls) -- the lines are read, and what they say does not change with what close says
    return $since;
}

=head2 entry_content(\%entry)

The C<content> of the message of a transcript entry, a string or a list of
blocks, or undef when the entry has no message.

    my $content = entry_content(\%entry);

=cut

sub entry_content {
    my ($entry) = @_;
    my $message = $entry->{message};
    return ref $message eq 'HASH' ? $message->{content} : undef;
}

=head2 seek_past_compaction($fh)

Moves C<$fh> to the line after the last compaction, and returns the time of
that compaction.  With no compaction, it leaves C<$fh> at the start and
returns 0.  Nothing before a compaction counts, so it is not decoded.

    my $since = seek_past_compaction($fh);

=cut

sub seek_past_compaction {
    my ($fh) = @_;
    my ( $start, $boundary ) = ( 0, undef );
    while ( my $line = <$fh> ) {
        ( $start, $boundary ) = ( tell($fh), $line ) if index( $line, '"compact_boundary"' ) >= 0;
    }
    seek( $fh, $start, 0 ) or return 0;
    return 0 if !defined $boundary;
    return entry_time( eval { $JSON_CLASS->new->decode($boundary) } // {} );
}

=head2 entry_time(\%entry)

The C<timestamp> of a transcript entry in epoch seconds, or 0 when it has none
that this can read.

    my $seconds = entry_time(\%entry);

=cut

sub entry_time {
    my ($entry) = @_;
    my ( $y, $mo, $d, $h, $mi, $s, $frac ) = ( $entry->{timestamp} // q{} ) =~ m/\A(\d{4})-(\d\d)-(\d\d)T(\d\d):(\d\d):(\d\d)([.]\d+)?Z\z/
      or return 0;
    return Time::Local::timegm( $s, $mi, $h, $d, $mo - 1, $y ) + ( $frac // 0 );
}

=head2 worth_decoding($line)

Whether C<$line> can hold a load, by the strings in it.  Decoding every line
of a long transcript is what makes a scan slow.

    my $bool = worth_decoding($line);

=cut

sub worth_decoding {
    my ($line) = @_;
    return 1 if index( $line, '"name":"Skill"' ) >= 0;
    return 1 if index( $line, 'Base directory for this skill:' ) >= 0 && index( $line, 'invoked EARLIER' ) < 0;
    return 0;
}

=head2 note_block(\%state, \%block, $at)

Records a load that one block of a message shows, at the time C<$at>: a Skill
call, or the text of a skill that a user loaded.

=cut

sub note_block {
    my ( $state, $block, $at ) = @_;

    my $type  = $block->{type} // q{};
    my $name  = $block->{name} // q{};
    my $input = ref $block->{input} eq 'HASH' ? $block->{input} : {};

    if ( $type eq 'tool_use' && $name eq 'Skill' && defined $input->{skill} ) {
        note_load( $state, $input->{skill}, $at );
    }
    elsif ( $type eq 'text' ) {
        note_skill_text( $state, $block->{text}, $at );
    }
    return;
}

=head2 note_skill_text(\%state, $text, $at)

Records each skill whose text C<$text> carries.  The reminder that follows a
compaction also carries skill texts, cut short, and does not count.

=cut

sub note_skill_text {
    my ( $state, $text, $at ) = @_;
    return if !defined $text || index( $text, 'invoked EARLIER' ) >= 0;
    while ( $text =~ m/$SKILL_DIR_RX/g ) {
        note_load( $state, $1, $at );
    }
    return;
}

=head2 note_load(\%state, $name, $at)

Records that C<$name> was loaded at C<$at>, unless a later load of it is
already recorded.

=cut

sub note_load {
    my ( $state, $name, $at ) = @_;
    my $loaded = $state->{loaded};
    my $known  = $loaded->{$name};
    $loaded->{$name} = $at if !defined $known || $at > $known;
    return;
}

=head2 record_load(\%input)

For C<PostToolUse> on the Skill tool.  Appends the skill and the time to the file
of loads for the session, which C<recorded_loads> reads.  Returns undef, so
the hook prints nothing.

The hook runs just after the load, so the record is there for the next call.
The transcript can take longer.  See C<session>.

The record is best effort.  If it is not written, the transcript still shows
the load later, and a gate refuses at most once more.  So a failure here is
not checked.

=cut

sub record_load {
    my ($input) = @_;

    my $args  = $input->{tool_input};
    my $skill = ref $args eq 'HASH' ? $args->{skill} : undef;
    my $file  = loads_file( $input->{session_id} );
    return if !defined $skill || !defined $file;

    File::Path::make_path( File::Basename::dirname($file) );
    open( my $fh, '>>', $file ) or return;
    print {$fh} JSON::PP->new->canonical->encode( { skill => $skill, at => Time::HiRes::time() } ), "\n";
    close($fh);    ## no critic (InputOutput::RequireCheckedSyscalls) -- the record is best effort, see the POD
    return;
}

=head2 session_start(\%input)

For C<SessionStart>, from any source.  Calls C<forget_loads>, and returns the
output that gives the session C<$SHELL_RULE> as context.  A compaction takes
the rule out of the context too, so it comes back after one.

=cut

sub session_start {
    my ($input) = @_;
    forget_loads($input);
    return {
        hookSpecificOutput => {
            hookEventName     => 'SessionStart',
            additionalContext => session_rules(),
        },
    };
}

=head2 session_rules()

What a session is told at its start: C<$SHELL_RULE>, and C<$WAITER_RULE> with
the path of F<bin/keep-output> in it.

    my $text = session_rules();

=cut

sub session_rules {
    my $tool = keep_output_path();
    ( my $waiter = $WAITER_RULE ) =~ s/KEEP_OUTPUT/$tool/g;
    return "$SHELL_RULE
$waiter";
}

=head2 forget_loads(\%input)

After a compaction, removes the file of loads for the session, because a
compaction takes the skills out of the context.  Returns undef.

=cut

sub forget_loads {
    my ($input) = @_;
    return if ( $input->{source} // q{} ) ne 'compact';
    my $file = loads_file( $input->{session_id} ) // return;
    unlink $file;
    return;
}

=head2 recorded_loads(\%state, $session_id, $since)

Adds to C<$state{loaded}> each load that C<record_load> wrote for
C<$session_id> after the time C<$since>.  The time is a second guard after
C<forget_loads>, for a compaction that happened while the hook was not
installed.

=cut

sub recorded_loads {
    my ( $state, $session_id, $since ) = @_;

    my $file = loads_file($session_id) // return;
    open( my $fh, '<', $file ) or return;
    while ( my $line = <$fh> ) {
        my $load = eval { JSON::PP->new->decode($line) } or next;
        next if ref $load ne 'HASH';
        my ( $skill, $at ) = @{$load}{qw{skill at}};
        next if !defined $skill || ( $at // 0 ) <= $since;
        note_load( $state, $skill, $at );
    }
    close($fh);    ## no critic (InputOutput::RequireCheckedSyscalls) -- the lines are read, and what they say does not change with what close says
    return;
}

=head2 loads_file($session_id)

The file of loads for C<$session_id>, in C<CLAUDE_PLUGIN_DATA>, or in a
F<perl-slop> directory in the temporary directory when that is not set.
Undef for a session ID that is not letters, digits, C<_> and C<->, because it
becomes part of a path.

    my $file = loads_file($session_id);

=cut

sub loads_file {
    my ($session_id) = @_;
    return if !defined $session_id     || $session_id !~ m/\A[\w-]+\z/;
    my $dir = $ENV{CLAUDE_PLUGIN_DATA} || File::Spec->catdir( File::Spec->tmpdir, 'perl-slop' );
    return File::Spec->catfile( $dir, "loads-$session_id.jsonl" );
}

=head2 head_time($root)

The commit time of C<HEAD> in the checkout at C<$root>, in epoch seconds, or
undef when it has no commit or there is no C<git> on the C<PATH>.

    my $seconds = head_time($root);

=cut

sub head_time {
    my ($root) = @_;
    open( my $git, '-|', qw{git -C}, $root, qw{log -1 --format=%ct HEAD} ) or return;    ## no critic (ProhibitPipeOpen) -- core-only, and what git prints is the answer
    my $time = <$git>;
    close($git);                                                                         ## no critic (InputOutput::RequireCheckedSyscalls) -- false when git exits nonzero, as in a checkout with no commit, and then it printed no time
    return defined $time && $time =~ m/\A(\d+)/ ? $1 : undef;
}

=head2 is_commit($command)

Whether a Bash command runs C<git commit>, at its start or after a separator.
C<git commit-tree>, a C<git log> that mentions a commit, and a C<git commit>
in quotes or in the body of a heredoc, are not.

    my $bool = is_commit($command);

=cut

sub is_commit {
    my ($command) = @_;
    return bare_command($command) =~ m/${COMMAND_START_RX}git\s+(?:-\S+\s+\S+\s+)*commit(?![\w-])/;
}

=head2 is_publish($command)

Whether a Bash command posts to an issue, a pull request, a release or a gist
with C<gh> or C<glab>.  Text in quotes or in the body of a heredoc does not
count.

    my $bool = is_publish($command);

=cut

sub is_publish {
    my ($command) = @_;
    return bare_command($command) =~ $PUBLISH_RX;
}

=head2 is_unassigned_pr($command)

Whether a Bash command runs C<gh pr create> that assigns nobody, or, when
C<PERL_SLOP_ASSIGNEE> names an account, that does not assign that one.  Logins
compare in any case, as GitHub compares them.  A flag inside a quoted word, such
as a title, does not count.

    my $bool = is_unassigned_pr($command);

=cut

sub is_unassigned_pr {
    my ($command) = @_;
    my $args = pr_create_args($command) // return;

    my @assignees = map { split m/[,]/ } $args =~ m/$ASSIGNEE_RX/g;
    my $wanted    = wanted_assignee();
    return !@assignees if $wanted eq q{};
    return !List::Util::any { lc $_ eq lc $wanted } @assignees;
}

=head2 pr_create_args($command)

The arguments of the first C<gh pr create> in a Bash command, up to the end of
its command, or undef when it runs none.  Each argument is unquoted, with a
NUL for each blank in it, and they are joined with a space.  So a quoted word
stays one word, and a flag inside one, such as in a title, does not start a
word.  What a C<$(...)> prints is not known, so it adds nothing.  See
C<shell_commands>.

    my $args = pr_create_args($command);

=cut

sub pr_create_args {
    my ($command) = @_;
    foreach my $words ( map { $_->{words} } shell_commands($command) ) {
        my $args = words_after( $words, $PR_CREATE_RX ) // next;
        return join q{ }, map { $_->{text} =~ s/\s/\0/gr } @$args;
    }
    return;
}

=head2 is_signal($command)

Whether a Bash command runs C<kill>, C<pkill>, C<killall> or C<pgrep>, at its
start, after a separator, after C<sudo> or C<xargs>, or in a command
substitution.  Text in quotes or in the body of a heredoc does not count.

    my $bool = is_signal($command);

=cut

sub is_signal {
    my ($command) = @_;
    return bare_command($command) =~ $SIGNAL_RX;
}

=head2 is_copy($command)

Whether a Bash command runs C<rsync> or C<dd>, C<cp> with C<-r>, C<-R> or
C<-a>, C<scp -r>, or a C<tar> that extracts, at its start, after a separator,
after C<sudo> or C<xargs>, or in a command substitution.  Text in quotes or in
the body of a heredoc does not count.

    my $bool = is_copy($command);

=cut

sub is_copy {
    my ($command) = @_;
    return bare_command($command) =~ $COPY_RX;
}

=head2 shell_commands($command)

The simple commands of a Bash command, in the order that they start.  Each is
a hash of three lists:

=over

=item words

Its words.  Each is a hash of C<text>, the word as the program gets it, with
its quotes and escapes taken out, and C<bare>, the same word with a NUL for
each character that was quoted or escaped.  A gate matches the bare words, so
text in quotes, such as a C<< > >>, a C<;> or the name of a program, is not
read as shell syntax.

=item writes

The files that its redirections write.  C<< 2>&1 >> writes no file, and
C<< 2>/dev/null >> writes F</dev/null> and no other file.

=item input

The body of each heredoc that it reads, and each here string.  A body is data
for the command, and not a command that the shell runs.  But it is the program
of C<python3 -> or C<perl ->, so it counts for a command that writes.

=back

A command substitution, a process substitution, and each command inside
brackets, is a command of its own.  What a substitution prints is not known,
so it adds nothing to the word that it is in.  A C<#> at the start of a word
starts a comment.  The end of the text ends whatever is still open, so a
command that the shell refuses is read as far as it goes.

    my @commands = shell_commands($command);

=cut

sub shell_commands {
    my ($command) = @_;

    my $parse = { text => $command, commands => [], frames => [], heredocs => [], simple => shell_simple() };
    pos( $parse->{text} ) = 0;
    while ( pos( $parse->{text} ) < length $parse->{text} ) {
        if   ( shell_frame($parse) eq q{"} ) { shell_quoted_token($parse) }
        else                                 { shell_token($parse) }
    }
    my $frames = $parse->{frames};
    while ( my $frame = $frames->[-1] ) {
        if   ( $frame->{outer} ) { shell_close($parse) }
        else                     { pop @{ $parse->{frames} } }
    }
    shell_end_command($parse);
    return @{ $parse->{commands} };
}

=head2 shell_token(\%parse)

Reads one token outside double quotes, and does what C<%SHELL_ACTION> says
for it.  An escape adds its character, quoted.  Blanks end a word, a C<#> at
the start of a word skips to the end of the line, and anything else is part
of a word.

=cut

sub shell_token {
    my ($parse) = @_;
    $parse->{text} =~ m/$SHELL_TOKEN_RX/gc;
    my $token = $1;    ## no critic (ProhibitCaptureWithoutTest) -- the match cannot fail, because its last branch takes any character

    if ( my $action = $SHELL_ACTION{$token} ) { return $action->( $parse, $token ) }
    return shell_add( $parse, substr( $token, 1 ), 1 ) if is_escape($token);
    return shell_end_word($parse)                      if $token =~ m/\A[ \t]/;
    if ( !$parse->{word} && $token =~ m/\A[#]/ ) {
        $parse->{text} =~ m/\G[^\n]*/gc;
        return;
    }
    return shell_add( $parse, $token, 0 );
}

=head2 shell_quoted_token(\%parse)

Reads one token inside double quotes.  Everything there is quoted, but for a
command substitution, which starts a command of its own, and the closing
quote.  A backslash escapes only a C<$>, a backquote, a quote, a backslash or
a newline, and is kept before anything else.

=cut

sub shell_quoted_token {
    my ($parse) = @_;
    $parse->{text} =~ m/$QUOTED_TOKEN_RX/gc;
    my $token = $1;    ## no critic (ProhibitCaptureWithoutTest) -- the match cannot fail, because its last branch takes any character

    return pop @{ $parse->{frames} }          if $token eq q{"};
    return shell_substitute( $parse, $token ) if $token eq '$(' || $token eq '`';
    shell_parameter($parse)                   if $token eq '$';
    if ( is_escape($token) ) {
        my $char = substr $token, 1;
        return shell_add( $parse, $char eq "\n" ? q{} : $char, 1 );
    }
    return shell_add( $parse, $token, 1 );
}

=head2 is_escape($token)

Whether a token of C<shell_token> or C<shell_quoted_token> is a backslash and
the one character that it escapes.  A backslash at the end of the text is a
token of one character, and escapes nothing.

    my $bool = is_escape($token);

=cut

sub is_escape {
    my ($token) = @_;
    return length $token == 2 && substr( $token, 0, 1 ) eq '\\';
}

=head2 shell_simple()

A new simple command, with no words, writes, input or expansions.

    my $simple = shell_simple();

=cut

sub shell_simple {
    return { words => [], writes => [], input => [], expansions => [] };
}

=head2 shell_frame(\%parse)

What the parse is inside: C<">, C<$(>, a backquote, C<(>, or the empty
string at the top.

    my $kind = shell_frame(\%parse);

=cut

sub shell_frame {
    my ($parse) = @_;
    my $frames  = $parse->{frames};
    my $frame   = $frames->[-1] // return q{};
    return $frame->{kind};
}

=head2 shell_add(\%parse, $text, $quoted)

Adds C<$text> to the word being read, and starts one when there is none.  An
empty C<$text> starts a word, as C<''> does.

=cut

sub shell_add {
    my ( $parse, $text, $quoted ) = @_;
    my $word = $parse->{word} //= { text => q{}, bare => q{} };
    $word->{text} .= $text;
    $word->{bare} .= $quoted ? "\0" x length $text : $text;
    return;
}

=head2 shell_end_word(\%parse)

Ends the word being read.  It is a word of the command, or the file, the
delimiter or the string that the last redirection takes.

=cut

sub shell_end_word {
    my ($parse) = @_;
    my $word    = delete $parse->{word} // return;
    my $op      = delete $parse->{redirect};
    my $simple  = $parse->{simple};

    if ( !defined $op ) {
        push @{ $simple->{words} }, $word;
    }
    elsif ( $op =~ $WRITE_REDIRECT_RX || ( $op eq '>&' && $word->{text} !~ $DESCRIPTOR_RX ) ) {
        push @{ $simple->{writes} }, $word->{text};
    }
    elsif ( $op =~ m/\A<<-?\z/ && $word->{text} =~ $HEREDOC_END_RX ) {
        push @{ $parse->{heredocs} }, [ $simple, $word->{text}, $word->{bare} eq $word->{text} ];
    }
    elsif ( $op eq '<<<' ) {
        push @{ $simple->{input} }, $word->{text};
    }
    return;
}

=head2 shell_end_command(\%parse)

Ends the command being read, and keeps it if it has a word, writes a file or
expands something.

=cut

sub shell_end_command {
    my ($parse) = @_;
    shell_end_word($parse);
    delete $parse->{redirect};
    my $simple = $parse->{simple};
    push @{ $parse->{commands} }, $simple if @{ $simple->{words} } || @{ $simple->{writes} } || @{ $simple->{expansions} };
    $parse->{simple} = shell_simple();
    return;
}

=head2 shell_pipe(\%parse)

Ends the command being read at a C<|> or C<|&>, and links the command after
it to that one under C<after>, so a gate can follow a pipeline back to its
start.

=cut

sub shell_pipe {
    my ($parse) = @_;
    my $before = $parse->{simple};
    shell_end_command($parse);
    $parse->{simple}{after} = $before;
    return;
}

=head2 shell_redirect(\%parse, $op)

Starts the redirection C<$op>.  The digits of a word just before it, as in
C<< 2> >>, name a descriptor, and are not a word.

=cut

sub shell_redirect {
    my ( $parse, $op ) = @_;
    my $word = $parse->{word};
    if   ( $word && $word->{bare} =~ m/\A\d+\z/ ) { delete $parse->{word} }
    else                                          { shell_end_word($parse) }
    $parse->{redirect} = $op;
    return;
}

=head2 shell_open(\%parse, $kind)

Starts a substitution of C<$kind>, a C<$(> or a backquote, whose commands are
commands of their own.  The command and the word around it wait for its end.

=cut

sub shell_open {
    my ( $parse, $kind ) = @_;
    push @{ $parse->{frames} }, { kind => $kind, outer => [ @{$parse}{qw{simple word redirect}} ] };
    delete @{$parse}{qw{word redirect}};
    $parse->{simple} = shell_simple();
    return;
}

=head2 shell_substitute(\%parse, $kind)

Records a command substitution of C<$kind>, a C<$(> or a backquote, or an
arithmetic expansion C<$((>, on the command around it, and starts it.

=cut

sub shell_substitute {
    my ( $parse, $kind ) = @_;
    my $arithmetic = $kind eq '$(' && substr( $parse->{text}, pos( $parse->{text} ), 1 ) eq '(';
    push @{ $parse->{simple}{expansions} }, expansion_name( $arithmetic ? '$((' : $kind );
    return shell_open( $parse, $kind );
}

=head2 shell_parameter(\%parse)

Records the expansion of a parameter on the command being read, when the C<$>
just read starts one: a name, a digit, a special parameter such as C<$?>, or
a C<${>.  A C<$> before anything else, as in C<grep 'a$'> or C<"$">, is a plain
character.

=cut

sub shell_parameter {
    my ($parse) = @_;
    my $at = pos( $parse->{text} );
    push @{ $parse->{simple}{expansions} }, expansion_name("\$$1") if substr( $parse->{text}, $at ) =~ $PARAMETER_RX;
    return;
}

=head2 body_expansions($body)

What the body of a heredoc expands, when its delimiter has no quote: each
parameter, command substitution and arithmetic expansion that no backslash
escapes, in order.

    my @names = body_expansions("home is \$HOME\n");    # ('$HOME')

=cut

sub body_expansions {
    my ($body) = @_;
    my @names;
    while ( $body =~ m/ \\. | (\$\(\(?|`) | \$($PARAMETER_TAIL_RX) /gsx ) {
        push @names, expansion_name( $1 // "\$$2" ) if defined $1 || defined $2;
    }
    return @names;
}

=head2 expansion_name($token)

How a refusal names an expansion that starts with C<$token>: C<$(...)>,
C<$((...))>, a pair of backquotes or C<${...}>, or a parameter such as C<$HOME>
as it is.

=cut

sub expansion_name {
    my ($token) = @_;
    my %name = ( '$(' => '$(...)', '$((' => '$((...))', '`' => '`...`', '${' => '${...}' );
    return $name{$token} // $token;
}

=head2 shell_close(\%parse)

Ends the substitution that the parse is inside, and goes back to the command
and the word around it.  It adds nothing to that word, but starts it.

=cut

sub shell_close {
    my ($parse) = @_;
    shell_end_command($parse);
    @{$parse}{qw{simple word redirect}} = @{ pop( @{ $parse->{frames} } )->{outer} };
    shell_add( $parse, q{}, 1 );
    return;
}

=head2 shell_close_bracket(\%parse)

A C<)> ends a C<$(> that the parse is inside, or else the command, and the
bracket that it is inside if there is one.

=cut

sub shell_close_bracket {
    my ($parse) = @_;
    my $in = shell_frame($parse);
    return shell_close($parse) if $in eq '$(';
    shell_end_command($parse);
    pop @{ $parse->{frames} } if $in eq '(';
    return;
}

=head2 shell_bodies(\%parse)

Reads the body of each heredoc that the line just ended starts, in order, and
gives it to the command that reads it.  One with no terminator runs to the
end of the text.  A body whose delimiter has no quote or escape expands as a
double-quoted string does, so what it expands is the command's too.

=cut

sub shell_bodies {
    my ($parse) = @_;
    while ( my $heredoc = shift @{ $parse->{heredocs} } ) {
        my ( $reader, $end, $expands ) = @$heredoc;
        my $body = q{};
        if    ( $parse->{text} =~ m/\G(.*?)^[ \t]*\Q$end\E[ \t]*(?:\n|\z)/gcms ) { $body = $1 }
        elsif ( $parse->{text} =~ m/\G(.+)/gcs )                                 { $body = $1 }
        push @{ $reader->{input} },      $body;
        push @{ $reader->{expansions} }, body_expansions($body) if $expands;
    }
    return;
}

=head2 bare_text(\@words)

The bare form of C<@words>, a list of words from
C<shell_commands>, joined with a space.

    my $text = bare_text(\@words);

=cut

sub bare_text {
    my ($words) = @_;
    return join q{ }, map { $_->{bare} } @$words;
}

=head2 bare_command($command)

The bare words of each command of the Bash C<$command>, with a newline after
each command but the last.  So text in quotes or in the body of a heredoc is
not read as a command, and a pattern that starts at C<$COMMAND_START_RX>
finds each command.

    my $text = bare_command($command);

=cut

sub bare_command {
    my ($command) = @_;
    return join "\n", map { bare_text( $_->{words} ) } shell_commands($command);
}

=head2 words_after(\@words, $rx)

The words of one command that come after the first match of C<$rx> against
C<bare_text>, or undef when it does not match.

    my $words = words_after(\@words, $rx);

=cut

sub words_after {
    my ( $words, $rx ) = @_;
    bare_text($words) =~ $rx or return;
    my ( $at, $i ) = ( $+[0], 0 );
    while ( $i < @$words && $at > 0 ) {
        my $word = $words->[ $i++ ];
        $at -= length( $word->{bare} ) + 1;
    }
    return [ @{$words}[ $i .. $#$words ] ];
}

=head2 command_dir($command, $cwd)

The directory that a command runs its git in: the one after C<git -C>, or the
last C<cd> that starts a command, or C<$cwd>.

The last rather than the first, because C<cd a && cd b> ends up in b.  Any
command start rather than the start of the whole string, because a C<cd> on the
second line is as real as one on the first -- and while only the first was
matched, a commit after a heredoc was judged against whatever directory the
shell happened to be in rather than the repository it names.

A C<cd> in the body of a heredoc is data, so it does not count.

    my $dir = command_dir($command, $cwd);

=cut

sub command_dir {
    my ( $command, $cwd ) = @_;
    $cwd //= Cwd::getcwd();

    my ( $git, $cd );
    foreach my $words ( map { $_->{words} } shell_commands($command) ) {
        my $after = words_after( $words, qr/\bgit\s+-C(?!\S)/ );
        $git //= $after->[0] if $after;
        $after = words_after( $words, qr/${COMMAND_START_RX}cd(?!\S)/ );
        $cd    = $after->[0] if $after && @$after;
    }
    my $named = $git // $cd // return $cwd;

    my $dir = $named->{text};
    $dir =~ s{\A~(?=/|\z)}{$ENV{HOME} // q{~}}e if $named->{bare} =~ m/\A~/;
    return File::Spec->file_name_is_absolute($dir) ? $dir : File::Spec->catdir( $cwd, $dir );
}

=head2 written_perl_files($command, $dir)

The Perl files that a Bash command writes, relative to C<$dir>: the file of
each redirection that writes one, and each Perl file that a command which
writes names, in its words or in what it reads.  A command that only reads
writes nothing, whatever its quoted arguments say.

    my @files = written_perl_files($command, $dir);

=cut

sub written_perl_files {
    my ( $command, $dir ) = @_;

    my @named;
    foreach my $simple ( shell_commands($command) ) {
        push @named, @{ $simple->{writes} };
        next if bare_text( $simple->{words} ) !~ $WRITES_RX;
        push @named, ( map { $_->{text} } @{ $simple->{words} } ), @{ $simple->{input} };
    }

    my %seen;
    my @files = grep { !$seen{$_}++ } map { m{((?:[\w.~/-]+/)?[\w.-]+[.](?:pm|pl|t|psgi))\b}g } @named;
    my @paths;
    foreach my $file (@files) {
        push @paths, File::Spec->file_name_is_absolute($file) ? $file : File::Spec->catfile( $dir, $file );
    }
    return @paths;
}

=head2 is_perl($file, $content)

Whether C<$file> is Perl: by its extension, or by a C<perl> shebang in
C<$content> or in the file on disk.

    my $bool = is_perl($file, $content);

=cut

sub is_perl {
    my ( $file, $content ) = @_;
    return 1 if $file =~ $PERL_EXT_RX;

    my $first;
    if ( defined $content ) {
        ($first) = $content =~ m/\A([^\n]*)/;
    }
    elsif ( open( my $fh, '<', $file ) ) {
        $first = <$fh>;
        close($fh);    ## no critic (InputOutput::RequireCheckedSyscalls) -- the line is read, and it does not change with what close says
    }
    return defined $first && $first =~ m/\A[#]!.*\bperl\b/;
}

=head2 checkout_root($path)

The nearest directory at or above C<$path> with a F<.git> in it, which a
worktree has as a file, or undef.  C<$path> is a file, or a directory to start
from.

    my $root = checkout_root($path);

=cut

sub checkout_root {
    my ($path) = @_;
    my $dir = File::Spec->rel2abs($path);
    $dir = File::Basename::dirname($dir) if !-d $dir;
    while ( !-e File::Spec->catfile( $dir, '.git' ) ) {
        my $up = File::Basename::dirname($dir);
        return if $up eq $dir;
        $dir = $up;
    }
    return $dir;
}

=head2 relative($root, $file)

C<$file> relative to C<$root>, or C<$file> as it is when there is no root.

    my $relative = relative($root, $file);

=cut

sub relative {
    my ( $root, $file ) = @_;
    return defined $root ? File::Spec->abs2rel( File::Spec->rel2abs($file), $root ) : $file;
}

=head2 changed_files($root)

Every file that differs from HEAD, staged or not, and every untracked file.
All of them, and not only what is staged, because a command that adds and
commits has not added anything yet when this runs.

It asks C<git status>, because no core module reads a git index.  Without
C<git> on the C<PATH> it returns nothing, and the commit gate allows the
commit.

    my @paths = changed_files($root);

=cut

sub changed_files {
    my ($root) = @_;
    open( my $git, '-|', qw{git -C}, $root, qw{status --porcelain --untracked-files=all} ) or return;    ## no critic (ProhibitPipeOpen) -- core-only, and what git prints is the answer
    my @files;
    while ( my $line = <$git> ) {
        push @files, $1 if ( $line =~ s/\s+\z//r ) =~ m/\A..\s(?:.*\s->\s)?(.+)\z/;
    }
    close($git);                                                                                         ## no critic (InputOutput::RequireCheckedSyscalls) -- false when git exits nonzero, and then it printed no file
    return map { s/\A"(.*)"\z/$1/r } @files;
}

=head2 configured($root, $gate, $path)

The skills that F<.perl-slop.json> at C<$root> names under C<$gate> for the
globs that C<$path> matches.

    my @skills = configured($root, $gate, $path);

=cut

sub configured {
    my ( $root, $gate, $path ) = @_;
    return if !defined $root || !defined $path;

    my $globs = config($root)->{$gate};
    return if ref $globs ne 'HASH';

    my @skills;
    foreach my $glob ( sort keys %$globs ) {
        my $names = $globs->{$glob};
        push @skills, ref $names eq 'ARRAY' ? @$names : $names if $path =~ glob_rx($glob);
    }
    return @skills;
}

=head2 config($root)

What F<.perl-slop.json> at C<$root> holds, or an empty hash when it is not
there or is not a JSON object.

    my $config = config($root);

=cut

sub config {
    my ($root) = @_;
    open( my $fh, '<', File::Spec->catfile( $root, $CONFIG_NAME ) ) or return {};
    my $config = read_json($fh);
    close($fh);    ## no critic (InputOutput::RequireCheckedSyscalls) -- the file is read, and what it says does not change with what close says
    return ref $config eq 'HASH' ? $config : {};
}

=head2 read_json($fh)

The JSON that the rest of C<$fh> holds, or undef if it is not JSON.

    my $data = read_json($fh);

=cut

sub read_json {
    my ($fh) = @_;
    return eval {
        JSON::PP->new->decode( do { local $/ = undef; <$fh> } );
    };
}

=head2 glob_rx($glob)

A pattern for a path glob: C<**> is any path, C<*> is any name, and C<?> is
one character of a name.

    my $rx = glob_rx($glob);

=cut

sub glob_rx {
    my ($glob) = @_;
    my $rx     = join q{}, map { $_ eq '**' ? '\N*' : $_ eq '*' ? '[^/]*' : $_ eq '?' ? '[^/]' : quotemeta } split m/(\*\*|[*?])/, $glob;
    return qr/\A$rx\z/;
}

=head2 looks_like_perl_project($root)

Whether C<$root> has the files of a Perl distribution, or a F<lib/>.

    my $bool = looks_like_perl_project($root);

=cut

sub looks_like_perl_project {
    my ($root) = @_;
    foreach my $name (qw{dist.ini Makefile.PL Build.PL cpanfile META.json}) {
        return 1 if -e File::Spec->catfile( $root, $name );
    }
    return -d File::Spec->catdir( $root, 'lib' );
}

1;
