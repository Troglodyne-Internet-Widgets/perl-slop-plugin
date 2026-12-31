#!/usr/bin/env perl
use 5.014;
use strict;
use warnings FATAL => 'all';
use re '/aasx';

=head1 NAME

t/skill-gates.t - which edits and commits hooks/skill-gates.pl refuses, and what it counts as a loaded skill

=head1 DESCRIPTION

Each case writes a transcript in the shape that Claude Code writes one, and
where a commit is involved, a real git repository in a temporary directory.
Each entry of a transcript is stamped a few seconds from now, one second
apart, and each repository's first commit is an hour old, so a load in a
transcript always comes after the commit at HEAD unless a case says otherwise.

=cut

use Test::More;
use File::Temp     qw{tempdir};
use File::Path     qw{make_path};
use File::Basename qw{dirname};
use JSON::PP       ();              ## no critic (PreferredModules) -- the hook it tests is core-only
use POSIX          ();
use FindBin;

# Where the hook records loads, fresh for this run.
local $ENV{CLAUDE_PLUGIN_DATA} = tempdir( CLEANUP => 1 );

# The account to assign a pull request to, which a case sets when it wants one.
delete $ENV{PERL_SLOP_ASSIGNEE};

require_ok("$FindBin::Bin/../hooks/skill-gates.pl");

my $JSON = JSON::PP->new->canonical;

# --- Transcript lines ---------------------------------------------------------

sub tool_use {
    my ( $id, $name, $input ) = @_;
    return { type => 'assistant', message => { role => 'assistant', content => [ { type => 'tool_use', id => $id, name => $name, input => $input } ] } };
}
sub skill     { my ( $id, $name )    = @_; return tool_use( $id, 'Skill', { skill => $name } ) }
sub bash      { my ( $id, $command ) = @_; return tool_use( $id, 'Bash', { command => $command } ) }
sub result    { my ( $id, $error )   = @_; return { type => 'user', message => { role => 'user', content => [ { type => 'tool_result', tool_use_id => $id, is_error => $error ? JSON::PP::true : JSON::PP::false, content => 'done' } ] } } }
sub said      { my ($text) = @_; return { type => 'user', message => { role => 'user', content => $text } } }
sub compacted { return { type => 'system', subtype => 'compact_boundary', content => 'Conversation compacted' } }

sub stamp { my ($epoch) = @_; return POSIX::strftime( '%Y-%m-%dT%H:%M:%S.000Z', gmtime $epoch ) }

sub transcript {
    my (@entries) = @_;
    my $dir       = tempdir( CLEANUP => 1 );
    my $at        = time + 10;                 ## no critic (PreferredModules) -- a stamp of the transcript holds whole seconds
    open( my $fh, '>', "$dir/t.jsonl" ) or die $!;
    foreach my $entry (@entries) {
        print {$fh} $JSON->encode( { timestamp => stamp( $at++ ), %$entry } ), "\n";
    }
    close($fh) or die $!;
    return "$dir/t.jsonl";
}

# --- Repositories -------------------------------------------------------------

sub repo {
    my (%files) = @_;
    my $root = tempdir( CLEANUP => 1 );
    local @ENV{qw{GIT_AUTHOR_DATE GIT_COMMITTER_DATE}} = ( '@' . ( time - 3600 ) . ' +0000' ) x 2;    ## no critic (PreferredModules) -- git takes a date in whole seconds
    git( $root, 'init', '-q' );
    git( $root, qw{config user.email test@test.test} );
    git( $root, qw{config user.name Test} );
    write_file( $root, 'README.md', "readme\n" );
    git( $root, 'add', '-A' );
    git( $root, qw{commit -q -m start} );
    write_file( $root, $_, $files{$_} ) for keys %files;
    return $root;
}

sub git {
    my ( $root, @args ) = @_;
    system( 'git', '-C', $root, @args ) == 0 or die "git @args failed";    ## no critic (ProhibitShellDispatch) -- a real repository is what the commit gate reads
    return;
}

sub write_file {
    my ( $root, $name, $content ) = @_;
    make_path( dirname("$root/$name") );
    open( my $fh, '>', "$root/$name" ) or die $!;
    print {$fh} $content;
    close($fh) or die $!;
    return;
}

# --- Asking the hook ----------------------------------------------------------

# The reason the hook gives for refusing, or undef if it allows.
sub refused {
    my (%input) = @_;
    my $out = PerlSlop::SkillGates::decide( { hook_event_name => 'PreToolUse', %input } ) // return;
    return specific( $out, 'permissionDecisionReason' );
}

# A field of the hookSpecificOutput of what the hook printed.
sub specific {
    my ( $out, $field ) = @_;
    my $specific = $out->{hookSpecificOutput};
    return $specific->{$field};
}

# The start of each refusal of expansion_gate.
my $EXPANSION_REFUSAL = qr/ \A This [ ] command [ ] has [ ] /xs;

# Asserts that the gates before expansion_gate allowed a Bash command: nothing
# refused it, or only expansion_gate did, for a command that expands something.
sub allowed_but_expansions {
    my ( $command, $transcript, $name ) = @_;
    my $why = run_bash( $command, $transcript );
    return is( $why, undef, $name ) if !PerlSlop::SkillGates::command_expansions($command);
    return like( $why, $EXPANSION_REFUSAL, "$name, but for what it expands" );
}

sub edit {
    my ( $file, $transcript, %more ) = @_;
    return refused( tool_name => 'Edit', tool_input => { file_path => $file }, transcript_path => $transcript, %more );
}

sub run_bash {
    my ( $command, $transcript, %more ) = @_;
    return refused( tool_name => 'Bash', tool_input => { command => $command }, transcript_path => $transcript, tool_use_id => 'current', %more );
}

# The skills that every gate for prose asks for.
my @PROSE     = map { "perl-slop:$_" } qw{information-security situational-awareness};
my @READING   = ( q{perl-slop:reading-perl}, @PROSE );
my $PULL      = 'perl-slop:pull-requests';
my $HISTORY   = q{perl-slop:keeping-history-linear};
my @FINISHING = ( ( map { "perl-slop:$_" } qw{data-perl testing-perl reviewing-perl} ), @PROSE );

# The Skill calls that every gate for prose needs.
sub prose {
    return map { skill( "p$_", $PROSE[$_] ) } 0 .. $#PROSE;
}

# The Skill calls that an edit to Perl needs.
sub reading {
    return map { skill( "r$_", $READING[$_] ) } 0 .. $#READING;
}

subtest 'an edit to Perl waits for reading-perl and information-security' => sub {
    my $root = repo( 'lib/Foo.pm' => "package Foo;\n1;\n" );
    my $file = "$root/lib/Foo.pm";

    my $why = edit( $file, transcript() );
    foreach my $skill (@READING) {
        like( $why, qr/\Q$skill\E/, "refused, naming $skill, when nothing is loaded" );
    }
    is( edit( $file, transcript( reading() ) ), undef, 'allowed once both are loaded' );
    like( edit( $file, transcript( skill( 's1', 'perl-slop:reading-perl' ) ) ), qr/information-security/, 'one of two is not enough' );
    like( edit( $file, transcript( reading(), compacted() ) ),                  qr/reading-perl/,         'refused again after a compaction' );

    my @by_name = map { said("Base directory for this skill: /x/skills/$_\n\nI'm using it") } qw{reading-perl information-security situational-awareness};
    is( edit( $file, transcript(@by_name) ), undef, 'a skill that a user loaded by its /name counts' );
    like(
        edit( $file, transcript( said("The following skills were invoked EARLIER in this session\nBase directory for this skill: /x/skills/reading-perl\n") ) ),
        qr/reading-perl/, 'but not the copy in the reminder after a compaction, which can be cut short'
    );

    like( edit( "$root/README.md", transcript() ),                            qr/information-security/,  'an edit to a file in any language waits for information-security' );
    like( edit( "$root/README.md", transcript( skill( q{p0}, $PROSE[0] ) ) ), qr/situational-awareness/, q{and for situational-awareness, which is the other half of the prose gate} );
    unlike( edit( "$root/README.md", transcript() ), qr/reading-perl/, 'but not for reading-perl' );
    is( edit( "$root/README.md", transcript( prose() ) ), undef, 'and is allowed once it is loaded' );

    write_file( $root, 'bin/tool', "#!/usr/bin/env perl\n1;\n" );
    like( edit( "$root/bin/tool", transcript() ), qr/reading-perl/, 'a script is Perl by its shebang' );
    like(
        refused( tool_name => 'Write', tool_input => { file_path => "$root/bin/new", content => "#!/usr/bin/perl\n" }, transcript_path => transcript() ),
        qr/reading-perl/, 'and so is a new file, by the shebang it is written with'
    );
};

