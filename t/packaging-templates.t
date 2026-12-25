#!/usr/bin/env perl
use 5.014;
use strict;
use warnings FATAL => 'all';
use re '/aasx';

=head1 NAME

t/packaging-templates.t - the templates the C<packaging-perl> skill scaffolds
with, and the hooks among them

=head1 DESCRIPTION

There are two profiles because the version of Perl that a distribution targets
decides how strict it can be.  What makes them a pair rather than two files is that one
leaves out exactly the policies the language enforces and the other names them,
so the thing worth asserting is that relationship -- and that F<dist.ini> and the
evaluations in F<evals/> still agree with it.

Whether Claude, following the skill, puts these templates into a distribution
intact is a question about what Claude does, and F<t/release-evals.t> asks it.
Nothing here reads the skill's own prose.

Core-only on purpose: this asserts on the text of the templates, so it runs
wherever the plugin does rather than only where Perl::Critic and twenty policy
distributions are installed.  The exceptions run the C<pre-commit> hook, with git
and sh, on commits that give perltidy and perlcritic nothing to judge.

=cut

use Test::More;
use File::Temp qw{tempdir};
use FindBin;
use List::Util qw{any};
use ExtUtils::Manifest ();

my $SKILL     = "$FindBin::Bin/../skills/packaging-perl";
my $TEMPLATES = "$SKILL/templates";

sub slurp {
    my ($path) = @_;
    open( my $fh, '<', $path ) or die "$path: $!";
    local $/ = undef;
    my $text = <$fh>;
    close($fh) or die "$path: $!";
    return $text;
}

# The policies a modern perl makes pointless, and the version that does it.
# Measured with the one-liners in the skill, not remembered.
my %ENFORCED_FROM = (
    'TestingAndDebugging::RequireUseStrict'    => '5.012',
    'Objects::ProhibitIndirectSyntax'          => '5.036',
    'InputOutput::ProhibitBarewordFileHandles' => '5.038',
    'InputOutput::ProhibitBarewordDirHandles'  => '5.038',
    'Modules::RequireEndWithOne'               => '5.038',
    'Variables::ProhibitPerl4PackageNames'     => '5.042',
    'CodeLayout::RequireASCII'                 => '5.042',
);

# The policies whose fix needs a newer perl than the compat floor, and the
# version that brings it.  Only the modern profile names them, because below
# that version the fix is not there to ask for.
my %FIX_NEEDS = (

    # my sub.  The closure that it accepts below 5.026 is what
    # ProhibitSingleUseLexicalSubs refuses where one place calls it.
    'Subroutines::ProhibitUnderscorePrivateSubs' => '5.026',
);

my $modern = slurp("$TEMPLATES/perlcriticrc");
my $compat = slurp("$TEMPLATES/perlcriticrc.compat");
my $dist   = slurp("$TEMPLATES/dist.ini");

# A policy is enabled by a [Name] line of its own, not by being talked about in
# a comment: both files discuss the policies they leave out.
sub enables {
    my ( $profile, $policy ) = @_;
    return $profile =~ m/^\[\Q$policy\E\]$/m ? 1 : 0;
}

subtest 'both profiles are profiles at all' => sub {
    foreach my $pair ( [ modern => $modern ], [ compat => $compat ] ) {
        my ( $which, $text ) = @$pair;

        like( $text, qr/^only\s*=\s*1$/m,     "$which loads nothing it does not name" );
        like( $text, qr/^severity\s*=\s*1$/m, "$which reports everything it names" );
        like( $text, qr/^\[CompileTime\]$/m,  "$which still compiles what it reads" );
    }
};

subtest 'the pair differs by the policies the language enforces' => sub {
    foreach my $policy ( sort keys %ENFORCED_FROM ) {
        my $from = $ENFORCED_FROM{$policy};

        # 5.042 is above what the modern profile assumes, so those two are in
        # both, and the profile says to delete them once the floor is 5.041.
        my $modern_should = $from eq '5.042' ? 1 : 0;

        is( enables( $modern, $policy ), $modern_should, "the modern profile " . ( $modern_should ? 'keeps' : 'leaves out' ) . " $policy" );
        is( enables( $compat, $policy ), 1,              "the compat profile names $policy, because 5.014 does not" );
    }
    foreach my $policy ( sort keys %FIX_NEEDS ) {
        is( enables( $modern, $policy ), 1, "the modern profile names $policy" );
        is( enables( $compat, $policy ), 0, "the compat profile leaves out $policy, whose fix needs $FIX_NEEDS{$policy}" );
    }
};

subtest 'everything else in the pair is the same set' => sub {
    my @modern_policies = $modern =~ m/^\[([^\]]+)\]$/gm;
    my @compat_policies = $compat =~ m/^\[([^\]]+)\]$/gm;

    my %in_compat   = map  { $_ => 1 } @compat_policies;
    my @only_modern = grep { !$in_compat{$_} } @modern_policies;

    # The whole argument for two files is that they differ by the version, so a
    # policy in one and not the other is either a version difference or a
    # mistake.  The modern profile has more only where the fix needs a perl
    # above the compat floor.
    is_deeply( [ sort @only_modern ], [ sort keys %FIX_NEEDS ], 'the modern profile asks nothing more than what the compat floor cannot fix' )
      or diag( 'only in the modern profile: ' . join( ', ', @only_modern ) );

    my %in_modern   = map  { $_ => 1 } @modern_policies;
    my @only_compat = grep { !$in_modern{$_} } @compat_policies;
    my @unexplained = grep { !exists $ENFORCED_FROM{$_} } @only_compat;

    is_deeply( \@unexplained, [], 'and the compat profile adds only what a newer perl would enforce' )
      or diag( 'unexplained in the compat profile: ' . join( ', ', @unexplained ) );
};

