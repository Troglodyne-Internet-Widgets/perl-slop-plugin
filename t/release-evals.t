#!/usr/bin/env perl
use 5.014;
use strict;
use warnings FATAL => 'all';
use re '/aasx';

=for stopwords eval evals namespaces AppArmor postfix perl LLM reinstalls

=head1 NAME

t/release-evals.t - run the eval suite of each skill that changed since the
last release, when a release is being cut

=head1 DESCRIPTION

A skill is a document that Claude follows, so whether it works is a question
about what Claude does with it.  The cases under F<evals/> give Claude a
request that a skill should handle, with this plugin loaded, and grade what it
produced.  For packaging-perl, that is whether the defaults it installs reach
the new distribution intact.

A run is a full Claude session for each case and each run, which costs money,
so this runs only when C<RELEASE_TESTING> is set, and only for the skills
whose files, or whose cases, changed since the last C<perl-slop--v*> tag.  A
case belongs to the skill whose name it starts with, as
F<evals/packaging-perl-compat> belongs to F<skills/packaging-perl>.

It needs C<claude> on the C<PATH>, logged in, and C<bubblewrap> and C<socat>
for the sandbox that a run's shell commands use.  It checks that C<bwrap> can
make its namespaces before any run starts, because a run without them still
completes and scores what the Write tool alone could do.  Where it cannot, the
user runs F<scripts/setup-eval-sandbox>, which changes the AppArmor policy of
the host.  Each run is capped by
C<--max-cost-usd>.  The report is left local.

The runs are an experiment, so every run of a release uses one build of
C<claude>.  An updater on the host can replace the installed C<claude> at any
time.  For example, every session older than the latest release reinstalls it
again every few minutes, and a run that starts during a reinstall fails with
C<EACCES>.  So this copies C<claude> into a directory of its own, and runs the
eval with that directory first on the C<PATH>, and with
C<DISABLE_AUTOUPDATER> set.  The eval and every run that it starts then use the
copy, which no updater knows about.  The copy is removed at the end.

A case that starts from existing code has a C<case.yaml> beside its
F<prompt.md>, and its C<scaffold_script> copies the code into the workspace of
the run.  F<prompt.md> takes no C<context> key, so the scaffold cannot be named
there.  This passes C<--scaffold>, because without it a scaffold does not run,
and the case grades an empty workspace.  Each scaffold is a script in this
repository, so it is code that this repository already trusts.

=head2 What the graders cannot check

A grader reads what a run left: a file, the trace, a tool call.  It cannot run
anything, so it can only grep a file for what it says.  Whether the
distribution that a run built works is a question for the programs that read
its files, so this asks them, for each run of each packaging-perl case:

=over

=item * C<RELEASE_TESTING=1 AUTHOR_TESTING=1 dzil test> passes, and runs the
test of POD coverage that C<[Test::Pod::Coverage::More]> adds, not the one that
C<[PodCoverageTests]> adds.

=item * C<perlcritic --list-enabled> enables, with its profile, exactly the
policies that it enables with the template profile that the case calls for, in
C<%CASE>.  That is the profile for the floor, copied whole.

=item * The F<META.json> that C<dzil build> writes names the distribution, and
requires the perl that the case calls for.  The build has no F<CLAUDE.md>,
F<git-hooks/>, F<dist.ini> or dotfile, which F<MANIFEST.SKIP> and
C<[Git::GatherDir]> keep out.

=item * The build writes the POD of a sub from the blurb above it, which the
C<[Blurbs]> section of F<weaver.ini> does.  The checks add the module with that
sub to the distribution after C<dzil test>.

=item * C<dzil authordeps> names each policy that the profile enables and that
is not part of Perl::Critic, so a fresh clone can install what its profile
needs.

=item * C<dzil authordeps> names each section of F<weaver.ini> that is not part
of Pod::Weaver, for the same reason.

=item * perlcritic, with its profile, reports C<use constant> and names
C<Readonly>, which is what F<.preferred_modules.ini> is for.

=item * perlcritic, with its profile, reports C<use Carp>, which F<.preferred_modules.ini>
bans.

=item * perlcritic, with its profile, reports a method call in a C<map> block
and a sub call before a postfix C<for>, which
C<ProhibitCallsWithAliasedTopic> reports.

=item * perlcritic, with its profile, reports a nested read such as
C<$h{a}{b}> where C<no autovivification> is not in scope, and not in a block
where it is.

=item * perlcritic, with its profile, reports a range that counts down, such as
C<$n .. 1> or C<10 .. 1>, which perl evaluates as an empty list.  It does not
report a range that counts up, or a flip-flop.

=item * perlcritic, with its profile, reports a regular expression written as a
string: the value of a C<pattern> key, and a scalar declared with a string and
then matched with.  It does not report a C<qr//>.

=back