subtest 'a Bash command that writes Perl waits for reading-perl too' => sub {
    my $root = repo( 'lib/Foo.pm' => "package Foo;\n1;\n" );
    my $none = transcript();

    like( run_bash( "sed -i s/a/b/ $root/lib/Foo.pm",                     $none ), qr/reading-perl/, 'sed -i' );
    like( run_bash( "cd $root && python3 - <<'EOF'\np='lib/Foo.pm'\nEOF", $none ), qr/reading-perl/, 'a python edit, resolved against its cd' );
    like( run_bash( "cat > $root/t/new.t <<'EOF'\nEOF",                   $none ), qr/reading-perl/, 'a redirect into a new file' );
    like( run_bash( "perl -pi -e s/a/b/ $root/lib/Foo.pm",                $none ), qr/reading-perl/, 'perl -pi' );
    like( run_bash( "perl -0777 -pi.bak -e 1 $root/lib/Foo.pm",           $none ), qr/reading-perl/, 'perl -pi.bak after another switch' );
    is( run_bash( "perl -c $root/lib/Foo.pm",      $none ), undef, 'perl -c only reads' );
    is( run_bash( "perl -Ilib $root/lib/Foo.pm",   $none ), undef, 'and so does perl -Ilib, whose i is in the argument of -I' );
    is( run_bash( "perl -Mlib=x $root/lib/Foo.pm", $none ), undef, 'and perl -Mlib, whose i is in the argument of -M' );
    is( run_bash( "cd $root && prove -l t/",       $none ), undef, 'and so does prove' );
    is( run_bash( "perltidy -b $root/lib/Foo.pm",  $none ), undef, 'perltidy changes layout, and is left alone' );

    # A > or a | inside quotes is text, and not a redirect or a pipe.
    is( run_bash( "sed -n '/^sub args/,/^}/p' $root/lib/Foo.pm | grep -n 'required\\|=> *{' | head -30", $none ), undef, 'a > inside single quotes is not a redirect' );
    is( run_bash( qq{grep -n "required\\|plugins *=>\\|x" $root/lib/Foo.pm | head -30},                  $none ), undef, 'nor one inside double quotes' );
    is( run_bash( "grep -n \\> $root/lib/Foo.pm",                                                        $none ), undef, 'nor an escaped one' );
    is( run_bash( "perldoc -T $root/lib/Foo.pm 2>/dev/null | sed -n 1,200p",                             $none ), undef, 'a redirect of stderr writes /dev/null, and no other file on the line' );
    is( run_bash( "perl -c $root/lib/Foo.pm >/dev/null 2>&1",                                            $none ), undef, 'and so do >/dev/null and 2>&1' );
    is( run_bash( "grep -n python $root/lib/Foo.pm",                                                     $none ), undef, 'a writer named as an argument writes nothing' );
    is( run_bash( "grep -n 'x; sed -i y' $root/lib/Foo.pm",                                              $none ), undef, 'and nor does one inside quotes' );
    is( run_bash( "grep -n x README.md # > $root/lib/Foo.pm",                                            $none ), undef, 'nor a > in a comment' );
    is( run_bash( qq{grep -n "x > $root/lib/Foo.pm},                                                     $none ), undef, 'nor one in quotes that do not end' );

    like( run_bash( "echo x > $root/lib/Foo.pm",                                  $none ), qr/reading-perl/, 'a real > still writes' );
    like( run_bash( "echo x >> $root/lib/Foo.pm",                                 $none ), qr/reading-perl/, 'and so does >>' );
    like( run_bash( "echo x >$root/lib/Foo.pm",                                   $none ), qr/reading-perl/, 'and a > with no blank before its file' );
    like( run_bash( "echo 'a > b' > $root/lib/Foo.pm",                            $none ), qr/reading-perl/, 'and a > after a quoted one' );
    like( run_bash( "sed -i 's/a/b/' \"$root/lib/Foo.pm\"",                       $none ), qr/reading-perl/, 'a file in quotes is still written' );
    like( run_bash( "grep -n x README.md; perl -pi -e 's/x/y/' $root/lib/Foo.pm", $none ), qr/reading-perl/, 'and so is one after a command that only reads' );
    like( run_bash( qq{python3 <<< "open('$root/lib/Foo.pm', 'w')"},              $none ), qr/reading-perl/, 'and one that a here string tells python to write' );
    like( run_bash( qq{echo "\$(sed -i s/a/b/ $root/lib/Foo.pm)"},                $none ), qr/reading-perl/, 'and one that a command substitution writes' );
    like( run_bash( "bogus-wrapper run sed -i s/a/b/ $root/lib/Foo.pm",           $none ), qr/reading-perl/, 'and one that sed -i writes after a wrapper that the hook does not know' );
    like( run_bash( "find $root/lib -exec sed -i s/a/b/ $root/lib/Foo.pm \\;",    $none ), qr/reading-perl/, 'and one that find runs a writer on' );

    my $why = run_bash( "cat $root/lib/Foo.pm > $root/t/new.t", $none );
    like( $why, qr{t/new[.]t}, 'a redirect names its file' );
    unlike( $why, qr{Foo[.]pm}, 'and not the file that the command reads' );
};

subtest 'a commit of Perl waits for the finishing skills, loaded since the last commit' => sub {
    my $root = repo( 'lib/Foo.pm' => "package Foo;\n1;\n" );
    my @all  = map { skill( "s$_", $FINISHING[$_] ) } 0 .. $#FINISHING;

    my $why = run_bash( "cd $root && git add -A && git commit -m x", transcript() );
    foreach my $skill (@FINISHING) {
        like( $why, qr/\Q$skill\E/, "refused, naming $skill" );
    }

    is( run_bash( "cd $root && git add -A && git commit -m x", transcript(@all) ), undef, 'allowed once all of them are loaded' );
    like( run_bash( "cd $root && git commit -am x", transcript( @all[ 0 .. 2 ] ) ), qr/information-security/, 'all but one is not enough' );

    # A command that commits and then echoes exits 0 whether the commit
    # happened or not, so the transcript cannot say.  HEAD can.
    my $tried = transcript( @all, bash( 'c1', "git -C $root commit -m x; echo exit=\$?" ), result('c1') );
    is( run_bash( "git -C $root commit -m x", $tried ), undef, 'a git commit in the transcript that made no commit does not count, though it exited 0' );

    {
        local @ENV{qw{GIT_AUTHOR_DATE GIT_COMMITTER_DATE}} = ( '@' . ( time + 3600 ) . ' +0000' ) x 2;    ## no critic (PreferredModules) -- git takes a date in whole seconds
        git( $root, 'add', '-A' );
        git( $root, qw{commit -q -m later} );
    }
    write_file( $root, 'lib/Foo.pm', "package Foo;\n2;\n" );
    like( run_bash( "git -C $root commit -am x", $tried ), qr/data-perl/, 'a commit at HEAD after they were loaded means loading them again' );
};

subtest 'a load that the hook recorded counts before the transcript shows it' => sub {
    my $root   = repo( 'lib/Foo.pm' => "package Foo;\n1;\n" );
    my $record = sub {
        my ( $session, @skills ) = @_;
        foreach my $skill (@skills) {
            PerlSlop::SkillGates::decide( { hook_event_name => 'PostToolUse', tool_name => 'Skill', tool_input => { skill => $skill }, session_id => $session } );
        }
        return;
    };
    my $commit = sub { my ( $session, $transcript ) = @_; return run_bash( "cd $root && git commit -am x", $transcript // transcript(), session_id => $session ) };

    $record->( 'sess-a', @FINISHING, @READING );
    is( $commit->('sess-a'), undef, 'a commit is allowed on the record alone, with nothing in the transcript' );
    like( $commit->('sess-b'), qr/data-perl/, 'but only in the session that loaded them' );
    is( edit( "$root/lib/Foo.pm", transcript(), session_id => 'sess-a' ), undef, 'and an edit counts it too' );

    PerlSlop::SkillGates::decide( { hook_event_name => 'SessionStart', source => 'resume', session_id => 'sess-a' } );
    is( $commit->('sess-a'), undef, 'a session that resumes keeps its loads' );
    PerlSlop::SkillGates::decide( { hook_event_name => 'SessionStart', source => 'compact', session_id => 'sess-a' } );
    like( $commit->('sess-a'), qr/data-perl/, 'and a compaction forgets them' );

    $record->( 'sess-c', @FINISHING );
    like( $commit->( 'sess-c', transcript( compacted() ) ), qr/data-perl/, 'a record from before a compaction in the transcript does not count' );

    $record->( '../escape', @FINISHING );
    my @written = glob("$ENV{CLAUDE_PLUGIN_DATA}/*");
    ok( !grep( { index( $_, 'escape' ) >= 0 } @written ), 'a session ID that is not a plain name writes nothing' );
};

subtest 'what a commit is judged by' => sub {
    my $docs = repo( 'docs/x.md' => "words\n" );
    my $why  = run_bash( "cd $docs && git commit -am x", transcript() );
    like( $why, qr/information-security/, 'a commit with no Perl among the changes waits for information-security, for its message' );
    unlike( $why, qr/data-perl/, 'but not for the Perl skills' );
    is( run_bash( "cd $docs && git commit -am x", transcript( prose() ) ), undef, 'and is allowed once it is loaded' );

    my $clean = repo();
    like( run_bash( "cd $clean && git commit --allow-empty -m x", transcript() ), qr/information-security/, 'and so does one with no changes at all' );

    my $untracked = repo( 'lib/New.pm' => "package New;\n1;\n" );
    like( run_bash( "cd $untracked && git add lib/New.pm && git commit -m x", transcript() ), qr/data-perl/, 'a Perl file not added yet counts' );

    is( run_bash( "cd $untracked && git log --grep commit",       transcript() ), undef, 'git log that mentions commit is not a commit' );
    is( run_bash( "cd $untracked && git commit-tree HEAD^{tree}", transcript() ), undef, 'nor is commit-tree' );

    my $heredoc = "cat > /dev/null <<'EOF'\ncd $untracked && git commit -am x\nEOF\n";
    is( run_bash( $heredoc,                                     transcript() ), undef, 'nor a git commit in the body of a heredoc' );
    is( run_bash( "cat <<EOF\ngit commit -m x\nEOF\necho done", transcript() ), undef, 'nor one before a command that follows the heredoc' );
    like( run_bash( "cat <<EOF\nwords\nEOF\ncd $untracked && git commit -m x", transcript() ), qr/data-perl/, 'but a commit after the heredoc ends is' );
    like( run_bash( "cd $untracked && git commit -F - <<'EOF'\nmessage\nEOF",  transcript() ), qr/data-perl/, 'and so is a commit that reads its message from a heredoc' );

    # A newline starts a command as much as a semicolon does.  While it did
    # not, every gate read the first line and stopped there, so each of these
    # was allowed -- with or without a heredoc in front of it.
    like( run_bash( "cd $untracked\ngit commit -m x",       transcript() ), qr/data-perl/, 'a commit on the second line is a commit' );
    like( run_bash( "echo hi\ncd $untracked && git commit", transcript() ), qr/data-perl/, 'and so is one after any other command' );

    # And the directory it is judged against is the one it names, wherever the
    # cd is.  Only a cd at the start of the whole command used to count, so a
    # commit after a heredoc was judged against the wrong repository.
    like( run_bash( "cat <<EOF\nwords\nEOF\ncd $untracked\ngit commit -m x", transcript() ), qr/data-perl/, 'a cd after a heredoc still says which repository' );

    # A ; or a << inside quotes is text, and does not start a command or a heredoc.
    is( run_bash( "cd $untracked && grep -n 'x; git commit' README.md", transcript() ), undef, 'a git commit inside quotes is not a commit' );
    like( run_bash( "grep -c '<<EOF' README.md\ncd $untracked && git commit -m x", transcript() ), qr/data-perl/, 'and a << inside quotes does not start a heredoc' );
    like( run_bash( qq{cd "$untracked" && git commit -m x},                        transcript() ), qr/data-perl/, 'a cd to a quoted directory says which repository' );
};

subtest 'a post to an issue or a pull request waits for information-security' => sub {
    my $none   = transcript( skill( 's1', $PULL ), skill( 'h1', $HISTORY ) );
    my $loaded = transcript( skill( 's1', $PULL ), skill( 'h1', $HISTORY ), prose() );

    foreach my $command ( 'gh pr create --title x --body y -a @me', 'gh issue comment 12 --body y', 'cd /x && gh pr review 3 --comment -b y', 'gh api repos/o/r/issues/1/comments -f body=y', 'glab mr note 4 -m y' ) {
        like( run_bash( $command, $none ), qr/information-security/, "refused: $command" );
        is( run_bash( $command, $loaded ), undef, "allowed once it is loaded: $command" );
    }
    is( run_bash( 'gh pr view 3',                   $none ), undef, 'gh that only reads is allowed' );
    is( run_bash( 'gh api repos/o/r/issues/1',      $none ), undef, 'and so is gh api that only reads' );
    is( run_bash( "cat <<EOF\ngh pr create\nEOF\n", $none ), undef, 'and gh in the body of a heredoc' );
    like( run_bash( "echo hi\ngh pr create --title x --body y",              $none ), qr/information-security/, 'a post on the second line is a post' );
    like( run_bash( qq{gh pr create --body "\$(cat <<'EOF'\nwords\nEOF\n)"}, $none ), qr/information-security/, 'a body from a heredoc is still a post' );

    my $mcp = sub { my ( $tool, $transcript ) = @_; return refused( tool_name => $tool, tool_input => {}, transcript_path => $transcript ) };
    like( $mcp->( 'mcp__github__add_issue_comment',   $none ), qr/information-security/, 'an MCP tool that comments on an issue' );
    like( $mcp->( 'mcp__github__create_pull_request', $none ), qr/information-security/, 'an MCP tool that opens a pull request' );
    is( $mcp->( 'mcp__github__create_pull_request', $loaded ), undef, 'allowed once it is loaded' );
    is( $mcp->( 'mcp__github__get_issue',           $none ),   undef, 'an MCP tool that only reads is allowed' );
    is( $mcp->( 'mcp__github__list_issue_comments', $none ),   undef, 'and so is one that lists comments' );
};

subtest 'a pull request waits for pull-requests' => sub {
    my $prose = transcript( prose(), skill( 'h1', $HISTORY ) );
    my $both  = transcript( prose(), skill( 's2', $PULL ), skill( 'h1', $HISTORY ) );

    foreach my $command ( 'gh pr create --title x -a @me', 'gh pr create -R o/r --title x -a @me', 'gh pr create --head me:fix --title x -a @me', "cd /x && gh pr create --body \"\$(cat <<'EOF'\nCloses #1\nEOF\n)\" -a \@me" ) {
        like( run_bash( $command, $prose ), qr/pull-requests/, "refused: $command" );
        allowed_but_expansions( $command, $both, "allowed once it is loaded: $command" );
    }
    is( run_bash( 'gh pr view -R o/r 3',                   $prose ), undef, 'gh pr that does not create is allowed' );
    is( run_bash( "cat <<EOF\ngh pr create -R o/r\nEOF\n", $prose ), undef, 'and so is gh pr create in the body of a heredoc' );
};

subtest 'a pull request is assigned to the account that opens it' => sub {
    my $ready = transcript( prose(), skill( 's2', $PULL ), skill( 'h1', $HISTORY ) );

    foreach my $command ( 'gh pr create --title x', 'gh pr create --title "x -a y"', 'gh pr create --title x && echo --assignee @me', "gh pr create --body \"\$(cat <<'EOF'\n-a \@me\nEOF\n)\"" ) {
        like( run_bash( $command, $ready ), qr/--assignee[ ]\@me/, "refused: $command" );
    }
    foreach my $command ( 'gh pr create --assignee @me --title x', 'gh pr create --assignee=@me', 'gh pr create -a @me', 'gh pr create -a@me', 'gh pr create --title "a; b" -a @me', "gh pr create --body \"\$(cat <<'EOF'\nwords\nEOF\n)\" --assignee \@me" ) {
        allowed_but_expansions( $command, $ready, "allowed: $command" );
    }
    is( run_bash( 'gh pr edit 3 --title x',         $ready ), undef, 'gh pr that does not create is allowed' );
    is( run_bash( "cat <<EOF\ngh pr create\nEOF\n", $ready ), undef, 'and so is gh pr create in the body of a heredoc' );
};

subtest 'a pull request is assigned to the account that PERL_SLOP_ASSIGNEE names' => sub {
    my $ready = transcript( prose(), skill( 's2', $PULL ), skill( 'h1', $HISTORY ) );
    local $ENV{PERL_SLOP_ASSIGNEE} = 'reviewer';

    foreach my $command ( 'gh pr create --title x', 'gh pr create -a @me', 'gh pr create --assignee someone-else', 'gh pr create --title "reviewer"', 'gh pr create --title "x -a reviewer"' ) {
        like( run_bash( $command, $ready ), qr/--assignee[ ]reviewer/, "refused: $command" );
    }
    foreach my $command ( 'gh pr create --assignee reviewer', 'gh pr create -a Reviewer', 'gh pr create -areviewer', 'gh pr create --assignee=someone-else,reviewer', 'gh pr create --assignee "reviewer" --title "a b"', "gh pr create -a 'reviewer'" ) {
        is( run_bash( $command, $ready ), undef, "allowed: $command" );
    }
};

subtest 'a command that signals a process waits for killing-processes' => sub {
    my $none   = transcript();
    my $loaded = transcript( skill( 's1', 'perl-slop:killing-processes' ) );

    foreach my $command ( 'kill -HUP 1234', "pkill -f 'tail -f /bogus'", 'killall bogusd', 'pgrep -f -n bogus', 'cd /bogus && kill $(cat pid)', 'kill -9 $(pgrep bogus)', 'pgrep bogus | xargs -r kill', 'sudo kill 1234', "echo hi\nkill 1234" ) {
        like( run_bash( $command, $none ), qr/killing-processes/, "refused: $command" );
        allowed_but_expansions( $command, $loaded, "allowed once it is loaded: $command" );
    }
    is( run_bash( 'ps -o pid,args -p 1234',      $none ), undef, 'ps is allowed' );
    is( run_bash( 'git log --grep=kill',         $none ), undef, 'and so is kill as a word inside another command' );
    is( run_bash( 'systemctl kill-mode',         $none ), undef, 'and kill as part of a longer word' );
    is( run_bash( "cat <<EOF\nkill 1234\nEOF\n", $none ), undef, 'and kill in the body of a heredoc' );
    is( run_bash( q{grep -n "a|kill" x.txt},     $none ), undef, 'and kill after a | inside quotes' );
    like( run_bash( "echo ')' && kill 1",                        $none ),                 qr/killing-processes/, 'but not a kill after a quoted bracket' );
    like( run_bash( 'gh pr create --title x --body y && kill 1', transcript( prose() ) ), qr/killing-processes/, 'a post that also kills waits for both' );
};

subtest 'a command that shapes the history of a branch waits for keeping-history-linear' => sub {
    my $none   = transcript();
    my $loaded = transcript( skill( 's1', $HISTORY ), prose() );

    foreach my $command (
        'git rebase origin/master',
        'git rebase -i origin/master',
        'git merge bogus-branch',
        'git pull',
        'git cherry-pick 1a2b3c4',
        'git revert 1a2b3c4',
        'git push --force-with-lease=bogus:1a2b3c4 origin bogus',
        'git push --force origin bogus',
        'git push -uf origin bogus',
        'git push origin +bogus',
        'git -C /bogus rebase origin/master',
        'git -c core.editor=true rebase --continue',
        'cd /bogus && git pull --rebase',
        "echo hi\ngit merge bogus",
        'gh pr merge 12 --rebase',
    ) {
        like( run_bash( $command, $none ), qr/keeping-history-linear/, "refused: $command" );
        allowed_but_expansions( $command, $loaded, "allowed once it is loaded: $command" );
    }
    foreach my $command ( 'git push origin bogus', 'git push -u origin bogus', 'git fetch origin', 'git log --merges', 'git merge-base HEAD origin/master', 'git rebase-bogus', 'git commit-tree HEAD^{tree}', q{git log --grep='git rebase'}, "cat <<EOF\ngit rebase x\nEOF\n", 'gh pr view 12' ) {
        is( run_bash( $command, $none ), undef, "allowed: $command" );
    }
    like( run_bash( 'gh pr create --title x --body y --assignee @me', transcript( prose(), skill( 's1', 'perl-slop:pull-requests' ) ) ), qr/keeping-history-linear/, 'a pull request waits for it too' );
};

subtest 'a command that copies a tree waits for copying-files' => sub {
    my $none   = transcript();
    my $loaded = transcript( skill( 's1', 'perl-slop:copying-files' ) );

    foreach my $command (
        'rsync -a --exclude .git src/ dst/', 'cp -r src dst',           'cp -R src dst',              'cp -a src dst',               'cp -pr src dst',                   'cp --recursive src dst', 'cp -t dst -r src',
        'tar -xzf x.tar.gz',                 'tar xzf x.tar',           'tar -C dst -xf x.tar',       'tar --extract -f x.tar',      'tar -cf - src | tar -xf - -C dst', 'scp -r host:src dst',    'scp -P 22 -r host:src dst',
        'dd if=x.img of=y.img',              'sudo rsync -a src/ dst/', 'cd /bogus && cp -a src dst', "echo hi\nrsync -a src/ dst/", 'find . -name x | xargs -r cp -r -t dst',
    ) {
        like( run_bash( $command, $none ), qr/copying-files/, "refused: $command" );
        is( run_bash( $command, $loaded ), undef, "allowed once it is loaded: $command" );
    }
    is( run_bash( 'cp src/x.txt dst/',                    $none ), undef, 'a cp of one file is allowed' );
    is( run_bash( 'cp -f src/x.txt dst-a/',               $none ), undef, 'and so is one with a flag that does not copy a tree, and an a in a name' );
    is( run_bash( 'cp --parents src/x.txt dst/',          $none ), undef, 'and a long flag that holds an r' );
    is( run_bash( 'tar -czf x.tar.gz -X skip src',        $none ), undef, 'a tar that makes an archive is allowed' );
    is( run_bash( 'tar -tzf x.tar.gz',                    $none ), undef, 'and so is one that lists it' );
    is( run_bash( 'scp host:x.txt dst/',                  $none ), undef, 'and an scp of one file' );
    is( run_bash( 'git add x && which rsync',             $none ), undef, 'and rsync as an argument, and dd inside a word' );
    is( run_bash( 'ddate',                                $none ), undef, 'and a program whose name starts with dd' );
    is( run_bash( "cat <<EOF\nrsync -a src/ dst/\nEOF\n", $none ), undef, 'and rsync in the body of a heredoc' );
    unlike( run_bash( 'git commit -m "Gate rsync and cp -r"',                              $none ) // q{}, qr/copying-files/, 'and rsync in a commit message' );
    unlike( run_bash( "git commit -F - <<'EOF'\nGate a copy\n\nrsync -a src/ dst/\nEOF\n", $none ) // q{}, qr/copying-files/, 'and in a commit message from a heredoc' );
};

subtest 'a run of the perl debugger, or a breakpoint in the code, waits for debugging-perl' => sub {
    my $none   = transcript();
    my $loaded = transcript( skill( 's1', 'perl-slop:debugging-perl' ) );

    foreach my $command ( 'perl -d bin/x --dryrun a.test', 'perl -Ilib -d t/x.t', 'perl -wd bin/x', 'perl -de 0', "printf 'c\\n' | timeout 60 perl -d bin/x", 'setsid perl -d bin/x', '/opt/perl5/bin/perl5.44.0 -d bin/x', "PERLDB_OPTS='NonStop=1' perl bin/x", 'cd /bogus && perl -d x.pl' ) {
        like( run_bash( $command, $none ), qr/debugging-perl/, "refused: $command" );
        is( run_bash( $command, $loaded ), undef, "allowed once it is loaded: $command" );
    }
    is( run_bash( 'perl -d:NYTProf bin/x',       $none ), undef, 'a profiler is not the debugger' );
    is( run_bash( 'perl -Mdata -e 1',            $none ), undef, 'nor a d inside the argument of another switch' );
    is( run_bash( 'perltidy -d x.pl',            $none ), undef, 'nor a program whose name starts with perl' );
    is( run_bash( "cat <<EOF\nperl -d x\nEOF\n", $none ), undef, 'nor the debugger in the body of a heredoc' );
    is( run_bash( 'perldoc perldebug',           $none ), undef, 'and reading about it is allowed' );

    my $reading = transcript( map { skill( "s$_", $READING[$_] ) } 0 .. $#READING );
    my $add     = sub {
        my ( $t, %input ) = @_;
        return refused( tool_name => 'Edit', tool_input => { file_path => '/bogus/x.pm', old_string => 'a', new_string => "\$DB::single = 1;\na", %input }, transcript_path => $t );
    };
    like( $add->($reading), qr/debugging-perl/, 'an edit that adds $DB::single is refused' );
    is( $add->( transcript( map { skill( "s$_", $_ ) } @READING, 'perl-slop:debugging-perl' ) ), undef, 'and allowed once it is loaded' );
    is( $add->( $reading, new_string => 'b' ),                                                   undef, 'an edit without it is not refused' );
    like(
        refused( tool_name => 'MultiEdit', tool_input => { file_path => '/bogus/x.pm', edits => [ { old_string => 'a', new_string => 'b' }, { old_string => 'c', new_string => '$DB::single=1' } ] }, transcript_path => $reading ) // q{},
        qr/debugging-perl/, 'and so is one edit of several that adds it'
    );
};

subtest 'a turn that reads on and on with no edit gets a reminder of debugging-perl, once' => sub {
    my $root  = repo( 'dist.ini' => "name = X\n" );
    my @reads = map { bash( "b$_", 'grep -n x lib/X.pm' ) } 1 .. 9;
    my $post  = sub {
        my ( $t, %more ) = @_;
        my $out = PerlSlop::SkillGates::decide( { hook_event_name => 'PostToolUse', tool_name => 'Bash', tool_input => { command => 'grep x' }, cwd => $root, transcript_path => $t, session_id => 'nudge-a', %more } );
        return $out && specific( $out, 'additionalContext' );
    };

    ok( !$post->( transcript( said('why?'), @reads ) ), 'nine reads are not enough' );
    my $ten = transcript( said('why?'), @reads, tool_use( 'r10', 'Read', { file_path => '/bogus/x.pm' } ) );
    like( $post->($ten), qr/read[ ]the[ ]code[ ]10[ ]times.*debugging-perl/, 'ten are' );
    ok( !$post->($ten), 'and it says so once for a prompt' );

    my %b = ( session_id => 'nudge-b' );
    ok( !$post->( transcript( said('why?'), @reads, tool_use( 'e1', 'Edit', { file_path => '/bogus/x.pm' } ), bash( 'b10', 'cat lib/X.pm' ) ), %b ), 'an edit starts the count again' );
    ok( !$post->( transcript( said('why?'), map { bash( "m$_", 'make test' ) } 1 .. 12 ), %b ),                                                      'a command that is not a read does not count' );
    ok( !$post->( transcript( said('why?'), @reads, @reads ), %b, tool_name => 'Edit' ),                                                             'nothing is said after a tool that is not a read' );
    ok( !$post->( transcript( skill( 's1', 'perl-slop:debugging-perl' ), said('why?'), @reads, @reads ), %b ),                                       'nor when the skill is loaded' );

    my $other = tempdir( CLEANUP => 1 );
    git( $other, 'init', '-q' );
    ok( !$post->( transcript( said('why?'), @reads, @reads ), %b, cwd => $other ), 'nor outside a Perl project' );

    ok( !$post->( transcript( said('first'), @reads, @reads, said('second'), @reads ), session_id => 'nudge-c' ), 'the count is of the reads since the last prompt' );
    like( $post->( transcript( said('first'), @reads, said('second'), @reads, @reads ), session_id => 'nudge-c' ), qr/debugging-perl/, 'and a new prompt can be reminded again' );
};

subtest 'a repository can ask for more skills in .perl-slop.json' => sub {
    my $config = $JSON->encode(
        {
            before_edit   => { 'lib/Recipe/**' => ['writing-recipes'] },
            before_commit => { 'templates/**'  => ['provisioning-recipes'] },
        }
    );
    my $root = repo( '.perl-slop.json' => $config, 'lib/Recipe/Foo.pm' => "package Foo;\n1;\n", 'lib/Other.pm' => "package Other;\n1;\n" );
    git( $root, 'add', '-A' );
    git( $root, qw{commit -q -m config} );

    my $reading = transcript( reading() );
    like( edit( "$root/lib/Recipe/Foo.pm", $reading ), qr/writing-recipes/, 'a path the config names needs its skill' );
    is( edit( "$root/lib/Other.pm", $reading ), undef, 'a path it does not name does not' );

    write_file( $root, 'templates/x.tt', "[% x %]\n" );
    like( run_bash( "cd $root && git commit -am x", transcript() ), qr/provisioning-recipes/, 'a template change asks for what the config says, Perl or not' );
    is( run_bash( "cd $root && git commit -am x", transcript( skill( 's2', 'provisioning-recipes' ), prose() ) ), undef, 'and passes once it is loaded' );
};

# A session that starts in another repository has no Skill tool entry for the
# skills of this one, and only the user can add the repository with /add-dir.
subtest 'a refusal for a skill that the repository keeps asks the user for /add-dir' => sub {
    my $config = $JSON->encode(
        {
            before_edit   => { 'lib/Recipe/**' => ['writing-recipes'] },
            before_commit => { 'templates/**'  => [ 'provisioning-recipes', 'not-kept-here' ] },
        }
    );
    my $root = repo(
        '.perl-slop.json'                              => $config,
        'lib/Recipe/Foo.pm'                            => "package Foo;\n1;\n",
        '.claude/skills/writing-recipes/SKILL.md'      => "writing\n",
        '.claude/skills/provisioning-recipes/SKILL.md' => "provisioning\n",
    );
    git( $root, 'add', '-A' );
    git( $root, qw{commit -q -m config} );

    my $why     = edit( "$root/lib/Recipe/Foo.pm", transcript( reading() ) );
    my $add_dir = "does not know writing-recipes, ask the user to run /add-dir $root";
    like( $why, qr{\Q$add_dir\E}, 'an edit names the command for the repository' );

    my $read = tool_use( 'rd', 'Read', { file_path => "$root/.claude/skills/writing-recipes/SKILL.md" } );
    like( edit( "$root/lib/Recipe/Foo.pm", transcript( reading(), $read ) ), qr/writing-recipes/, 'and a Read of the file is not a load' );

    write_file( $root, 'templates/x.tt', "[% x %]\n" );
    my $commit = run_bash( "cd $root && git commit -am x", transcript( prose() ) );
    like( $commit, qr{does[ ]not[ ]know[ ]provisioning-recipes,[ ]ask}, 'a commit names it too' );
    unlike( $commit, qr/know[^.]*not-kept-here/, 'but not for a skill that the repository does not keep' );
};

# A gate on the skill of a plugin that the session lacks refuses every edit it
# covers, and only the user can install the plugin.
subtest 'a refusal for a skill of another plugin asks the user to install it' => sub {
    my $config = $JSON->encode( { before_edit => { '**.md' => [ 'simple-english:simple-english', 'perl-slop:reading-perl' ] } } );
    my $root   = repo( '.perl-slop.json' => $config, 'README.md' => "x\n" );
    git( $root, 'add', '-A' );
    git( $root, qw{commit -q -m config} );

    my $why   = edit( "$root/README.md", transcript() );
    my $lacks = 'does not know simple-english:simple-english, the plugin simple-english is not enabled';
    my $ask   = 'ask the user to install and enable it.';
    like( $why, qr{\Q$lacks\E},                                       'an edit names the plugin that the session lacks' );
    like( $why, qr{\Q$ask\E[ ]+Do[ ]not[ ]change[ ]the[ ]repository}, 'and tells the model to ask, not to get around the gate' );
    unlike( $why, qr{plugin[ ]perl-slop[ ]is[ ]not}, 'but not for a skill of this plugin, which is enabled when the hook runs' );

    write_file( $root, 'README.md', "y\n" );
    my $config_commit = $JSON->encode( { before_commit => { '**.md' => ['simple-english:simple-english'] } } );
    write_file( $root, '.perl-slop.json', $config_commit );
    git( $root, qw{commit -q -am}, 'commit gate' );
    write_file( $root, 'README.md', "z\n" );
    like( run_bash( "cd $root && git commit -am x", transcript( prose() ) ), qr{the[ ]plugin[ ]simple-english[ ]is[ ]not[ ]enabled}, 'a commit names it too' );
};

subtest 'a prompt gets reminders of information-security, and of profiling-perl when it is about speed' => sub {
    my $root = repo( 'dist.ini' => "name = X\n" );
    my $ask  = sub {
        my ( $prompt, $transcript ) = @_;
        my $out = PerlSlop::SkillGates::decide( { hook_event_name => 'UserPromptSubmit', prompt => $prompt, cwd => $root, transcript_path => $transcript } );
        return $out && specific( $out, 'additionalContext' );
    };

    my $prose = transcript( prose() );
    like( $ask->( 'rename this sub', transcript() ), qr/information-security/, 'information-security for any prompt' );
    ok( !$ask->( 'rename this sub', $prose ), 'until it is loaded' );

    like( $ask->( 'why is this so slow?', $prose ), qr/profiling-perl/, 'profiling-perl for a slow thing' );
    ok( !$ask->( 'why is this so slow?', transcript( prose(), skill( 's1', 'perl-slop:profiling-perl' ) ) ), 'not when the skill is loaded' );
    my $both = $ask->( 'why is this so slow?', transcript() );
    like( $both, qr/information-security.*profiling-perl/s, 'and both at once when neither is loaded' );

    foreach my $prompt ( 'is this fixed upstream?', 'ought we make a PR on lexicon?', 'send a pull request to their repo' ) {
        like( $ask->( $prompt, $prose ), qr/pull-requests/, "pull-requests for: $prompt" );
    }
    ok( !$ask->( 'is this fixed upstream?',     transcript( prose(), skill( 's1', 'perl-slop:pull-requests' ) ) ), 'not when the skill is loaded' );
    ok( !$ask->( 'open each PR against master', $prose ),                                                          'nor for a pull request in this repository' );

    foreach my $prompt ( 'Run it thru the perl debugger', 'It did indeed build it, the bug is real', 'that should have refused the domain', 'how did it get past the check?', "I'm stumped" ) {
        like( $ask->( $prompt, $prose ), qr/debugging-perl/, "debugging-perl for: $prompt" );
    }
    ok( !$ask->( 'Run it thru the perl debugger', transcript( prose(), skill( 's1', 'perl-slop:debugging-perl' ) ) ), 'not when the skill is loaded' );
    ok( !$ask->( 'rename the sub that builds it', $prose ),                                                           'nor for a prompt about something else' );
    ok( !$ask->( 'make a PR to main',             $prose ),                                                           'nor for one to the main branch' );
};

# The exit status of the keep-output at $tool, on a command that exits 7, with
# its output out of the way of the TAP.
sub keep_output_runs {
    my ($tool) = @_;
    local $ENV{TMPDIR} = tempdir( CLEANUP => 1 );
    `$tool --lines 0 -- $^X -e 'exit 7' >/dev/null`;    ## no critic (ProhibitShellDispatch) -- run it as a refusal tells the model to
    return $? >> 8;
}

subtest 'every session is told the rule of expansion_gate at its start' => sub {
    foreach my $source (qw{startup resume clear compact}) {
        my $out = PerlSlop::SkillGates::decide( { hook_event_name => 'SessionStart', source => $source, session_id => 'sess-rule' } ) // {};
        is( $out->{hookSpecificOutput}{hookEventName},     'SessionStart',                        "$source: the output is for SessionStart" );
        is( $out->{hookSpecificOutput}{additionalContext}, PerlSlop::SkillGates::session_rules(), "$source: and gives the rules as context" );
    }

    # The rule and the gate must agree, or the session is told one thing and
    # refused for another.  Its example of harm is a command that the gate
    # refuses, and each command that it calls allowed is one that the gate allows.
    my ($paragraph) = $PerlSlop::SkillGates::SHELL_RULE =~ m/^(A[ ]`\$`[ ]in[ ]single[ ]quotes.*)\z/ms;
    my @allowed = grep { index( $_, q{'} ) >= 0 || index( $_, q{=} ) >= 0 } ( $paragraph // q{} ) =~ m/`([^`]+)`/g;
    is( scalar @allowed, 2, 'the rule names two commands that are allowed' ) or diag $paragraph;
    foreach my $command (@allowed) {
        is_deeply( [ PerlSlop::SkillGates::command_expansions($command) ], [], "and the gate allows $command" );
    }

    my ($harm) = $PerlSlop::SkillGates::SHELL_RULE =~ m/For[ ]example,[ ]`([^`]+)`/;
    ok( defined $harm && PerlSlop::SkillGates::command_expansions($harm), 'and it refuses the example of harm' ) or diag $harm;

    # The rule for waiting gives a command to copy.  It must name a program
    # that is there, and the gates must allow it once the placeholder is filled.
    my $rules     = PerlSlop::SkillGates::session_rules();
    my ($example) = $rules              =~ m/^[ ]{4}(\S*keep-output[ ]\N*)$/m;
    my ($tool)    = ( $example // q{} ) =~ m/\A(\S+)/;
    is( keep_output_runs( $tool // '/bogus' ), 7, 'the rule for waiting names keep-output by a path that runs' ) or diag $rules;
    ( my $filled = $example // q{} ) =~ s{<scratch[ ]dir>}{/bogus};
    is( run_bash( $filled, transcript() ), undef, "and the hook allows its example: $filled" );
};

subtest 'a wait through tail or head, or a tail -f, is refused' => sub {
    my $none = transcript();
    foreach my $command (
        'prove -lr t | tail -20',   'make 2>&1 | tail',               'prove |& head -5',             'prove | tee t.log | tail', 'env make | tail',    '(make) | tail',
        'xargs prove | tail',       'cd /bogus && make | tail -n 40', "echo start\ndzil test | tail", 'tail -f t.log',            'tail -n 5 -F t.log', 'tail -fn20 t.log',
        'tail --follow=name t.log', 'sudo tail -f /bogus/log',
    ) {
        like( run_bash( $command, $none ), qr/keep-output/, "refused: $command" );
    }
    foreach my $command (
        'git log --oneline | head', 'ls | tail',     'sort f | uniq -c | head', 'grep x f | head', 'tail -n 50 t.log', 'head -3 f', 'timeout 60 tail -f t.log',
        'tail -f --pid=7 t.log',    'tail -n20 x-f', 'echo "make | tail"',      "cat <<'EOF'\nmake | tail\nEOF", 'make; ls | tail',
    ) {
        is( run_bash( $command, $none ), undef, "allowed: $command" );
    }

    my $why = run_bash( 'prove | tail', $none );
    like( $why, qr/exits[ ]with[ ]the[ ]status[ ]of[ ]tail/, 'the refusal says what a pipe into tail loses' );
    my ($tool) = $why =~ m/instead:[ ](\S+)/;
    is( keep_output_runs( $tool // '/bogus' ), 7, 'and names keep-output by a path that runs' ) or diag $why;
    like( run_bash( 'tail -f t.log', $none ), qr/never[ ]exits/, 'a refusal of tail -f says that it never ends' );
};

subtest 'a Bash command that expands a variable, substitutes a command or loops is refused' => sub {
    my %refused = (
        'echo $HOME'                                   => ['$HOME'],
        'rm -rf "$dir/"'                               => ['$dir'],
        'echo ${PIPESTATUS[0]}'                        => ['${...}'],
        'git commit -m x; echo exit=$?'                => ['$?'],
        'echo $1 "$@"'                                 => [ '$1', '$@' ],
        'echo $A $A $B'                                => [ '$A', '$B' ],
        'echo a#$HOME'                                 => ['$HOME'],
        'gh pr view 7 --repo $(gh repo view)'          => ['$(...)'],
        'echo "in $(pwd) now"'                         => ['$(...)'],
        'echo `date`'                                  => ['`...`'],
        'echo $((1 + 2))'                              => ['$((...))'],
        'for f in a b; do echo f; done'                => ['a for loop'],
        'ls | while read f; do :; done'                => ['a while loop'],
        "ls &&\nuntil false; do :; done"               => ['an until loop'],
        'if true; then while :; do :; done; fi'        => ['a while loop'],
        "cat <<EOF\nhome is \$HOME, not \\\$PATH\nEOF" => ['$HOME'],
        "cat <<-EOF\n\tnow `date`\n\tEOF\necho ok"     => ['`...`'],
        "cat <<'EOF'\nx \$X\nEOF\necho \$HOME"         => ['$HOME'],
        q{bash -c 'echo $HOME'}                        => ['$HOME'],
        q{sh -xc 'for f in a; do :; done'}             => ['a for loop'],
        q{sudo bash -c 'echo $(id)'}                   => ['$(...)'],
        q{eval 'rm -rf $dir'}                          => ['$dir'],
    );
    foreach my $command ( sort keys %refused ) {
        is_deeply( [ PerlSlop::SkillGates::command_expansions($command) ], $refused{$command}, "finds what it expands: $command" );
    }

    my @allowed = (
        q{awk '{print $2}' f},
        q{perl -e 'my $x = `true`'},
        q{grep -E 'a$' f},
        q{grep -E "^ok$" f},
        q{echo "costs \$5 and \`x\`"},
        q{echo \$HOME},
        q{echo $},
        q{git log --grep for},
        q{echo while you wait},
        q{echo 'for $x'; echo done},
        q{ls # for $HOME},
        q{diff <(sort a) <(sort b)},
        q{FOO=bar make},
        "cat <<'EOF'\n\$HOME `date`\nEOF",
        "cat <<\"EOF\"\n\$HOME\nEOF",
        "cat <<\\EOF\n\$HOME\nEOF",
    );
    foreach my $command (@allowed) {
        is_deeply( [ PerlSlop::SkillGates::command_expansions($command) ], [], "finds nothing: $command" );
        is( run_bash( $command, transcript() ), undef, "and the hook allows it: $command" );
    }

    my $why = run_bash( 'echo $HOME `date`', transcript() );
    like( $why,                                        qr/ $EXPANSION_REFUSAL \$HOME [ ] and [ ] `[.]{3}`[.] /xs, 'the refusal names each expansion' );
    like( $why,                                        qr/ Do [ ] not [ ] put [ ] shell [ ] variables /xs,        'and says what not to do' );
    like( $why,                                        qr/ write [ ] a [ ] short [ ] script /xs,                  'and how to write the command without them' );
    like( run_bash( 'kill $(cat pid)', transcript() ), qr/ killing-processes /xs,                                 'a command that another gate refuses gets that refusal first' );
};

subtest 'shell_commands reads a command as bash does' => sub {

    # Each command as its words, the files that it writes, and what it reads.
    my $read = sub {
        my ($command) = @_;
        return [
            map {
                [ [ map { $_->{text} } @{ $_->{words} } ], @{$_}{qw{writes input}} ]
            } PerlSlop::SkillGates::shell_commands($command)
        ];
    };

    is_deeply( $read->(q{a 'b > c' "d; e" f\ g}),                 [ [ [ 'a', 'b > c', 'd; e', 'f g' ], [], [] ] ],                                                                             'quotes and escapes join a word, and are not syntax' );
    is_deeply( $read->(q{a "x\"y\$z" "\q"}),                      [ [ [ 'a', 'x"y$z', '\q' ], [], [] ] ],                                                                                      'and an escape inside double quotes takes only a quote, a $, a backquote or a backslash' );
    is_deeply( $read->("a \\\nb"),                                [ [ [qw{a b}], [], [] ] ],                                                                                                   'a line continuation joins two lines into one command' );
    is_deeply( $read->('a 2>/dev/null >>f 2>&1 >&g <in'),         [ [ ['a'], [qw{/dev/null f g}], [] ] ],                                                                                      'a redirection writes its file, and 2>&1 writes none' );
    is_deeply( $read->('a | b && (c; d) || x `e`'),               [ [ ['a'], [], [] ], [ ['b'], [], [] ], [ ['c'], [], [] ], [ ['d'], [], [] ], [ ['e'], [], [] ], [ [ 'x', q{} ], [], [] ] ], 'pipes, lists, brackets and backquotes each start a command' );
    is_deeply( $read->('a "x$(b "c)")y" z'),                      [ [ [ 'b', 'c)' ], [], [] ], [ [qw{a xy z}], [], [] ] ],                                                                     'a substitution inside quotes is a command, and adds nothing to its word' );
    is_deeply( $read->("a <<E; b <<-'F'\none\nE\n\ttwo\n\tF\nc"), [ [ ['a'], [], ["one\n"] ], [ ['b'], [], ["\ttwo\n"] ], [ ['c'], [], [] ] ],                                                 'each heredoc body goes to the command that reads it' );
    is_deeply( $read->("a <<E\nnever ends"),                      [ [ ['a'], [], ['never ends'] ] ],                                                                                           'and a body with no terminator runs to the end' );
    is_deeply( $read->("echo \$((1<<2))\nb"),                     [ [ [ 'echo', q{} ], [], [] ], [ ['b'], [], [] ] ],                                                                          'a << before a number is a shift, and starts no heredoc' );
    is_deeply( $read->("a # b > c\nd"),                           [ [ ['a'], [], [] ], [ ['d'], [], [] ] ],                                                                                    'a # at the start of a word starts a comment to the end of the line' );
    is_deeply( $read->('a "$(b'),                                 [ [ ['b'], [], [] ], [ [ 'a', q{} ], [], [] ] ],                                                                             'the end of the text closes what is still open' );
    is_deeply(
        [ map { $_->{expansions} } PerlSlop::SkillGates::shell_commands(q{a "$(b $X)" $Y 'c $Z' <(d)}) ],
        [ ['$X'], [], [ '$(...)', '$Y' ] ],
        'each expansion belongs to the command that holds it, and a process substitution is a command but no expansion'
    );

    local $ENV{HOME} = '/bogus/home';
    is( PerlSlop::SkillGates::command_dir( 'cd ~/x && git status',    '/bogus' ), '/bogus/home/x', 'command_dir expands a ~ that is not quoted' );
    is( PerlSlop::SkillGates::command_dir( q{cd '~/x' && git status}, '/bogus' ), '/bogus/~/x',    'and leaves a quoted one alone' );
};

subtest 'the hook as Claude Code runs it' => sub {
    my $root = repo( 'lib/Foo.pm' => "package Foo;\n1;\n" );
    my $run  = sub {
        my ( $stdin, %env ) = @_;
        local @ENV{ keys %env } = values %env;
        my $dir = tempdir( CLEANUP => 1 );
        open( my $in, '>', "$dir/in" ) or die $!;
        print {$in} $stdin;
        close($in) or die $!;
        my $out = `$^X $FindBin::Bin/../hooks/skill-gates.pl < $dir/in`;    ## no critic (ProhibitShellDispatch) -- run the way Claude Code runs it
        return ( $? >> 8, $out );
    };

    my $input = $JSON->encode( { hook_event_name => 'PreToolUse', tool_name => 'Edit', tool_input => { file_path => "$root/lib/Foo.pm" }, transcript_path => transcript() } );
    my ( $exit, $out ) = $run->($input);
    is( $exit,                                                         0,      'exits 0' );
    is( $JSON->decode($out)->{hookSpecificOutput}{permissionDecision}, 'deny', 'and prints a deny' );

    ( $exit, $out ) = $run->( $input, PERL_SLOP_GATES => '0' );
    is( $out, q{}, 'PERL_SLOP_GATES=0 turns it off' );

    ( $exit, $out ) = $run->('not json');
    is_deeply( [ $exit, $out ], [ 0, q{} ], 'input it cannot read allows, rather than stopping work' );

    my $data = tempdir( CLEANUP => 1 );
    ( $exit, $out ) = $run->( $JSON->encode( { hook_event_name => 'PostToolUse', tool_name => 'Skill', tool_input => { skill => $PROSE[0] }, session_id => 'sess-run' } ), CLAUDE_PLUGIN_DATA => $data );
    is_deeply( [ $exit, $out ], [ 0, q{} ], 'a PostToolUse on Skill prints nothing' );
    ok( -s "$data/loads-sess-run.jsonl", 'and records the load where CLAUDE_PLUGIN_DATA says' );
};

# The check refuses the made-up name bogushost, and names the line it is on, as
# a check of a real repository refuses the names of its fleet.
subtest 'a post or a commit waits for the prose check of the repository' => sub {
    my $check = <<'SH';
#!/bin/sh
found=$(grep -n bogushost) || exit 0
echo "$found" | cut -d: -f1 | sed 's/^/line /; s/$/: a name of the fleet/'
exit 1
SH
    my $root = repo( '.perl-slop.json' => $JSON->encode( { prose_check => 'checks/prose' } ), 'checks/prose' => $check, 'body.md' => "words\nabout bogushost\n", 'clean.md' => "words\n" );
    chmod( 0755, "$root/checks/prose" ) or die $!;
    git( $root, 'add', '-A' );
    git( $root, qw{commit -q -m config} );

    my $ready = transcript( prose(), skill( 's2', $PULL ), skill( 'h1', $HISTORY ) );
    my $post  = sub { my ($command) = @_; return run_bash( $command, $ready, cwd => $root ) };

    like( $post->('gh issue comment 1 --body "it was bogushost"'), qr/line[ ]6:[ ]a[ ]name[ ]of[ ]the[ ]fleet/, 'a body that names the fleet is refused, with what the check said' );
    is( $post->(q{gh issue comment 1 --body 'it was $host'}), undef, 'and one that names nothing is allowed' );
    like( $post->("gh issue create --title x --body-file body.md"),       qr/line[ ]7:[ ]a[ ]name[ ]of[ ]the[ ]fleet/, 'the content of a --body-file is checked' );
    like( $post->("gh issue create --title x --body-file=$root/body.md"), qr/a[ ]name[ ]of[ ]the[ ]fleet/,             'and of --body-file= with a path' );
    like( $post->('gh pr create -t x -F body.md -a @me'),                 qr/a[ ]name[ ]of[ ]the[ ]fleet/,             'and of -F' );
    like( $post->('gh api repos/o/r/issues/1/comments -F body=@body.md'), qr/a[ ]name[ ]of[ ]the[ ]fleet/,             'and of a gh api field read from a file' );
    is( $post->('gh issue create --title x --body-file clean.md'), undef, 'a body file that names nothing is allowed' );
    like( $post->(qq{gh pr create -a \@me --body "\$(cat <<'EOF'\nsee bogushost\nEOF\n)"}), qr/a[ ]name[ ]of[ ]the[ ]fleet/, 'and a heredoc body is checked' );
    is( $post->('grep -F body.md x && gh issue comment 1 --body y'),                 undef, 'a file named to another program is not prose' );
    is( $post->("mkdir -p bogushost && cd bogushost && git commit -m 'fix \$host'"), undef, 'the directory of a cd is a path, not prose' );
    is( $post->("git -C $root/bogushost commit -m 'fix \$host'"),                    undef, 'and so is the directory of git -C' );
    like( $post->("printf 'see bogushost\\n' | gh issue create --title x -F -"),         qr/a[ ]name[ ]of[ ]the[ ]fleet/, 'the words of a printf that pipes the body in are prose' );
    like( $post->("cat <<'EOF' | gh issue create --title x -F -\nsee bogushost\nEOF\n"), qr/a[ ]name[ ]of[ ]the[ ]fleet/, 'and so is a heredoc that cat pipes in' );

    like( $post->("git commit -m 'fix bogushost'"), qr/a[ ]name[ ]of[ ]the[ ]fleet/, 'a commit message is checked' );
    like( $post->('git commit -F body.md'),         qr/a[ ]name[ ]of[ ]the[ ]fleet/, 'and a message from a file' );
    is( $post->("git commit -m 'fix \$host'"), undef, 'and a message that names nothing is allowed' );

    my $mcp = sub { my ($body) = @_; return refused( tool_name => 'mcp__github__add_issue_comment', tool_input => { issue_number => 1, body => $body }, transcript_path => $ready, cwd => $root ) };
    like( $mcp->('bogushost was down'), qr/a[ ]name[ ]of[ ]the[ ]fleet/, 'the input of an MCP tool that posts is checked' );
    is( $mcp->('$host was down'), undef, 'and allowed when it names nothing' );

    is( run_bash( 'gh issue comment 1 --body bogushost', $ready, cwd => repo() ), undef, 'a repository with no prose check allows anything' );
    like( run_bash( 'gh issue comment 1 --body bogushost', transcript(), cwd => $root ), qr/information-security/, 'the skill is asked for before the check runs' );

    my $broken = sub {
        my ( $name, $content, $executable ) = @_;
        my $other = repo( '.perl-slop.json' => $JSON->encode( { prose_check => $name } ), defined $content ? ( $name => $content ) : () );
        chmod( 0755, "$other/$name" ) or die $! if $executable;
        return run_bash( 'gh issue comment 1 --body y', $ready, cwd => $other );
    };
    like( $broken->( 'gone', undef ),                                              qr/gone,[ ]is[ ]not[ ]an[ ]executable[ ]file/,  'a check that is not there refuses' );
    like( $broken->( 'plain', "#!/bin/sh\nexit 0\n" ),                             qr/plain,[ ]is[ ]not[ ]an[ ]executable[ ]file/, 'and so does one that is not executable' );
    like( $broken->( 'quiet', "#!/bin/sh\nexit 2\n", 'executable' ),               qr/it[ ]exited[ ]2[ ]with[ ]no[ ]reason/,       'a check that fails with nothing to say refuses, and says how it exited' );
    like( $broken->( 'killed', "#!/bin/sh\nkill -9 \$\$\n", 'executable' ),        qr/it[ ]exited[ ]137[ ]with[ ]no[ ]reason/,     'a check that a signal ends refuses, with the status that a shell reports' );
    like( $broken->( 'loud', "#!/bin/sh\necho oops >&2\nexit 3\n", 'executable' ), qr/refused[ ]this:\noops\n/,                    'and what it prints to standard error is the reason' );
    {
        no warnings 'once';    # the hook is required at run time, so perl sees one use
        local $PerlSlop::SkillGates::PROSE_CHECK_SECONDS = 1;
        like( $broken->( 'stuck', "#!/bin/sh\nexec sleep 30\n", 'executable' ), qr/no[ ]answer[ ]in[ ]1[ ]seconds/, 'a check that does not answer in time refuses' );
    }
};

done_testing();