subtest 'an @example of a blurb is no commented-out code' => sub {
    foreach my $pair ( [ modern => $modern ], [ compat => $compat ] ) {
        my ( $which, $text ) = @$pair;
        my ($pattern) = $text =~ m/^\[Bangs::ProhibitCommentedOutCode\]\ncommentedcoderegex\s*=\s*(\S+)$/m;
        ok( defined $pattern, "$which sets the pattern of ProhibitCommentedOutCode" ) or next;

        # The policy matches the comment against the string as it is, with no flags of this file.
        my $is_code = sub { return $_[0] =~ m/(?^:$pattern)/ ? 1 : 0 };
        is( $is_code->('# @example my $four = double(2);'), 0, "$which takes an \@example line for an example" );
        is( $is_code->('#   @example   my $x = 1;'),        0, "however it is spaced" );
        is( $is_code->('# my $old = 5;'),                   1, "and still takes an assignment in a comment for code" );
        is( $is_code->('# @param $width Int in pixels'),    0, "and a tag without an assignment for none" );

        # The default pattern sees only an assignment that names a scalar, and so does this one.
        is( $is_code->('# @example = qw{foo bar baz};'), 0, "and an assignment to an array named example for none, as the default pattern does" );
    }
};

subtest 'the hook judges what it tidied, with the profile that was copied' => sub {
    my $hook = slurp("$TEMPLATES/pre-commit");

    like( $hook, qr/perlcritic\s+--profile\s+\.perlcriticrc/, 'the hook runs critic against the one profile the scaffold writes' );
    unlike( $hook, qr/perlcriticrc\.compat/, 'and has no opinion about which profile that is, because the scaffold decided' );

    # Order matters: the tidy pass rewrites the files and stages what it wrote,
    # so critic has to read those bytes rather than the ones the author saved.
    my $tidy_at   = index( $hook, 'perltidy -b' );
    my $critic_at = index( $hook, 'perlcritic --profile' );
    ok( $tidy_at > 0 && $critic_at > $tidy_at, 'and runs it after the tidy pass rather than before' );

    like( $hook, qr/exit\s+1/, 'a refusal stops the commit' );

    # A test is not a module, and a release does not judge t/ at all, so the one
    # policy that asks a test for a page nobody will read is dropped there.
    my ($test_pass) = $hook =~ m/^([^\n]*perlcritic[^\n]*\$test_files[^\n]*)$/m;
    my ($lib_pass)  = $hook =~ m/^([^\n]*perlcritic[^\n]*\$lib_files[^\n]*)$/m;

    # Named, so that a pattern that stops matching fails here rather than
    # passing an undef to unlike() and reporting nothing.
    ok( defined $test_pass && defined $lib_pass, 'the hook runs one pass over t/ and one over everything else' )
      or diag('no perlcritic line found for one of the two lists');

    like( $test_pass, qr/--exclude\s+Documentation::RequirePod/, 't/ is judged without the POD requirement' );
    like( $test_pass, qr/--profile\s+\.perlcriticrc/,            'and by the same profile as everything else' );
    unlike( $lib_pass, qr/--exclude/, 'while a module is still asked for its POD' );
};

# A PATH that holds only the tools the hooks use, so that whether tests-covering
# is there is the test's choice rather than the machine's.  With a fake
# tests-covering when $covering is given: its body, as sh.
sub hook_path {
    my ($covering) = @_;
    my $bin = tempdir( CLEANUP => 1 );
    foreach my $tool (qw{git sh sed env prove perl head grep nproc tr}) {
        my ($found) = grep { -x "$_/$tool" } split /:/, $ENV{PATH};    ## no critic (ValuesAndExpressions::ProhibitFiletest_rwxRWX) -- the mode bit is how a shell finds a program on PATH, and this finds it as the shell of the hook will
        symlink( "$found/$tool", "$bin/$tool" ) or die "$tool: $!" if defined $found;
    }
    if ( defined $covering ) {
        open( my $fh, '>', "$bin/tests-covering" ) or die $!;
        print {$fh} "#!/bin/sh\n$covering";
        close($fh) or die $!;
        chmod 0755, "$bin/tests-covering";
    }
    return $bin;
}

# Runs the pre-commit hook the way git runs it, on a commit of a README, so that
# neither Perl pass has anything to do and what decides is the tests alone.
# The tests are not staged: they are what the hook runs, not what it judges.
sub commit_readme {
    my ( $bin, %tests ) = @_;
    my $root = tempdir( CLEANUP => 1 );
    mkdir "$root/t" or die $!;
    foreach my $name ( keys %tests, '../README' ) {
        open( my $fh, '>', "$root/t/$name" ) or die $!;
        print {$fh} $tests{$name} // "words\n";
        close($fh) or die $!;
    }
    system( 'git', '-C', $root, 'init', '-q' ) == 0     or die 'git init';    ## no critic (ProhibitShellDispatch) -- the hook reads a real index
    system( 'git', '-C', $root, 'add',  'README' ) == 0 or die 'git add';     ## no critic (ProhibitShellDispatch)
    local $ENV{PATH} = $bin;
    my $out = `cd $root && sh $TEMPLATES/pre-commit 2>&1`;                    ## no critic (ProhibitShellDispatch) -- run the way git runs it
    return ( $? >> 8, $out );
}