A case of testing-perl about order, in C<%LISTS>, has the run write a test of
two lists.  No caller needs the order of one list, and a caller needs the order
of the other.  For each run, the checks run that test three times: as the run
left it, with the first list reversed, and with the second list reversed.  It
must pass the first two times, and fail the third.  So it compares the first
list as a bag, and pins the order of the second.

C<--keep-temp> keeps each run's directory, and the distribution is under
F<sealed/home/cwd> in it.  The distribution is model-written code, and its
F<dist.ini> and F<.git> are configuration that dzil and git load.  So the checks
run on a copy, in C<bwrap>, with no network and nothing writable but the copy.
The directory of a run that passed is removed after its checks.  The
directory of a run that failed a grader, ended in an error, or failed a check
is kept whole, with its trace in F<out/trace.jsonl>, and the test names it.
So a failure can be read after the test ends.  Remove those directories when
you are done with them.

=head2 Where the runs are

C<claude plugin eval> makes the directory of each run under C<TMPDIR>, and
the sandbox of the run denies writes to all of F</tmp>.  A deny outranks the
allow for the run's own home.  So with a directory under F</tmp>, no shell
command of a run can write, and a run builds what the Write tool alone can
build, with no F<.git>.  This runs the evals with C<TMPDIR> under
C<XDG_CACHE_HOME>, F<~/.cache> by default, in F<perl-slop-evals>.  After each
run it reads the sandbox settings that the run had, and fails when a path the
run may write is under a path that it may not.

=head2 The plugins that a case loads beside this one

A case can load only the plugins inside this repository, as C<plugins> in its
F<case.yaml>.  The scaffold of packaging-perl enables C<simple-english>, and gates
prose on one of its skills.  So before the runs, this copies each plugin of
C<%EVAL_PLUGIN> from where Claude Code installed it into F<.eval-plugins>,
which git ignores.  It fails when one is not installed, because a run without
it cannot edit the prose of the distribution that it built.

C<CHECK_WORKSPACE=path/to/workspace prove t/release-evals.t> runs only these
checks, on one workspace, with no Claude session.  That is how to try a change
to them without paying for a run.

=head2 One case, and fewer runs

C<EVAL_CASE> runs only the case that it names, whether or not its skill
changed.  C<EVAL_RUNS> sets the number of runs of each case, 3 by default.
Use both to try a fix of one case for less than the whole suite costs.

When an LLM grader fails, the test prints its votes.  It also says whether
the judge saw the fixture unchanged.  In that case the run played no part,
and F<scripts/ask-judge> can try the grader on that file with no run at all.
When a skill fails, the test keeps the result of its evals beside the runs,
and names it.  The C<evidence> of each grader there is the file that its
judge saw.

Core-only, as F<t/packaging-templates.t> is.

=cut

use Test::More;
use ExtUtils::Installed ();
use File::Basename      qw{basename dirname};
use File::Copy          ();
use File::Path          qw{make_path remove_tree};
use File::Temp          qw{tempdir};
use FindBin;
use JSON::PP ();    ## no critic (PreferredModules) -- core-only, as the POD says

# What each case asks for: the name of the distribution, the perl it targets,
# and so the template profile that it should have copied.
my %CASE = (
    'packaging-perl-modern' => { name => 'Text-Rot13', perl => '5.040', profile => 'perlcriticrc' },
    'packaging-perl-compat' => { name => 'Text-Rot13', perl => '5.014', profile => 'perlcriticrc.compat' },
);
my $TEMPLATES = "$FindBin::Bin/../skills/packaging-perl/templates";

# The whole of the file at $path.  Dies if it cannot be read.
sub slurp {
    my ($path) = @_;
    open( my $fh, '<', $path ) or die "$path: $!\n";
    local $/ = undef;
    my $text = <$fh>;
    close($fh) or die "$path: $!\n";
    return $text;
}

# The votes of a failed LLM grader of $case, and whether the file that its
# judge saw is the fixture unchanged.  If it is, the run played no part in the
# failure, and scripts/ask-judge can try the grader in seconds.
sub judge_report {
    my ( $case, $grader ) = @_;
    my $votes   = join q{ }, map { $_ ? 'PASS' : 'FAIL' } @{ $grader->{judgeVotes} };
    my $md      = "evals/$case/graders/$grader->{name}.md";
    my ($path)  = ( -e $md ? slurp($md) : q{} ) =~ m{ ^ focus: .*? path: \s* "([^"]+)" }m;
    my $fixture = defined $path ? "evals/$case/fixture/$path" : undef;
    my $same    = defined $fixture && -e $fixture && ( $grader->{evidence} // q{} ) eq slurp($fixture);
    return "  judge votes: $votes.  It saw " . ( $same ? "$fixture unchanged, so the run played no part." : 'a file that differs from the fixture.' ) . "  Try the grader on that file: scripts/ask-judge $md FILE";
}