my $PASS = "use Test::More;\nok(1);\ndone_testing;\n";
my $FAIL = "use Test::More;\nok(0, 'broken');\ndone_testing;\n";

subtest 'the hook runs the tests last, and a failing test stops the commit' => sub {
    my $hook = slurp("$TEMPLATES/pre-commit");
    ok( index( $hook, 'prove -lm -j8' ) > index( $hook, 'perlcritic --profile' ), 'the tests run after the critic pass, on the files it judged' );

    my $bin = hook_path();
    my ( $exit, $out ) = commit_readme( $bin, 'pass.t' => $PASS );
    is( $exit, 0, 'a suite that passes lets the commit through' ) or diag $out;

    ( $exit, $out ) = commit_readme( $bin, 'pass.t' => $PASS, 'fail.t' => $FAIL );
    is( $exit, 1, 'a failing test stops it' ) or diag $out;
    like( $out, qr{prove[ ]-lv[ ]t/<file>[.]t}, 'and the hook says how to see why' );
};

subtest 'without tests-covering, the hook runs every test' => sub {
    my ( $exit, $out ) = commit_readme( hook_path(), 'pass.t' => $PASS, 'fail.t' => $FAIL );
    is( $exit, 1, 'so a failing test that the commit does not reach still stops it' ) or diag $out;
    like( $out, qr/tests-covering[ ]is[ ]not[ ]on[ ]PATH/, 'and the hook says why it ran them all' );
};

subtest 'with tests-covering, the hook runs the tests it chooses' => sub {
    my ( $exit, $out ) = commit_readme( hook_path("echo t/pass.t\n"), 'pass.t' => $PASS, 'fail.t' => $FAIL );
    is( $exit, 0, 'so a failing test it did not choose does not stop the commit' ) or diag $out;
    like( $out, qr/tests[ ]that[ ]ran[ ]what[ ]this[ ]commit[ ]changes/, 'and the hook says which tests it ran' );

    ( $exit, $out ) = commit_readme( hook_path("echo t/fail.t\n"), 'pass.t' => $PASS, 'fail.t' => $FAIL );
    is( $exit, 1, 'while a failing test it chose does' ) or diag $out;

    ( $exit, $out ) = commit_readme( hook_path(''), 'fail.t' => $FAIL );
    is( $exit, 0, 'and a commit that reaches no test runs none' ) or diag $out;
    like( $out, qr/No[ ]test[ ]ran[ ]a[ ]line/, 'saying so' );

    ( $exit, $out ) = commit_readme( hook_path("exit 3\n"), 'pass.t' => $PASS );
    is( $exit, 1, 'and a tests-covering that fails stops the commit, rather than choosing nothing' ) or diag $out;
};

subtest 'the map says which files no test reads, and leaves the rest to the records' => sub {
    my $map = do "$TEMPLATES/tests-covering-map.pl";
    is( ref $map, 'CODE', 'it returns the map' ) or return diag( $@ || $! );

    foreach my $path (
        qw{
        Changes LICENSE README.md AGENTS.md docs/guide.md docs/guide.pod
        dist.ini weaver.ini prereqs.yml
        .perlcriticrc .perltidyrc .pod_stopwords .preferred_modules.ini .mailmap .gitignore .tests-covering-map.pl
        .conformance.yml .perl-slop.json
        git-hooks/pre-commit git-hooks/post-commit git-hooks/post-merge git-hooks/post-rewrite git-hooks/refresh-coverage
        .github/workflows/test.yml xt/author/critic.t
        }
    ) {
        is_deeply( [ $map->($path) ], [q{}], "$path reaches no test" );
    }

    # A module that no test loads yet, a test library, a fixture, a script and
    # POD beside the code are for the records, or for every test.
    foreach my $path (qw{lib/Some/Module.pm lib/Some/Module.pod t/lib/Helper.pm t/data/fixture.json share/table.csv bin/tool}) {
        is_deeply( [ $map->($path) ], [], "$path is left to the records" );
    }
};

subtest 'the hooks refresh the records after a commit, a pull and a rebase, and not during a rebase' => sub {
    my $root = tempdir( CLEANUP => 1 );
    my $repo = "$root/repo";
    my $log  = "$root/refreshes";
    mkdir $repo or die $!;

    my @local = split /\n/, `git rev-parse --local-env-vars`;    ## no critic (ProhibitShellDispatch) -- git is what names them
    local @ENV{@local};
    delete @ENV{@local};

    # Records the commit it ran for, and each GIT_ variable that reached it.
    my $bin = hook_path(qq{echo "\$(git rev-parse HEAD) \$(env | sed -n 's/^\\(GIT_[A-Za-z0-9_]*\\)=.*/\\1/p' | tr '\\n' ' ')" >> '$log'\n});
    local $ENV{PATH} = $bin;

    # git in the repository $where.
    my $git_in = sub {
        my ( $where, @args ) = @_;
        my $said = `git -C $where -c user.name=Tester -c user.email=tester\@test.test @args 2>&1`;    ## no critic (ProhibitShellDispatch) -- git runs the hook, which is what is under test
        die "git @args: $said" if $?;
        return $said;
    };
    my $git    = sub { return $git_in->( $repo, @_ ) };
    my $commit = sub {
        my ( $file, $where ) = @_;
        $where //= $repo;
        open( my $fh, '>', "$where/$file" ) or die $!;
        print {$fh} "$file\n";
        close($fh) or die $!;
        $git_in->( $where, "add $file" );
        $git_in->( $where, "commit -q -m $file" );
        return;
    };

    # The hooks refresh in the background, so this waits for the line for the
    # commit at HEAD of $where, by default the repository.  A refresh that an
    # earlier hook started can still be on its way, so it then waits until the
    # log stops growing.  It returns every line, which it then clears.
    my $refreshed = sub {
        my ($where) = @_;
        chomp( my $head = $git_in->( $where // $repo, 'rev-parse HEAD' ) );
        my $read = sub { return -e $log ? split /\n/, slurp($log) : () };
        my @lines;
        my $tries = 200;
        while ( $tries-- ) {
            @lines = $read->();
            last if any { index( $_, $head ) == 0 } @lines;
            select( undef, undef, undef, 0.05 );    ## no critic (ProhibitSleepViaSelect) -- core-only, and Time::HiRes is not needed for a poll
        }
        my $seen = -1;
        while ( @lines != $seen ) {
            $seen = @lines;
            select( undef, undef, undef, 0.3 );     ## no critic (ProhibitSleepViaSelect) -- core-only, and Time::HiRes is not needed for a poll
            @lines = $read->();
        }
        unlink $log;
        return @lines;
    };

    # The hooks that refresh, into the hooks of the repository $where.
    my $install = sub {
        my ($where) = @_;
        foreach my $hook (qw{post-commit post-merge post-rewrite refresh-coverage}) {
            open( my $fh, '>', "$where/.git/hooks/$hook" ) or die $!;
            print {$fh} slurp("$TEMPLATES/$hook");
            close($fh) or die $!;
            chmod 0755, "$where/.git/hooks/$hook";
        }
        return;
    };

    $git->('init -q');
    mkdir "$repo/.git/hooks";
    $install->($repo);

    $commit->('a');
    my @lines = $refreshed->();
    is( scalar @lines, 1, 'a commit is refreshed once' );
    unlike( $lines[0] // q{}, qr/GIT_/, 'and hands the refresh none of the variables that git set for the hook' );

    my ($main) = $git->('branch --show-current') =~ m/(\S+)/;
    $git->('switch -q -c topic');
    foreach my $file (qw{t1 t2 t3}) { $commit->($file) }
    $refreshed->();
    $git->("switch -q $main");
    $commit->('b');
    $refreshed->();

    $git->("rebase -q $main topic");
    is( scalar( () = $refreshed->() ), 1, 'three commits rebased, and refreshed once, by post-rewrite when the rebase ends' );
    $commit->('c');
    is( scalar( () = $refreshed->() ), 1, 'and the commit after them once' );

    open( my $fh, '>', "$repo/c" ) or die $!;
    print {$fh} "amended\n";
    close($fh) or die $!;
    $git->('commit -q -a --amend --no-edit');
    is( scalar( () = $refreshed->() ), 1, 'an amend is refreshed once, by post-commit, and not again by post-rewrite' );

    # A clone that pulls from the repository, with the hooks installed.
    my $clone = "$root/clone";
    $git_in->( $root, "clone -q -b $main $repo $clone" );
    $install->($clone);

    $git->("switch -q $main");
    $commit->('f');
    $refreshed->();
    $git_in->( $clone, 'pull -q --no-rebase' );
    is( scalar( () = $refreshed->($clone) ), 1, 'a pull that fast-forwards is refreshed once, by post-merge' );

    $commit->('g');
    $refreshed->();
    $commit->( 'h', $clone );
    $refreshed->($clone);
    $git_in->( $clone, 'pull -q --rebase' );
    is( scalar( () = $refreshed->($clone) ), 1, 'and a pull --rebase over a local commit once, by post-rewrite' );
};

subtest 'the tests the hook runs get none of the variables that point git at the repository' => sub {

    # git sets GIT_INDEX_FILE for the hook, and GIT_DIR as well in a worktree,
    # and obeys them over -C.  This test may itself be run by such a hook, so
    # its own git must not see them either.
    my @local = split /\n/, `git rev-parse --local-env-vars`;    ## no critic (ProhibitShellDispatch) -- git is what names them
    ok( scalar @local, 'git names them' ) or return;
    local @ENV{@local};
    delete @ENV{@local};

    my $git = sub {
        my ( $dir, @args ) = @_;
        return system( qw{git -C}, $dir, qw{-c user.name=Tester -c user.email=tester@test.test}, @args );
    };

    # Fails on any of those variables, and commits in a repository of its own,
    # which is what the variables would redirect.
    my $probe = join(
        "\n",
        'use strict; use warnings; use Test::More; use File::Temp qw{tempdir};',
        'my @set = grep { exists $ENV{$_} } split /\n/, `git rev-parse --local-env-vars`;',
        q{is( "@set", '', 'no variable points git at the repository being committed to' );},
        'my $inner = tempdir( CLEANUP => 1 );',
        q{system("git -C $inner init -q && echo x > $inner/x && git -C $inner add x && git -C $inner -c user.name=t -c user.email=t\@test.test commit -q -m inner");},
        'done_testing;', q{}
    );

    my $write = sub {
        my ( $path, $text ) = @_;
        open( my $fh, '>', $path ) or die "$path: $!";
        print {$fh} $text;
        close($fh) or die "$path: $!";
        return;
    };

    my $root = tempdir( CLEANUP => 1 );
    my $repo = "$root/repo";
    mkdir $repo                        or die $!;
    $git->( $repo, 'init', '-q' ) == 0 or die 'git init';
    mkdir "$repo/t"                    or die $!;
    $write->( "$repo/t/env.t",               $probe );
    $write->( "$repo/.git/hooks/pre-commit", slurp("$TEMPLATES/pre-commit") );
    chmod 0755, "$repo/.git/hooks/pre-commit";

    # A README, so that what decides the commit is the suite alone.
    $write->( "$repo/README", "words\n" );
    $git->( $repo, 'add', 'README' ) == 0 or die 'git add';
    is( $git->( $repo, qw{commit -q -m}, 'in the checkout' ), 0, 'a commit in the checkout passes' );

    $git->( $repo, qw{worktree add -q}, "$root/wt", qw{-b wt} ) == 0 or die 'git worktree add';
    mkdir "$root/wt/t"                                               or die $!;
    $write->( "$root/wt/t/env.t", $probe );
    $write->( "$root/wt/README",  "more words\n" );
    $git->( "$root/wt", 'add', 'README' ) == 0 or die 'git add';
    is( $git->( "$root/wt", qw{commit -q -m}, 'in a worktree' ), 0, 'and so does a commit in a worktree' );

    my @inner = grep { index( $_, q{inner} ) >= 0 } `git -C $repo log --all --format=%s`;    ## no critic (ProhibitShellDispatch)
    is( scalar @inner, 0, 'and what the test committed stayed in its own repository' );
};

subtest 'what the profiles read is scaffolded and shipped' => sub {

    # PodSpelling reads a stopword list, and the author tests run critic inside
    # the build, so a file nobody copied is a release that fails on the author's
    # own machine and nowhere else.
    foreach my $wanted (qw{.pod_stopwords .preferred_modules.ini .perlcriticrc}) {
        like( $dist, qr/cp[^\n]*\Q$wanted\E/,     "dist.ini copies $wanted into the build" );
        like( $dist, qr/echo\s+\Q$wanted\E\s*>>/, "and appends $wanted to the MANIFEST" );
    }

    ok( length slurp("$TEMPLATES/pod_stopwords"), 'the stopword list is a template with something in it, so there is something to copy' );

    # weaver.ini's licence text is in every built module, and aspell knows none
    # of these, so a stopword list without them fails every new distribution.
    my %stop = map { $_ => 1 } grep { $_ && !m/^[#]/ } split /\n/, slurp("$TEMPLATES/pod_stopwords");
    foreach my $word (qw{MERCHANTABILITY NONINFRINGEMENT sublicense}) { ok( $stop{$word}, "the stopword list has $word, from the generated licence text" ) }
    ok( $stop{bugtracker}, 'and bugtracker, which no dictionary has' );

    # Sorted without regard to case and once each, as the file's header says, so
    # that adding a word is a one-line diff.
    my @words  = grep { $_ && !m/^[#]/ } split /\n/, slurp("$TEMPLATES/pod_stopwords");
    my @sorted = sort { lc $a cmp lc $b or $a cmp $b } @words;
    is_deeply( \@words, \@sorted, 'the stopword list is sorted' );
    is( scalar( keys %stop ), scalar @words, 'and has each word once' );

    # PodSpelling accepts a word whose lowercase form is a stopword, so a
    # capitalized copy of a lowercase entry does nothing.
    my @redundant = grep { $_ ne lc $_ && ucfirst( lc $_ ) eq $_ && $stop{ lc $_ } } @words;
    is_deeply( \@redundant, [], 'no capitalized copy of a word it has in lowercase' );

    # aspell is asked for American English, so a British spelling is one the
    # POD should not be using in the first place.
    my @british = grep { m/is(?:e|es|ed|ing|ation)$/ && $stop{s/is(e|es|ed|ing|ation)$/iz$1/r} } @words;
    is_deeply( \@british, [], 'and no British spelling of a word it has in American' );

    # Every policy outside Perl::Critic's own distribution needs a line, or a
    # fresh clone cannot install what the profile names.
    foreach my $policy (qw{ProhibitPrintSTDERR Variables::ProhibitUnusedVarsStricter RegularExpressions::PreventUselessMetacharacterEscapes ValuesAndExpressions::ProhibitLiteralArithmetic RegularExpressions::ProhibitIneffectiveModifiers RegularExpressions::ProhibitRegexToSplitAtDelimiter Variables::ProhibitTopicIterator ValuesAndExpressions::RequireSlices Variables::RequireNoAutovivification}) {
        like( $dist, qr/authordep\s+Perl::Critic::Policy::\Q$policy\E/, "dist.ini declares the authordep for $policy" );
    }

    # A policy the profiles ship commented out must not bring a dependency with
    # it: dzil reads authordeps out of comments, so the line would install a
    # distribution nothing here uses.
    foreach my $profile ( $modern, $compat ) {
        unlike( $profile, qr/^\[ProhibitUnusedDefinitions\]$/m, 'a library scaffold does not enable ProhibitUnusedDefinitions' );
    }
    unlike( $dist, qr/authordep[^\n]*ProhibitUnusedDefinitions/, 'and does not ask for it to be installed' );
};

# PreferredModules reads use constant as a use of the module constant, so a
# [constant] section is all it takes.  A constant from use constant is a
# bareword that does not interpolate and cannot be searched for by a sigil.
subtest 'the preferred modules prefer Readonly to use constant' => sub {
    my $ini = slurp("$TEMPLATES/preferred_modules.ini");
    my ($section) = $ini =~ m/^\[constant\]\n((?:[^\[\n][^\n]*\n)*)/m;
    ok( defined $section, 'the template has a [constant] section' ) or return;
    like( $section, qr/^prefer\s*=\s*Readonly\s*$/m, 'and it prefers Readonly' );
    like( $section, qr/^reason\s*=/m,                'and says why' );
};

# Carp adds the file and line to a message that ends in a newline, so the
# reader gets them whether the author wanted them or not.  A ban has no prefer
# line, because the answer is die and not another module.
subtest 'the preferred modules ban Carp' => sub {
    my $ini = slurp("$TEMPLATES/preferred_modules.ini");
    my ($section) = $ini =~ m/^\[Carp\]\n((?:[^\[\n][^\n]*\n)*)/m;
    ok( defined $section, 'the template has a [Carp] section' ) or return;
    unlike( $section, qr/^prefer\s*=/m, 'and names no module to use instead' );
    like( $section, qr/^reason\s*=\N*\bdie\b/m, 'and says to die instead' );
};

# The builtin flock lets go of its lock only when its handle closes, so code
# that dies under the lock depends on scope.  This asks PreferredModules, with
# the profile and the file as a distribution has them, rather than the text.
subtest 'the preferred modules ban the builtin flock' => sub {
    require Cwd;
    require File::Copy;
    require Perl::Critic;
    my $dir = tempdir( CLEANUP => 1 );
    File::Copy::copy( "$TEMPLATES/preferred_modules.ini", "$dir/.preferred_modules.ini" ) or die "copy: $!";
    my $was = Cwd::getcwd();
    chdir $dir or die "chdir $dir: $!";
    my $critic = Perl::Critic->new( -profile => "$TEMPLATES/perlcriticrc", '-single-policy' => 'PreferredModules' );
    my @flock  = $critic->critique( \"package Probe;\nmy \$fh = IO::File->new( q{/bogus}, q{<} ) or die;\nflock \$fh, 2 or die;\n1;\n" );
    my @mutex  = $critic->critique( \"package Probe;\nuse Mutex::Flock ();\nMutex::Flock->new( path => q{/bogus} )->synchronize( sub { 1 } );\n1;\n" );
    chdir $was or die "chdir $was: $!";
    is( scalar @flock, 1, 'code that calls the builtin flock is refused' ) or diag join q{}, @flock;
    like( "@flock", qr/Mutex::Flock/, 'and pointed at Mutex::Flock' );
    is( scalar @mutex, 0, 'and code that locks with Mutex::Flock is not' ) or diag join q{}, @mutex;
};

# Each builtin that has a method in IO::Handle, IO::Seekable, IO::File, IO::Dir,
# IO::Socket or IO::Pipe is banned for that method, and its explanation names
# the class and the method.  print, printf and say are not: they write to
# STDOUT in most calls, where there is no handle to hold, and the policies on
# print already govern them.  Asked of PreferredModules with the profile and
# the file as a distribution has them.
subtest 'the preferred modules ban the builtins that IO::* methods replace' => sub {
    require Cwd;
    require File::Copy;
    require Perl::Critic;
    my %instead = (
        open        => [ 'IO::File',     'new' ],
        sysopen     => [ 'IO::File',     'new' ],
        opendir     => [ 'IO::Dir',      'new' ],
        readdir     => [ 'IO::Dir',      'read' ],
        closedir    => [ 'IO::Dir',      'close' ],
        rewinddir   => [ 'IO::Dir',      'rewind' ],
        seekdir     => [ 'IO::Dir',      'seek' ],
        telldir     => [ 'IO::Dir',      'tell' ],
        close       => [ 'IO::Handle',   'close' ],
        binmode     => [ 'IO::Handle',   'binmode' ],
        fileno      => [ 'IO::Handle',   'fileno' ],
        eof         => [ 'IO::Handle',   'eof' ],
        getc        => [ 'IO::Handle',   'getc' ],
        readline    => [ 'IO::Handle',   'getline' ],
        read        => [ 'IO::Handle',   'read' ],
        sysread     => [ 'IO::Handle',   'sysread' ],
        syswrite    => [ 'IO::Handle',   'syswrite' ],
        truncate    => [ 'IO::Handle',   'truncate' ],
        fcntl       => [ 'IO::Handle',   'fcntl' ],
        ioctl       => [ 'IO::Handle',   'ioctl' ],
        select      => [ 'IO::Handle',   'autoflush' ],
        seek        => [ 'IO::Seekable', 'seek' ],
        sysseek     => [ 'IO::Seekable', 'sysseek' ],
        tell        => [ 'IO::Seekable', 'tell' ],
        pipe        => [ 'IO::Pipe',     'reader' ],
        socket      => [ 'IO::Socket',   'new' ],
        socketpair  => [ 'IO::Socket',   'socketpair' ],
        accept      => [ 'IO::Socket',   'accept' ],
        bind        => [ 'IO::Socket',   'bind' ],
        connect     => [ 'IO::Socket',   'connect' ],
        listen      => [ 'IO::Socket',   'listen' ],
        shutdown    => [ 'IO::Socket',   'shutdown' ],
        send        => [ 'IO::Socket',   'send' ],
        recv        => [ 'IO::Socket',   'recv' ],
        setsockopt  => [ 'IO::Socket',   'setsockopt' ],
        getsockopt  => [ 'IO::Socket',   'getsockopt' ],
        getsockname => [ 'IO::Socket',   'sockname' ],
        getpeername => [ 'IO::Socket',   'peername' ],
    );
    my $dir = tempdir( CLEANUP => 1 );
    File::Copy::copy( "$TEMPLATES/preferred_modules.ini", "$dir/.preferred_modules.ini" ) or die "copy: $!";
    my $was = Cwd::getcwd();
    chdir $dir or die "chdir $dir: $!";
    my $critic = Perl::Critic->new( -profile => "$TEMPLATES/perlcriticrc", '-single-policy' => 'PreferredModules' );
    my %found;
    foreach my $builtin ( sort keys %instead ) {
        $found{$builtin} = [ $critic->critique( \"package Probe;\nmy \@got = $builtin( \$handle, 1 );\n1;\n" ) ];
    }
    $found{io}    = [ $critic->critique( \"package Probe;\nmy \$fh = IO::File->new( q{/bogus}, q{<} ) or die;\nmy \$dh = IO::Dir->new(q{/bogus}) or die;\n\$fh->binmode(q{:raw});\nmy \@names = \$dh->read;\n\$fh->close;\n1;\n" ) ];
    $found{print} = [ $critic->critique( \"package Probe;\nprint qq{a\\n};\nprintf qq{%s\\n}, 1;\nsay q{b};\n1;\n" ) ];
    chdir $was or die "chdir $was: $!";

    foreach my $builtin ( sort keys %instead ) {
        my ( $class, $method ) = @{ $instead{$builtin} };
        my @found = @{ $found{$builtin} };
        is( scalar @found, 1, "code that calls the builtin $builtin is refused" ) or diag join q{}, @found;
        my $explanation = @found ? $found[0]->explanation : q{};
        like( $explanation, qr/\A"?\QUse $class\E\b/, "and told to use $class" );
        like( $explanation, qr/->\Q$method\E\b/,         "and its method $method" );
    }
    is( scalar @{ $found{io} },    0, 'code that uses the methods instead is not refused' ) or diag join q{}, @{ $found{io} };
    is( scalar @{ $found{print} }, 0, 'nor print, printf and say to the default handle' )   or diag join q{}, @{ $found{print} };
};

# The IO::* modules that the ban above sends code to return undef when they
# fail, and keep a handle open as long as something holds it.  So both
# profiles ask for those checks as RequireCheckedOpen and RequireBriefOpen ask
# them of open, and dist.ini installs the policies.  PreferredModules reads a
# [perl/...] section from 0.005.
subtest 'each profile judges the IO::* handles that it asks for' => sub {
    my %versions = (
        'InputOutput::RequireCheckedIOOpen' => '0.001',
        'InputOutput::RequireBriefIOOpen'   => '0.001',
        'PreferredModules'                  => '0.005',
    );
    foreach my $policy ( sort keys %versions ) {
        is( enables( $modern, $policy ), 1, "the modern profile names $policy" );
        is( enables( $compat, $policy ), 1, "the compat profile names $policy" );
        like( $dist, qr/authordep\s+Perl::Critic::Policy::\Q$policy\E\s+=\s+\Q$versions{$policy}\E$/m, "dist.ini asks for $policy $versions{$policy}" );
    }
};

# ProhibitCallsWithAliasedTopic reports a call while $_ is the caller's element,
# and the Stricter policy only a sub that it can read, so each call is reported
# once.  Asked of the whole profile, rather than of its text, because
# -single-policy turns on a policy that the profile does not name.
subtest 'each profile reports a call with an aliased $_ once' => sub {
    require Perl::Critic;
    my $code = "package Probe;\nsub clobber { \$_ = 1; return }\nmy \@names = map { \$_->name } \@ARGV;\nwarn_about(\$_) for \@ARGV;\nmy \@gone = map { clobber() } \@ARGV;\n1;\n";
    foreach my $profile (qw{perlcriticrc perlcriticrc.compat}) {
        my @found = Perl::Critic->new( -profile => "$TEMPLATES/$profile" )->critique( \$code );
        my %lines;
        foreach my $violation (@found) {
            my ($policy) = $violation->policy =~ m/::(\w+)\z/;
            push @{ $lines{$policy} }, $violation->line_number;
        }
        is( join( q{ }, sort { $a <=> $b } @{ $lines{ProhibitCallsWithAliasedTopic}         // [] } ), '3 4', "$profile: a method in a map and a sub before a postfix for are reported as calls with an aliased \$_" );
        is( join( q{ }, sort { $a <=> $b } @{ $lines{ProhibitMutatingListFunctionsStricter} // [] } ), '5',   "$profile: and the Stricter policy reports only the sub of the file that changes \$_" );
    }
    my %versions = (
        'ControlStructures::ProhibitMutatingListFunctionsStricter' => '0.003',
        'Variables::ProhibitCallsWithAliasedTopic'                 => '0.001',
    );
    foreach my $policy ( sort keys %versions ) {
        like( $dist, qr/authordep\s+Perl::Critic::Policy::\Q$policy\E\s+=\s+\Q$versions{$policy}\E$/m, "dist.ini asks for $policy $versions{$policy}" );
    }
};

subtest 'the version dzil stamps is not code above use strict' => sub {

    # PkgVersion inserts a $VERSION line after the package line unless it is told
    # to write it into the package line, and RequireUseStrict reports that line
    # in the built module.  So a profile that names the policy needs the option.
    my ($pkgversion) = $dist =~ m/^\[PkgVersion\]\n((?:[^\[\n][^\n]*\n)*)/m;
    ok( defined $pkgversion, 'dist.ini has a [PkgVersion] section' ) or return;

    ok( enables( $compat, 'TestingAndDebugging::RequireUseStrict' ), 'the compat profile names RequireUseStrict' );
    like( $pkgversion, qr/^use_package\s*=\s*1$/m, 'so PkgVersion writes the version into the package line' );
};

subtest 'the perl floor is written where PrereqsFile reads it' => sub {

    # PrereqsFile reads prereqs.yml and prereqs.json, and its filename option
    # cannot name one file from dist.ini, so any other name is ignored silently.
    like( $dist, qr/^\[PrereqsFile\]$/m, 'dist.ini reads a prereqs file' );

    my $prereqs = slurp("$TEMPLATES/prereqs.yml");
    like( $prereqs, qr/^\s+perl:\s*'\{\{PERL_FLOOR\}\}'$/m, 'the template declares the perl floor' );

    foreach my $file ( map { "$TEMPLATES/$_" } qw{AGENTS.md perlcriticrc perlcriticrc.compat} ) {
        my $text = slurp($file);
        my @told = $text =~ m/(prereqs\.yaml)(?![^\n]*not[ ]an[ ]alternative)/g;
        is( scalar @told, 0, "$file tells nobody to write prereqs.yaml" );
    }

    like( slurp("$TEMPLATES/AGENTS.md"), qr/reading-perl/, 'AGENTS.md names the reading skill, so the gates ask for it before the first edit' );
};

subtest 'the gitignore hides the build of the distribution and not its tests' => sub {
    my $repo = tempdir( CLEANUP => 1 );

    my @local = split /\n/, `git rev-parse --local-env-vars`;    ## no critic (ProhibitShellDispatch) -- git is what names them
    local @ENV{@local};
    delete @ENV{@local};
    system( qw{git init -q}, $repo ) == 0 or die "git init failed\n";    ## no critic (logicLAB::ProhibitShellDispatch) -- git makes the repository whose ignore rules are under test

    ( my $ignore = slurp("$TEMPLATES/gitignore") ) =~ s/\{\{DIST\}\}/Foo-Bar/g;
    open( my $fh, '>', "$repo/.gitignore" ) or die "$repo/.gitignore: $!";
    print {$fh} $ignore;
    close($fh) or die "$repo/.gitignore: $!";

    my $ignored = sub {
        my ($path) = @_;
        return system( qw{git -C}, $repo, qw{check-ignore -q --no-index}, $path ) == 0 ? 1 : 0;
    };
    ok( $ignored->('Foo-Bar-0.001.tar.gz'),       'the tarball that dzil build leaves at the root' );
    ok( $ignored->('Foo-Bar-0.001/Makefile.PL'),  'and the directory it builds in' );
    ok( !$ignored->('t/Foo-Bar-Baz.t'),           'but not a test named after the distribution' );
    ok( !$ignored->('lib/Foo/Foo-Bar-notes.pod'), 'nor any other file whose name starts with it' );
};

subtest 'the MANIFEST.SKIP keeps the files for development out of the tarball' => sub {
    my $skipped = ExtUtils::Manifest::maniskip("$TEMPLATES/MANIFEST.SKIP");

    foreach my $path (
        qw{
        AGENTS.md git-hooks/pre-commit git-hooks/refresh-coverage
        dist.ini weaver.ini prereqs.yml prereqs.json metamerge.yml metamerge.json
        cover_db/runs/1.json MANIFEST.SKIP
        }
    ) {
        ok( $skipped->($path), "it skips $path" );
    }

    # Anchored at the root, so a file of the same name further down ships.
    foreach my $path (
        qw{
        lib/Foo/Bar.pm t/basic.t t/author-critic.t xt/author/pod.t bin/tool share/dist.ini
        Changes LICENSE README README.md INSTALL MANIFEST META.json META.yml Makefile.PL
        lib/Foo/AGENTS.md t/git-hooks/pre-commit.t t/data/prereqs.yml
        }
    ) {
        ok( !$skipped->($path), "it keeps $path" );
    }

    # MANIFEST.SKIP is the one place that says what stays out, so Git::GatherDir
    # excludes only the LICENSE that [License] writes.
    my ($gather) = slurp("$TEMPLATES/dist.ini") =~ m/^\[Git::GatherDir\]\n(.*?)^\[/ms;
    is_deeply( [ $gather =~ m/^(exclude_\w+\s*=\s*\S+)/mg ], ['exclude_filename = LICENSE'], 'and [Git::GatherDir] excludes only LICENSE' );
    like( slurp("$TEMPLATES/dist.ini"), qr/^\[ManifestSkip\]$/m, 'while dist.ini reads the MANIFEST.SKIP' );
};

# The release tests of [@TestingMania] load modules that its plugins declare
# as develop prereqs, and the AGENTS.md of a scaffold installs only what
# `dzil authordeps` lists.  So ask dzil itself, which reads dist.ini without
# loading a plugin.
subtest 'dzil authordeps lists what the release tests load' => sub {
    my ($dzil) = grep { -x "$_/dzil" } split m/:/, $ENV{PATH} // q{};
    plan skip_all => 'no dzil on the PATH' unless $dzil;

    my $root = tempdir( CLEANUP => 1 );
    open( my $out, '>', "$root/dist.ini" ) or die "$root/dist.ini: $!";
    print {$out} $dist;
    close($out) or die "$root/dist.ini: $!";

    open( my $deps, '-|', "$dzil/dzil", 'authordeps', '--root', $root ) or die "dzil: $!";
    my %listed = map { m/\A(\S+)/ ? ( $1 => 1 ) : () } <$deps>;
    close($deps);
    is( $? >> 8, 0, 'dzil authordeps reads the dist.ini of the template' );

    foreach my $module (qw{Test::Kwalitee Test::Vars}) {
        ok( $listed{$module}, "and lists $module, which a release test loads" );
    }
};

done_testing();