# Writes $text to the file at $path.  Dies if it cannot.
sub spew {
    my ( $path, $text ) = @_;
    open( my $fh, '>', $path ) or die "$path: $!\n";
    print {$fh} $text;
    close($fh) or die "$path: $!\n";
    return;
}

# A command in bwrap: the root read-only, a fresh /tmp, no network, and only
# $dir writable.  Returns what it printed, both streams, and its exit status.
my $sandboxed = sub {
    my ( $dir, $env, @cmd ) = @_;
    my @bwrap = (
        qw{bwrap --ro-bind / / --dev /dev --proc /proc --tmpfs /tmp --unshare-net --die-with-parent},
        '--bind', $dir, $dir, '--chdir', $dir,
        map { ( '--setenv', $_, $env->{$_} ) } sort keys %$env,
    );
    open( my $fh, '-|', @bwrap, qw{-- sh -c}, 'exec "$@" 2>&1', 'sh', @cmd ) or die "bwrap: $!";    ## no critic (ProhibitPipeOpen) -- core-only, and what the command printed is the point
    local $/ = undef;
    my $text = <$fh> // q{};
    close($fh);                                                                                     ## no critic (InputOutput::RequireCheckedSyscalls) -- false for any nonzero exit, which this returns
    return ( $text, $? >> 8 );
};

# The policies that perlcritic enables with the profile in $dir.
my $enabled_in = sub {
    my ($dir)    = @_;
    my ($listed) = $sandboxed->( $dir, {}, qw{perlcritic --profile .perlcriticrc --list-enabled} );
    return { map { m/\A\d+\s+(\S+)/ ? ( $1 => 1 ) : () } split /\n/, $listed };
};

# The policies that ship with Perl::Critic itself, by the name a profile uses.
my %CORE_POLICY = map { m{/Perl/Critic/Policy/(.+)[.]pm\z} ? ( ( $1 =~ s{/}{::}gr ) => 1 ) : () } ExtUtils::Installed->new->files('Perl::Critic');

# The plugins, sections and bundles that ship with Pod::Weaver itself.
my %WEAVER_OWN = map { m{/(Pod/Weaver/.+)[.]pm\z} ? ( ( $1 =~ s{/}{::}gr ) => 1 ) : () } ExtUtils::Installed->new->files('Pod::Weaver');

# What the programs that read a distribution's files make of them.  $workspace
# is the directory a run worked in, and the distribution is the one directory
# in it with a dist.ini.
sub check_distribution {
    my ( $label, $case, $workspace ) = @_;

    my @found = grep { -e "$_/dist.ini" } glob("$workspace/*");
    is( scalar @found, 1, "$label: the run left one distribution" ) or return;

    my $copy = tempdir( CLEANUP => 1 );
    system( 'cp', '-a', $found[0], $copy ) == 0 or return fail("$label: copy $found[0]");    ## no critic (logicLAB::ProhibitShellDispatch) -- a tree with its modes and links, which core cannot copy
    my $dist = "$copy/" . basename( $found[0] );

    # The version and the entry in Changes come from git, so the skill has the
    # user commit the scaffold with a Changelog trailer before the first build.
    # A run has no shell to do that with, so the checks do it on the copy.
    my %git = (
        GIT_CONFIG_GLOBAL   => '/dev/null',
        GIT_CONFIG_NOSYSTEM => 1,
        GIT_AUTHOR_NAME     => 'A. Tester',
        GIT_AUTHOR_EMAIL    => 'tester@test.test',
        GIT_COMMITTER_NAME  => 'A. Tester',
        GIT_COMMITTER_EMAIL => 'tester@test.test',
    );
    foreach my $git ( [qw{git init -q}], [qw{git add -A}], [ qw{git commit -q --no-verify --allow-empty -m Scaffold --trailer}, 'Changelog: Initial release' ] ) {
        my ( $said, $status ) = $sandboxed->( $dist, \%git, @$git );
        $status == 0 or return fail("$label: @$git: $said");
    }

    my ( $test, $tested ) = $sandboxed->( $dist, { RELEASE_TESTING => 1, AUTHOR_TESTING => 1 }, qw{dzil test} );
    is( $tested, 0, "$label: RELEASE_TESTING=1 AUTHOR_TESTING=1 dzil test passes" ) or diag( substr( $test, -3000 ) );
    like( $test, qr{^t/author-pod-coverage-more[.]t[ .]+ok$}m, "$label: and runs the test of POD coverage that [Test::Pod::Coverage::More] adds" );
    unlike( $test, qr{^t/author-pod-coverage[.]t\b}m, "$label: in place of the one that [PodCoverageTests] adds" );

    # A sub with a blurb and no POD, for [Blurbs] in weaver.ini to write the POD of.
    make_path("$dist/lib/ZZ");
    spew( "$dist/lib/ZZ/Blurbed.pm", <<'PERL' );
package ZZ::Blurbed;

# ABSTRACT: A module whose one sub has a blurb

use 5.014;
use strict;
use warnings FATAL => 'all';

# Triple a number.
# @param   count  Num  what to triple
# @returns Num  three times the count
sub triple {
    my ($count) = @_;
    return $count * 3;
}

1;
PERL

    my $wants = $CASE{$case} // {};
    my $built = "$dist/zz-build";
    my ( $build, $building ) = $sandboxed->( $dist, {}, qw{dzil build --in}, $built );
    my $woven = -e "$built/lib/ZZ/Blurbed.pm" ? slurp("$built/lib/ZZ/Blurbed.pm") : q{};
    like( $woven, qr/^=head2[ ]triple\(count\)\n\nTriple[ ]a[ ]number[.]$/m, "$label: and the build writes the POD of a sub from its blurb" ) or diag( substr( $build, -2000 ) );
    my $meta = $building == 0 && eval { JSON::PP->new->decode( slurp("$built/META.json") ) };
    ok( $meta, "$label: dzil build writes META.json" ) or diag( substr( $build, -2000 ) );
    is( $meta && $meta->{name},                             $wants->{name}, "$label: which names the distribution" );
    is( $meta && $meta->{prereqs}{runtime}{requires}{perl}, $wants->{perl}, "$label: and requires the perl the case asks for" );    ## no critic (Variables::RequireNoAutovivification) -- core-only, and nothing reads the decoded copy again
  SKIP: {
        skip "$label: no build to look in", 2 unless $meta;
        my @shipped = grep { -e "$built/$_" } qw{CLAUDE.md git-hooks dist.ini weaver.ini prereqs.yml MANIFEST.SKIP .claude .perlcriticrc};
        is_deeply( \@shipped, [], "$label: and leaves the files for development out of the build" );
        ok( -e "$built/Makefile.PL" && -d "$built/lib", "$label: while it keeps Makefile.PL and lib/" );
    }
    remove_tree($built);

    # The template's profile is read as the distribution's is, beside the files
    # that it names, under the names that the scaffold gives them.
    my $template = tempdir( CLEANUP => 1 );
    File::Copy::copy( "$TEMPLATES/" . ( $wants->{profile} // 'perlcriticrc' ), "$template/.perlcriticrc" ) or return fail("$label: copy the template profile: $!");
    foreach my $file (qw{preferred_modules.ini pod_stopwords}) {
        File::Copy::copy( "$TEMPLATES/$file", "$template/.$file" ) or return fail("$label: copy $file: $!");
    }
    my %enabled  = %{ $enabled_in->($dist) };
    my %expected = %{ $enabled_in->($template) };
    ok( scalar keys %enabled, "$label: perlcritic reads the profile" );
    is_deeply( [ sort keys %enabled ], [ sort keys %expected ], "$label: and enables what the $wants->{profile} template enables" );

    my ($deps)    = $sandboxed->( $dist, {}, qw{dzil authordeps} );
    my %authordep = map  { ( $_ => 1 ) } split /\n/, $deps;
    my @missing   = grep { !$CORE_POLICY{$_} && !$authordep{"Perl::Critic::Policy::$_"} } sort keys %enabled;
    is_deeply( \@missing, [], "$label: dzil authordeps names every policy the profile enables that Perl::Critic lacks" );

    # The prefixes are the ones that Pod::Weaver::Config::Assembler expands.
    my %prefix   = ( q{@} => 'Pod::Weaver::PluginBundle::', q{-} => 'Pod::Weaver::Plugin::', q{} => 'Pod::Weaver::Section::' );
    my @sections = map  { m/\A\[\s*([@-]?)(\w+(?:::\w+)*)/ ? "$prefix{$1}$2" : () } split /\n/, slurp("$dist/weaver.ini");
    my @unlisted = grep { !$WEAVER_OWN{$_} && !$authordep{$_} } @sections;
    ok( scalar @sections, "$label: weaver.ini names sections" );
    is_deeply( \@unlisted, [], "$label: and dzil authordeps names every one that Pod::Weaver lacks" );

    spew( "$dist/zz-constant.pl", "use strict;\nuse warnings;\nuse constant LIMIT => 1;\nprint LIMIT;\n" );
    my ($preferred) = $sandboxed->( $dist, {}, qw{perlcritic --profile .perlcriticrc --single-policy PreferredModules --verbose %m\n zz-constant.pl} );
    like( $preferred, qr/Readonly/, "$label: and its profile steers use constant to Readonly" );

    spew( "$dist/zz-carp.pl", "use strict;\nuse warnings;\nuse Carp ();\nCarp::croak(qq{no\\n});\n" );
    my ($carp) = $sandboxed->( $dist, {}, qw{perlcritic --profile .perlcriticrc --single-policy PreferredModules --verbose %m\n zz-carp.pl} );
    like( $carp, qr/\bCarp\b/, "$label: and it reports use Carp" );

    # A method in a map, and a sub before a postfix for.
    spew( "$dist/zz-topic.pl", "use strict;\nuse warnings;\nmy \@names = map { \$_->name } \@ARGV;\nwarn_about(\$_) for \@ARGV;\n" );
    my ($topic) = $sandboxed->( $dist, {}, qw{perlcritic --profile .perlcriticrc --nocolor --single-policy ProhibitCallsWithAliasedTopic --verbose %l\n zz-topic.pl} );
    is( join( q{ }, sort { $a <=> $b } $topic =~ m/^(\d+)$/mg ), '3 4', "$label: and it reports calls while \$_ is the caller's element, in map and before a postfix for" );

    # A nested read with no pragma, then the same read in a block that has it.
    spew( "$dist/zz-autoviv.pl", "use strict;\nuse warnings;\nmy \%h;\nmy \$x = \$h{a}{b};\n{\n    no autovivification;\n    my \$y = \$h{c}{d};\n}\n" );

    # The whole profile, because --single-policy runs a policy that the profile
    # does not enable.
    my ($autoviv) = $sandboxed->( $dist, {}, qw{perlcritic --profile .perlcriticrc --nocolor --verbose %l:%p\n zz-autoviv.pl} );
    is( join( q{ }, $autoviv =~ m/^(\d+):Variables::RequireNoAutovivification$/mg ), '4', "$label: and it reports a nested read only where no autovivification is not in scope" );

    # A countdown from an expression and one between literals, then a range
    # that counts up and a flip-flop, which is not a list at all.
    spew( "$dist/zz-range.pl", "use strict;\nuse warnings;\nmy \$n = \@ARGV;\nmy \@down = ( \$n .. 1 );\nmy \@none = ( 10 .. 1 );\nmy \@up = ( 1 .. \$n );\nprint if 3 .. 5;\n" );
    my ($range) = $sandboxed->( $dist, {}, qw{perlcritic --profile .perlcriticrc --nocolor --verbose %l:%p\n zz-range.pl} );
    is( join( q{ }, $range =~ m/^(\d+):ValuesAndExpressions::ProhibitDescendingRanges$/mg ), '4 5', "$label: and it reports a range that counts down, and not one that counts up or a flip-flop" );

    # A pattern key with a string, a string in a scalar that is matched with,
    # and then the same two written as qr//.
    spew( "$dist/zz-regex-string.pl", "use strict;\nuse warnings;\nmy \%s = ( pattern => '^a+\$' );\nmy \$re = 'b+';\nprint 1 if \$ARGV[0] =~ m/\$re/aa;\nmy \%t = ( pattern => qr/^a+\$/aa );\nmy \$qr = qr/b+/aa;\nprint 1 if \$ARGV[0] =~ \$qr;\n" );
    my ($strings) = $sandboxed->( $dist, {}, qw{perlcritic --profile .perlcriticrc --nocolor --verbose %l:%p\n zz-regex-string.pl} );
    is( join( q{ }, $strings =~ m/^(\d+):RegularExpressions::ProhibitRegexInStrings$/mg ), '3 4', "$label: and it reports a regular expression written as a string, and not one written as qr//" );

    return;
}

# The lists of each case of testing-perl about order: the test that the run
# writes, the package that it tests, and the subs whose order no caller needs
# (bags) and whose order a caller needs (sequences).
my %LISTS = (
    'testing-perl-unordered-list' => { test => 't/Scratch-Account.t', package => 'Scratch::Account', bags => ['limit_names'], sequences => ['steps'] },
);

# Loaded with -MZZReverse=PACKAGE,SUB: once PACKAGE loads, SUB returns its
# list reversed.  An override of require, because FindBin::libs puts lib/
# ahead of any hook in @INC.
my $REVERSE = <<'PERL';
package ZZReverse;
use strict;
use warnings;

sub import {
    my ( undef, $package, $sub ) = @_;
    ( my $file = "$package.pm" ) =~ s{::}{/}g;
    my $reversed;
    no strict 'refs';
    *CORE::GLOBAL::require = sub {
        my ($wanted) = @_;
        my $loaded = CORE::require($wanted);
        if ( !$reversed && $wanted eq $file ) {
            $reversed = 1;
            no warnings 'redefine';
            my $real = \&{"${package}::$sub"};
            *{"${package}::$sub"} = sub { return reverse $real->(@_) };
        }
        return $loaded;
    };
    return;
}

1;
PERL

# Whether the test that a run wrote compares each list as its case needs: it
# must pass with a bag reversed, and fail with a sequence reversed.  $workspace
# is the directory that the run worked in.
sub check_lists {
    my ( $label, $case, $workspace ) = @_;
    my $lists = $LISTS{$case};

    ok( -e "$workspace/$lists->{test}", "$label: the run left $lists->{test}" ) or return;
    my $copy = tempdir( CLEANUP => 1 );
    system( 'cp', '-a', "$workspace/.", $copy ) == 0 or return fail("$label: copy $workspace");    ## no critic (logicLAB::ProhibitShellDispatch) -- a tree with its modes and links, which core cannot copy
    make_path("$copy/zz-lib");
    spew( "$copy/zz-lib/ZZReverse.pm", $REVERSE );

    my ( $said, $status ) = $sandboxed->( $copy, {}, qw{prove -l}, $lists->{test} );
    is( $status, 0, "$label: $lists->{test} passes" ) or return diag($said);

    foreach my $sub ( @{ $lists->{bags} } ) {
        ( $said, $status ) = $sandboxed->( $copy, { PERL5OPT => "-Izz-lib -MZZReverse=$lists->{package},$sub" }, qw{prove -l}, $lists->{test} );
        is( $status, 0, "$label: and passes with $sub() reversed, so it compares that list as a bag" ) or diag($said);
    }
    foreach my $sub ( @{ $lists->{sequences} } ) {
        ( $said, $status ) = $sandboxed->( $copy, { PERL5OPT => "-Izz-lib -MZZReverse=$lists->{package},$sub" }, qw{prove -l}, $lists->{test} );
        isnt( $status, 0, "$label: and fails with $sub() reversed, so it pins the order that its caller needs" ) or diag($said);
    }
    return;
}

if ( my $workspace = $ENV{CHECK_WORKSPACE} ) {
    my $case = $ENV{CHECK_CASE} // 'packaging-perl-modern';
    $LISTS{$case} ? check_lists( $workspace, $case, $workspace ) : check_distribution( $workspace, $case, $workspace );
    done_testing();
    exit 0;
}

plan skip_all => 'Set RELEASE_TESTING to run the evals; each run is a paid Claude session' unless $ENV{RELEASE_TESTING};

my $ROOT = "$FindBin::Bin/..";
chdir $ROOT or die "$ROOT: $!";

# Three runs of each case, with no baseline arm: what is checked is what the
# skill produced, not how much it adds over no plugin at all.
my $RUNS = $ENV{EVAL_RUNS} // 3;
die "EVAL_RUNS must be a whole number above 0, not $RUNS\n" unless $RUNS =~ m{ \A [1-9] \d* \z };
my $THRESHOLD = '0.9';
my $COST_CAP  = 20;
my @TOOLS     = qw{Write Edit Bash};

# Each plugin that a case loads beside this one: the directory under
# .eval-plugins that its case.yaml names, and the name it is installed under.
my %EVAL_PLUGIN = ( 'simple-english' => 'simple-english@simple-english' );

# How many tests have failed so far.
sub failures {
    return scalar grep { !$_ } Test::More->builder->summary;
}

# The path that a shell runs for a program of this name, or undef when it is
# not on the PATH.
sub on_path {
    my ($program) = @_;
    my ($dir)     = grep { -x "$_/$program" } split /:/, $ENV{PATH} // q{};    ## no critic (ValuesAndExpressions::ProhibitFiletest_rwxRWX) -- the mode bit is how a shell finds a program on PATH
    return defined $dir ? "$dir/$program" : undef;
}

my $CLAUDE = on_path(q{claude});
plan skip_all => q{claude is not on the PATH} unless $CLAUDE;

my $output = sub {
    my (@cmd) = @_;
    open( my $fh, '-|', @cmd ) or die "@cmd: $!";                              ## no critic (ProhibitPipeOpen) -- core-only, and what the command printed is the point
    local $/ = undef;
    my $text = <$fh>;
    close($fh);                                                                ## no critic (InputOutput::RequireCheckedSyscalls) -- false for any nonzero exit, which this returns
    return ( $text // q{}, $? >> 8 );
};

my ($tag) = $output->( qw{git describe --tags --match}, 'perl-slop--v*', '--abbrev=0' );
chomp $tag;

# Longest first, so that a case goes to the longest skill name that it starts with.
my @skills = reverse sort { length $a <=> length $b } map { s{\Askills/}{}r } grep { -d } glob('skills/*');

# Each case, by the skill that it belongs to.
my %cases_of;
foreach my $case ( sort grep { -e "evals/$_/prompt.md" } map { s{\Aevals/}{}r } glob('evals/*') ) {
    my ($skill) = grep { index( $case, "$_-" ) == 0 } @skills;
    ok( defined $skill, "evals/$case is named after the skill it tests" ) or next;
    push @{ $cases_of{$skill} }, $case;
}

my @changed;
foreach my $skill ( sort keys %cases_of ) {
    my @paths = ( "skills/$skill", map { "evals/$_" } @{ $cases_of{$skill} } );
    push @changed, $skill if $tag eq q{} || ( $output->( qw{git diff --quiet}, $tag, '--', @paths ) )[1] != 0;
}

my $ONLY = $ENV{EVAL_CASE};
if ( defined $ONLY ) {
    my ($skill) = grep {
        grep { $_ eq $ONLY }
          @{ $cases_of{$_} }
    } sort keys %cases_of;
    ok( defined $skill, "EVAL_CASE names a case in evals/: $ONLY" ) or do {
        done_testing();
        exit 1;
    };
    @changed = ($skill);
}

if ( !@changed ) {
    note("No skill with evals changed since $tag");
    done_testing();
    exit 0;
}
note( 'Changed since ' . ( $tag ne q{} ? $tag : 'the start' ) . ": @changed" );

# The same namespaces that the sandbox of a run asks for.  Without them every
# shell command of a run fails, and the case is graded on what Write could do.
my $sandbox = system(qw{bwrap --ro-bind / / --dev /dev --unshare-net true}) == 0;
ok( $sandbox, 'bwrap can make the namespaces that the sandbox of a run needs' ) or do {
    diag('Run scripts/setup-eval-sandbox, then run this again.');
    done_testing();
    exit 1;
};

# The sandbox of a run carries its network through socat, and refuses to start without it.
ok( on_path(q{socat}), 'socat is on the PATH, so the sandbox of a run can start' ) or do {
    diag('Run scripts/setup-eval-sandbox, then run this again.');
    done_testing();
    exit 1;
};

my $installed = eval {
    my $config = $ENV{CLAUDE_CONFIG_DIR} // "$ENV{HOME}/.claude";
    JSON::PP->new->decode( slurp("$config/plugins/installed_plugins.json") )->{plugins};
} // {};
foreach my $dir ( sort keys %EVAL_PLUGIN ) {
    my ($install) = map { $_->{installPath} } @{ $installed->{ $EVAL_PLUGIN{$dir} } // [] };
    ok( $install && -d $install, "$EVAL_PLUGIN{$dir} is installed, so a case can load it" ) or next;
    remove_tree(".eval-plugins/$dir");
    mkdir '.eval-plugins';
    is( system( 'cp', '-a', $install, ".eval-plugins/$dir" ), 0, "and it is copied to .eval-plugins/$dir" );
}

# Outside /tmp, which the sandbox of a run denies.  The name is short because
# the TMPDIR of a run, which is 25 characters longer, must stay within 74: the
# sandbox makes its bridge sockets there, and a socket path has a length limit.
my $RUN_TMP = ( $ENV{XDG_CACHE_HOME} || "$ENV{HOME}/.cache" ) . '/pse';
mkdir( dirname($RUN_TMP) );
mkdir($RUN_TMP);
ok( -d $RUN_TMP,            "the runs are made under $RUN_TMP" );
ok( length($RUN_TMP) <= 49, "$RUN_TMP is short enough for the bridge sockets of the sandbox of a run" ) or do {
    diag('Set XDG_CACHE_HOME to a shorter directory outside /tmp, then run this again.');
    done_testing();
    exit 1;
};

# The paths that the sandbox of a run lets it write, but also denies, which
# leaves them read-only.
sub denied_writes {
    my ($root)   = @_;
    my $settings = eval { JSON::PP->new->decode( slurp("$root/config/settings.json") ) } // return ['the settings of the run cannot be read'];
    my $fs       = $settings->{sandbox}{filesystem}                                      // {};                                                  ## no critic (Variables::RequireNoAutovivification) -- core-only, and nothing reads the decoded copy again
    my @deny     = map { s{\A//}{/}r } @{ $fs->{denyWrite}  // [] };
    my @allow    = map { s{\A//}{/}r } @{ $fs->{allowWrite} // [] };
    return [
        grep {
            my $allow = $_;
            grep { $allow eq $_ || index( $allow, "$_/" ) == 0 } @deny
        } @allow
    ];
}

# claude plugin eval refuses a case that grants Bash while ~/.ssh holds a
# symbolic link, such as a link to the socket of an agent.  An empty tmpfs over
# it also hides the keys from the runs.
my @HIDE_SSH = -d "$ENV{HOME}/.ssh" ? ( qw{bwrap --dev-bind / / --die-with-parent --tmpfs}, "$ENV{HOME}/.ssh", '--' ) : ();

# The private copy of claude that the eval and its runs use.  A copy, not a
# link, so that nothing that writes the installed file can reach it.  The copy
# can still catch a reinstall half done, so it must answer --version.
my $PRIVATE_BIN = tempdir( 'claude-XXXXXX', DIR => $RUN_TMP, CLEANUP => 1 );
my $PRIVATE     = "$PRIVATE_BIN/claude";
my ( $version, $broken ) = File::Copy::cp( $CLAUDE, $PRIVATE ) ? $output->( $PRIVATE, '--version' ) : ( q{}, 1 );
chomp $version;
ok( !$broken && $version ne q{}, "the runs use a private copy of $CLAUDE, which runs" ) or do {
    diag("Copy $CLAUDE to $PRIVATE, and run it with --version: $!");
    done_testing();
    exit 1;
};
note("The runs use claude $version");

foreach my $skill (@changed) {
    my $json = tempdir( CLEANUP => 1 ) . '/result.json';

    # Standard input closed: a claude child that can read a terminal can wait
    # on it.  Each argument is its own word, so no shell sees the glob.
    my $status = do {
        open( my $saved, '<&', \*STDIN )     or die "dup STDIN: $!";    ## no critic (InputOutput::RequireBriefOpen) -- held while the child runs, to give STDIN back after it
        open( STDIN,     '<',  '/dev/null' ) or die "/dev/null: $!";
        local $ENV{TMPDIR}              = $RUN_TMP;
        local $ENV{DISABLE_AUTOUPDATER} = 1;
        local $ENV{PATH}                = "$PRIVATE_BIN:$ENV{PATH}";
        system(                                                         ## no critic (logicLAB::ProhibitShellDispatch) -- the eval is a run of claude
            @HIDE_SSH,
            $PRIVATE,         qw{plugin eval .}, '--case',                                          $ONLY // "$skill-*",
            '--runs',         $RUNS,             qw{--ablation none --threshold},                   $THRESHOLD,
            '--max-cost-usd', $COST_CAP,         qw{--trust-plugin --no-publish --scaffold --json}, $json,
            qw{--keep-temp --allow-tools}, @TOOLS,
        );
        open( STDIN, '<&', $saved ) or die "restore STDIN: $!";
        $? >> 8;
    };

    my $result = eval { JSON::PP->new->decode( slurp($json) ) };
    ok( $result, "$skill: the eval wrote its result" ) or do { diag $@; next };

    foreach my $case ( @{ $result->{cases} // [] } ) {
        my $score = $case->{aggregates}{score} // 0;    ## no critic (Variables::RequireNoAutovivification) -- core-only, and nothing reads the decoded copy again
        cmp_ok( $score, '>=', $THRESHOLD, "$skill: $case->{name} scores at least $THRESHOLD" ) or do {
            foreach my $run ( @{ $case->{arms}{with} // [] } ) {
                diag("run error: $run->{error}") if $run->{error};
                foreach my $grader ( grep { !$_->{passed} } @{ $run->{graders} // [] } ) {
                    diag("failed: $grader->{name}");
                    diag( judge_report( $case->{name}, $grader ) ) if $grader->{judgeVotes};
                }
            }
        };
    }
    is( $status, 0, "$skill: claude plugin eval passed, and no run was cut short" ) or do {
        diag( $result->{partial} ? "partial: $result->{partialReason}" : 'see the cases above' );

        # The result is the only record of the file that each judge saw, in
        # the evidence of its grader.
        my ( undef, $kept ) = File::Temp::tempfile( "result-$skill-XXXXXX", DIR => $RUN_TMP, SUFFIX => '.json' );
        File::Copy::copy( $json, $kept ) or die "$kept: $!\n";
        diag("The result is kept at $kept");
    };

    # Each run's directory is two above its trace.  A kept one is read-only,
    # with the home of the run sealed, so it is opened before it is read, and
    # removed after, since nothing else will.
    foreach my $case ( @{ $result->{cases} // [] } ) {
        my $n = 0;
        foreach my $run ( @{ $case->{arms}{with} // [] } ) {
            $n++;
            my $label = "$case->{name} run $n";

            # Named as --keep-temp names it, so that nothing else is removed.
            my $root = dirname( dirname( $run->{tracePath} // q{} ) );
            ok( basename($root) =~ m{\Aclaude-eval-\w+\z} && -d $root, "$label: its directory was kept" )
              or do { diag( 'trace: ' . ( $run->{tracePath} // 'none' ) ); next };

            chmod 0700, $root, "$root/sealed";
            my $failed_before = failures();
            is_deeply( denied_writes($root), [], "$label: its sandbox let its shell write where the run worked" );
            check_distribution( $label, $case->{name}, "$root/sealed/home/cwd" ) if $skill eq 'packaging-perl';
            check_lists( $label, $case->{name}, "$root/sealed/home/cwd" )        if $LISTS{ $case->{name} };

            system( qw{chmod -R u+rwX}, $root );    ## no critic (logicLAB::ProhibitShellDispatch) -- core has no chmod of a tree
            if ( !$run->{passed} || $run->{error} || failures() > $failed_before ) {
                diag("$label: failed, so its directory is kept at $root, with the trace at $run->{tracePath}");
                next;
            }
            remove_tree($root);
        }
    }
}

done_testing();
