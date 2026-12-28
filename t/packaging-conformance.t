#!/usr/bin/env perl
use 5.014;
use strict;
use warnings FATAL => 'all';
use re '/aasx';

=head1 NAME

t/packaging-conformance.t - the flavors that scaffold a distribution from the
C<packaging-perl> templates

=head1 DESCRIPTION

The skill scaffolds a distribution with C<conformance update>, which reads the
flavors in F<skills/packaging-perl/conformance>.  So this runs Dist::Conformance
on them, in an empty repository, and asserts on what it wrote: every template,
under the name the skill gives it, with every placeholder filled in, and the
hooks installed.

It skips where Dist::Conformance is not installed.

=cut

use Test::More;
use File::Temp qw{tempdir};
use FindBin;
use File::Glob    ();
use Capture::Tiny ();

BEGIN {
    eval { require Dist::Conformance;                        1 } or plan skip_all => 'Dist::Conformance is not installed';
    eval { require Dist::Conformance::Check::SystemPackages; 1 } or plan skip_all => 'Dist::Conformance is too old to have the check SystemPackages, which the flavors run';
    eval { require Dist::Conformance::Check::RefusedIniKeys; 1 } or plan skip_all => 'Dist::Conformance is too old to have the check RefusedIniKeys, which the flavors run';
    eval { require Dist::Conformance::Check::DistIni;        1 } or plan skip_all => 'Dist::Conformance is too old to have the check DistIni, which the flavors run';
    eval { require Dist::Conformance::Check::FileLines;      1 } or plan skip_all => 'Dist::Conformance is too old to have the check FileLines, which the flavors run';
    eval { require Dist::Conformance::Check::FileTemplate;   1 } or plan skip_all => 'Dist::Conformance is too old to have the check FileTemplate, which the flavors run';
    Dist::Conformance::Check::SystemPackages->config_schema->{properties}{template} or plan skip_all => 'Dist::Conformance is too old for the template of SystemPackages, which the flavors give';
}

my $ROOT      = "$FindBin::Bin/..";
my $TEMPLATES = "$ROOT/skills/packaging-perl/templates";

my %VARIABLES = (
    DIST             => 'Foo-Bar',
    AUTHOR_NAME      => 'A. Tester',
    AUTHOR_EMAIL     => 'tester@test.test',
    COPYRIGHT_HOLDER => 'Test Co',
    YEAR             => '2026',
    CPAN_ID          => 'TESTER',
);

# Where the scaffold puts each template, whichever flavor it is.
my %WRITES = (
    'dist.ini'              => 'dist.ini',
    'weaver.ini'            => 'weaver.ini',
    'Changes'               => 'Changes',
    'prereqs.yml'           => 'prereqs.yml',
    'MANIFEST.SKIP'         => 'MANIFEST.SKIP',
    'LICENSE'               => 'LICENSE',
    'perltidyrc'            => '.perltidyrc',
    'preferred_modules.ini' => '.preferred_modules.ini',
    'pod_stopwords'         => '.pod_stopwords',
    'gitignore'             => '.gitignore',
    'mailmap'               => '.mailmap',
    'pre-commit'            => 'git-hooks/pre-commit',
    'post-commit'           => 'git-hooks/post-commit',
    'post-merge'            => 'git-hooks/post-merge',
    'post-rewrite'          => 'git-hooks/post-rewrite',
    'refresh-coverage'      => 'git-hooks/refresh-coverage',
    'tests-covering-map.pl' => '.tests-covering-map.pl',
    'AGENTS.md'             => 'AGENTS.md',
    'CLAUDE.md'             => 'CLAUDE.md',
    'perl-slop.json'        => '.perl-slop.json',
    'metamerge.yml'         => 'metamerge.yml',
);

my %FLAVOR = (
    'troglodyne-5.040'  => { floor => '5.040', profile => 'perlcriticrc' },
    'troglodyne-compat' => { floor => '5.014', profile => 'perlcriticrc.compat' },
);

sub slurp {
    my ($path) = @_;
    open( my $fh, '<', $path ) or die "$path: $!";
    local $/ = undef;
    my $text = <$fh>;
    close($fh) or die "$path: $!";
    return $text;
}

sub spew {
    my ( $path, $text ) = @_;
    open( my $fh, '>', $path ) or die "$path: $!";
    print {$fh} $text;
    close($fh) or die "$path: $!";
    return;
}

# An empty repository whose .conformance.yml names $flavor and %variables, read
# as a distribution reads it, with the standards of this checkout.
sub repository {
    my ( $flavor, %variables ) = @_;
    my $repo = tempdir( CLEANUP => 1 );
    system( qw{git init -q}, $repo ) == 0 or die "git init failed\n";    ## no critic (logicLAB::ProhibitShellDispatch) -- Dist::Conformance runs in a git repository, and git makes one
    spew(
        "$repo/.conformance.yml",
        join "\n",
        "flavor: $flavor",
        'source:',
        '  git: https://github.com/Troglodyne-Internet-Widgets/perl-slop-plugin.git',
        '  path: skills/packaging-perl',
        'variables:',
        ( map { "  $_: '$variables{$_}'" } sort keys %variables ),
        q{}
    );
    return $repo;
}

sub conformance {
    my ($repo) = @_;
    return Dist::Conformance->new( root => $repo, standards => $ROOT, offline => 1 );
}

# The hooks that git would set point a git inside this test at the repository
# being committed to.
my @local = split /\n/, `git rev-parse --local-env-vars`;    ## no critic (ProhibitShellDispatch) -- git is what names them
local @ENV{@local};
delete @ENV{@local};

my %written;
foreach my $flavor ( sort keys %FLAVOR ) {
    subtest "$flavor scaffolds a distribution" => sub {
        my $want = $FLAVOR{$flavor};
        my $repo = repository( $flavor, %VARIABLES );
        my $plan = conformance($repo)->update;

        my @manual = map { @{ $_->{manual} } } @$plan;
        is_deeply( \@manual, [], 'and leaves nothing for a person' ) or diag( explain \@manual );

        my %vars = ( %VARIABLES, PERL_FLOOR => $want->{floor}, VERSION => '0.001' );
        foreach my $template ( sort( keys %WRITES ), $want->{profile} ) {
            my $path = $WRITES{$template} // '.perlcriticrc';
            ( my $expected = slurp("$TEMPLATES/$template") ) =~ s/\{\{(\w+)\}\}/$vars{$1} \/\/ "{{$1}}"/ge;
            ok( -e "$repo/$path", "$path is written" ) or next;
            is( slurp("$repo/$path"), $expected, "$path is $template with its placeholders filled in" );
            $written{$template} = 1;
        }
        like( slurp("$repo/prereqs.yml"), qr/^\s+perl:\s*'\Q$want->{floor}\E'$/m, "prereqs.yml requires perl $want->{floor}" );

        foreach my $hook (qw{pre-commit post-commit post-merge post-rewrite refresh-coverage}) {
            ok( -x "$repo/git-hooks/$hook", "git-hooks/$hook is executable" );    ## no critic (ValuesAndExpressions::ProhibitFiletest_rwxRWX) -- the mode bit is what git asks of a hook, and what the flavor must set
            is( slurp("$repo/.git/hooks/$hook"), slurp("$repo/git-hooks/$hook"), "and installed in .git/hooks" );
        }

        my @failed = grep { $_->{status} ne 'pass' } @{ conformance($repo)->check };
        is_deeply( \@failed, [], 'conformance check passes the scaffold' ) or diag( explain \@failed );

        my @again = map { @{ $_->{changes} } } @{ conformance($repo)->update };
        is_deeply( \@again, [], 'and a second update changes nothing' ) or diag( explain \@again );
    };
}

# A distribution scaffolded before the template existed gets it from the next
# update, as it got prereqs.yml, and keeps a copy that it changed.
subtest 'an update gives MANIFEST.SKIP to a distribution without one' => sub {
    my $repo = repository( 'troglodyne-compat', %VARIABLES );
    conformance($repo)->update;
    unlink "$repo/MANIFEST.SKIP" or die "$repo/MANIFEST.SKIP: $!";

    my ($before) = grep { $_->{check} eq 'Distribution' } @{ conformance($repo)->check };
    is( $before->{status}, 'fail', 'check fails the distribution' );
    like( $before->{detail}, qr/MANIFEST[.]SKIP/, 'and names the file' ) or diag( explain $before );

    conformance($repo)->update;
    is( slurp("$repo/MANIFEST.SKIP"), slurp("$TEMPLATES/MANIFEST.SKIP"), 'update writes it from the template' );

    spew( "$repo/MANIFEST.SKIP", "^local-notes/\n" );
    conformance($repo)->update;
    is( slurp("$repo/MANIFEST.SKIP"), "^local-notes/\n", 'and leaves a copy that the distribution changed' );
};

# A .gitignore is the repository's own, so the update adds the line and keeps
# the rest.
subtest 'an update gives .claude/worktrees/ to a .gitignore without it' => sub {
    my $repo = repository( 'troglodyne-compat', %VARIABLES );
    conformance($repo)->update;
    spew( "$repo/.gitignore", "*.swp\n/local-notes/\n" );

    my ($before) = grep { $_->{check} eq 'GitIgnore' } @{ conformance($repo)->check };
    is( $before->{status}, 'fail', 'check fails the distribution' );
    like( $before->{detail}, qr{[.]claude/worktrees/}, 'and names the line' ) or diag( explain $before );

    conformance($repo)->update;
    my $text = slurp("$repo/.gitignore");
    like( $text, qr{\A[*][.]swp\n/local-notes/\n}, 'update keeps what the file had' );
    like( $text, qr{^[.]claude/worktrees/$}m,      'and adds the line' );

    my @again = map { @{ $_->{changes} } } @{ conformance($repo)->update };
    is_deeply( \@again, [], 'and a second update changes nothing' ) or diag( explain \@again );
};

# Claude Code reads CLAUDE.md and not AGENTS.md.  An older distribution has a
# CLAUDE.md with its instructions in it, and that text must reach AGENTS.md
# before the import replaces it.
subtest 'a CLAUDE.md that does not only import AGENTS.md fails, and the update keeps it' => sub {
    my $repo = repository( 'troglodyne-compat', %VARIABLES );
    conformance($repo)->update;
    is( slurp("$repo/CLAUDE.md"), "\@AGENTS.md\n", 'the scaffold imports AGENTS.md' );

    spew( "$repo/CLAUDE.md", "# CLAUDE.md\n\nThe instructions of Foo-Bar.\n" );
    my ($before) = grep { $_->{check} eq 'ClaudeImport' } @{ conformance($repo)->check };
    is( $before->{status}, 'fail', 'check fails a CLAUDE.md with the instructions in it' );
    like( $before->{detail}, qr/CLAUDE[.]md/, 'and names the file' ) or diag( explain $before );

    my ($plan) = grep { $_->{check} eq 'ClaudeImport' } @{ conformance($repo)->update };
    is( slurp("$repo/CLAUDE.md"), "# CLAUDE.md\n\nThe instructions of Foo-Bar.\n", 'update keeps what it says' );
    like( join( "\n", @{ $plan->{manual} } ), qr/CLAUDE[.]md/, 'and tells a person to move it' ) or diag( explain $plan );
};

subtest 'every template is scaffolded by a flavor' => sub {
    my @templates = sort map { s{\A.*/}{}r } grep { !-d } File::Glob::bsd_glob("$TEMPLATES/*");
    is_deeply( [ grep { !$written{$_} } @templates ], [], 'no template is left for a person to copy' );
};

# skill-gates.pl ignores a key that it does not read, so a misspelled gate
# turns the rule off without a word.  The flavor's schema is what catches it.
subtest '.perl-slop.json holds only what the hooks read' => sub {
    my $repo          = repository( 'troglodyne-5.040', %VARIABLES );
    my $config_status = sub {
        my ($json) = @_;
        spew( "$repo/.perl-slop.json", $json );
        my ($result) = grep { $_->{check} eq 'SkillGates' } @{ conformance($repo)->check };
        return $result->{status};
    };

    is( $config_status->('{"before_edit":{"lib/**":["writing-recipes"]},"before_commit":{"templates/**":["provisioning-recipes"]}}'), 'pass', 'the example of the README passes' );
    is( $config_status->('{"before_edit":{"lib/**":"writing-recipes"}}'),                                                             'pass', 'and so does one skill without a list, which the hook also reads' );
    is( $config_status->('{"before_commit":{"docs/**":["simple-english:simple-english"]}}'),                                          'pass', 'and a skill of another plugin, by its full name' );
    is( $config_status->('{"before_comit":{"lib/**":["x"]}}'),                                                                        'fail', 'a misspelled gate fails' );
    is( $config_status->('{"before_edit":["writing-recipes"]}'),                                                                      'fail', 'and so does a gate that is not a map of globs' );
    is( $config_status->('{"before_edit":{"lib/**":[{"name":"x"}]}}'),                                                                'fail', 'or a skill that is not a name' );
    is( $config_status->('{"before_edit":'),                                                                                          'fail', 'or a file that is not JSON' );
};

# [GithubMeta] takes the account from the origin remote, and user overrides it,
# so the metadata of a repository that moved names the old account.
subtest 'dist.ini lets [GithubMeta] take the account from the remote' => sub {
    my $repo   = repository( 'troglodyne-5.040', %VARIABLES );
    my $result = sub {
        my ($ini) = @_;
        spew( "$repo/dist.ini", $ini );
        my ($check) = grep { $_->{check} eq 'GithubMetaFromRemote' } @{ conformance($repo)->check };
        return $check;
    };

    is( $result->("name = Foo-Bar\n[GithubMeta]\nissues = 1\n")->{status}, 'pass', 'a [GithubMeta] without user passes' );
    my $user = $result->("name = Foo-Bar\n[GithubMeta]\nissues = 1\nuser = someone\n");
    is( $user->{status}, 'fail', 'and one with user fails' );
    my $why = 'user in [GithubMeta], which overrides the account in the URL of the origin remote';
    like( $user->{detail}, qr/\Q$why\E/, 'and says why' );
    is( $result->("[GithubMeta / Meta]\nuser = someone\n")->{status}, 'fail', 'and so does a [GithubMeta] with a name of its own' );
    is( $result->("[Run::Test]\nrun = a\nrun = b\n")->{status},       'pass', 'a dist.ini without [GithubMeta] passes' );

    $result->("name = Foo-Bar\n; the metadata\n[GithubMeta]\nissues = 1\nuser = someone\nhomepage = https://test.test/\n");
    my ($update) = grep { $_->{check} eq 'GithubMetaFromRemote' } @{ conformance($repo)->update };
    is_deeply( $update->{manual}, [], 'update leaves nothing for a person' ) or diag( explain $update );
    unlike( slurp("$repo/dist.ini"), qr/^\s*user\s*=/m, 'and dist.ini sets no user' );
};

# dist.ini is the template with the overrides.  A dist.ini made from an older
# template, or edited by hand, fails, and update writes the template.
subtest 'dist.ini is the template with the overrides, and update brings it back' => sub {
    my $repo  = repository( 'troglodyne-5.040', %VARIABLES );
    my $check = sub {
        my ($result) = grep { $_->{check} eq 'DistIni' } @{ conformance($repo)->check };
        return $result;
    };
    conformance($repo)->update;
    is( $check->()->{status}, 'pass', 'the dist.ini that update writes passes' );

    my $template = slurp("$repo/dist.ini");
    my ( $module, $version ) = $template =~ m/^;\ authordep\ (Pod::Weaver::Section::Blurbs)\ =\ (\S+)$/m or return fail('the template asks for Blurbs at a version');
    spew( "$repo/dist.ini", "version = 0.001\n" . $template =~ s/^(;\ authordep\ \Q$module\E\ =\ )\S+$/${1}0.001/mr =~ s/^\[Git::NextVersion\]\n//mr );
    my $old = $check->();
    is( $old->{status}, 'fail', 'one with a version of its own and an older authordep fails' );
    like( $old->{detail}, qr/\Q$module\E\ 0[.]001,\ not\ \Q$version\E/, 'and names the authordep and both versions' );
    like( $old->{detail}, qr/before\ the\ first\ section/,              'and the key before the first section' );
    conformance($repo)->update;
    is( slurp("$repo/dist.ini"), $template, 'and update writes the template again' );
};

# A policy that the compat template dropped stays in every profile made before,
# because the check leaves a distribution its own policies.  Only the flavor's
# list of retired policies takes it out.
subtest 'the compat flavor takes out ProhibitUnderscorePrivateSubs, and the strict one keeps it' => sub {
    plan skip_all => 'Dist::Conformance is too old to retire a policy' unless eval { Dist::Conformance->VERSION('0.005'); 1 };

    my $old = "[Subroutines::ProhibitUnderscorePrivateSubs]\n";
    my %result;
    foreach my $flavor ( sort keys %FLAVOR ) {
        my $repo = repository( $flavor, %VARIABLES );
        conformance($repo)->update;
        spew( "$repo/.perlcriticrc", $old . slurp("$repo/.perlcriticrc") ) unless slurp("$repo/.perlcriticrc") =~ m/^\Q$old\E/m;

        my ($check) = grep { $_->{check} eq 'CriticProfile' } @{ conformance($repo)->check };
        conformance($repo)->update;
        $result{$flavor} = [ $check->{status}, scalar( slurp("$repo/.perlcriticrc") =~ m/^\Q$old\E/m ) ? 'kept' : 'removed' ];
    }

    is_deeply( $result{'troglodyne-compat'}, [qw{fail removed}], 'a compat profile that still enables it fails, and the update removes it' );
    is_deeply( $result{'troglodyne-5.040'},  [qw{pass kept}],    'while the strict template still enables it, so the strict profile keeps it' );
};

# An install rewrites #!perl to the path of the perl that has the modules, and
# leaves env perl to the PATH of whoever starts the program.
subtest 'the profile requires #!perl, unless the repository overrides it' => sub {
    plan skip_all => 'Dist::Conformance is too old to write a profile with overrides' unless Dist::Conformance::Check->can('adopt');

    foreach my $flavor ( sort keys %FLAVOR ) {
        my $repo = repository( $flavor, %VARIABLES );
        conformance($repo)->update;
        like( slurp("$repo/.perlcriticrc"), qr/^\[logicLAB::RequireSheBang\]\nformats[ ]=[ ]\#!perl\n/m, "$flavor: the profile accepts only #!perl" );
    }

    my $repo = repository( 'troglodyne-5.040', %VARIABLES );
    spew( "$repo/.conformance.yml", slurp("$repo/.conformance.yml") . "checks:\n  CriticProfile:\n    overrides:\n      logicLAB::RequireSheBang:\n        formats: '#!/usr/bin/env perl'\n" );
    conformance($repo)->update;
    my $env_perl = qr{\#!/usr/bin/env[ ]perl};
    like( slurp("$repo/.perlcriticrc"), qr/^\[logicLAB::RequireSheBang\]\nformats[ ]=[ ]$env_perl\n/m, 'and one that overrides its formats accepts env perl' );
    my @failed = grep { $_->{status} ne 'pass' } @{ conformance($repo)->check };
    is_deeply( \@failed, [], 'and passes' ) or diag( explain \@failed );
};

# The gates are only as good as what the hook makes of them, and a gate on a
# skill whose plugin a clone cannot install refuses every edit it covers.
subtest 'the scaffold gates its prose' => sub {
    require_ok("$ROOT/hooks/skill-gates.pl");
    my $repo = repository( 'troglodyne-5.040', %VARIABLES );
    conformance($repo)->update;

    foreach my $path (qw{README.md docs/guide.md lib/Foo/Bar.pod Changes}) {
        is_deeply( [ PerlSlop::SkillGates::configured( $repo, 'before_edit', $path ) ], ['simple-english:simple-english'], "an edit of $path needs simple-english" );
    }
    foreach my $path (qw{lib/Foo/Bar.pm t/basic.t dist.ini}) {
        is_deeply( [ PerlSlop::SkillGates::configured( $repo, 'before_edit', $path ) ], [], "an edit of $path does not" );
    }
};

# CPAN has no field for a package of the operating system, so a distribution
# declares them in metamerge.yml, and the flavor checks the declaration.
my $ASPELL = "  aspell: { deb: aspell }\n  aspell-en: { deb: aspell-en }\n";
subtest 'metamerge.yml declares system packages that a packager can install' => sub {
    my $repo   = repository( 'troglodyne-5.040', %VARIABLES );
    my $status = sub {
        my ($yaml) = @_;
        if ( defined $yaml ) { spew( "$repo/metamerge.yml", $yaml ) }
        else                 { unlink "$repo/metamerge.yml" }
        my ($result) = grep { $_->{check} eq 'SystemPackages' } @{ conformance($repo)->check };
        return $result->{status};
    };

    is( $status->(undef),                                                                                                                                                                                                                                                                                                   'fail', 'a distribution that declares nothing fails, because it needs aspell' );
    is( $status->("x_system_packages:\n  aspell: { deb: aspell }\n"),                                                                                                                                                                                                                                                       'fail', 'and so does one that declares aspell without its dictionary' );
    is( $status->("x_system_packages:\n$ASPELL"),                                                                                                                                                                                                                                                                           'pass', 'one that declares aspell and its dictionary passes' );
    is( $status->("x_system_packages:\n$ASPELL  ffmpeg:\n    deb: ffmpeg\n    test: ffmpeg -version\n"),                                                                                                                                                                                                                    'pass', 'and so does one that declares a dependency and its test too' );
    is( $status->("x_system_packages:\n$ASPELL  Ssl:\n    deb: { name: libssl3, ubuntu/24.04: libssl3t64, debian/13: ~ }\n"),                                                                                                                                                                                               'pass', 'and one that names a package for a release, or none' );
    is( $status->("x_system_packages:\n$ASPELL  ffmpeg:\n    deb: { name: ffmpeg, source: jellyfin }\nx_system_sources:\n  deb:\n    - { name: jellyfin, uri: 'https://repo.test.test', suites: [stable], components: [main], key: 'https://repo.test.test/k', fingerprint: 0123456789ABCDEF0123456789ABCDEF01234567 }\n"), 'pass', 'and one whose package comes from an archive' );
    is( $status->("x_system_packages:\n$ASPELL  ffmpeg:\n    deb: { name: ffmpeg, source: jellyfin }\nx_system_sources:\n  deb:\n    - { name: jellyfin, uri: 'https://repo.test.test', suites: [stable], components: [main], key: 'https://repo.test.test/k' }\n"),                                                        'fail', 'a source without the fingerprint of its key fails' );
    is( $status->("x_system_packages:\n$ASPELL  ffmpeg:\n    deb: { name: ffmpeg, source: jellyfin }\n"),                                                                                                                                                                                                                   'fail', 'and so does a source that is not declared' );
    is( $status->("x_system_packages:\n$ASPELL  ffmpeg: { deb: ffmpeg- }\n"),                                                                                                                                                                                                                                               'fail', 'a deb name that apt reads as a removal fails' );
    is( $status->("x_system_packages:\n$ASPELL  ffmpeg: { Deb: ffmpeg }\n"),                                                                                                                                                                                                                                                'fail', 'and so does a key that is not the name of a packager' );
};

# Documentation::PodSpelling turns itself off where aspell is not installed,
# so every distribution declares it, and an older one gets it from an update.
subtest 'an update adds aspell to a metamerge.yml without it, and keeps what it declares' => sub {
    my $repo = repository( 'troglodyne-compat', %VARIABLES );
    spew( "$repo/metamerge.yml", "x_system_packages:\n  aspell: { deb: aspell, rpm: my-aspell }\n  ffmpeg: { deb: ffmpeg }\n" );
    conformance($repo)->update;

    my $declared = Dist::Conformance::Check::SystemPackages->declared($repo);
    is_deeply( $declared->{packages}{'aspell-en'}, { deb => 'aspell-en', rpm => 'aspell-en', test => 'aspell --lang=en_US -a' }, 'the dictionary of aspell is added' );
    is_deeply( $declared->{packages}{aspell},      { deb => 'aspell', rpm => 'my-aspell' },                                      'the entry that the distribution has for aspell is its own' );
    is_deeply( $declared->{packages}{ffmpeg},      { deb => 'ffmpeg' },                                                          'and its other packages stay' );
    my ($result) = grep { $_->{check} eq 'SystemPackages' } @{ conformance($repo)->check };
    is( $result->{status}, 'pass', 'and the check passes it' ) or diag( explain $result );
};

# The template is what every scaffold and every update declares, so it has to
# resolve on each packager that a host of a distribution can have.
subtest 'the template gives aspell and its dictionary on each packager' => sub {
    my $declared = Dist::Conformance::Check::SystemPackages->declared($TEMPLATES);
    foreach my $host ( [ deb => ubuntu => '24.04' ], [ deb => debian => '13' ], [ rpm => fedora => '43' ], [ rpm => rhel => '9' ] ) {
        my ( $packager, $distro, $release ) = @$host;
        my $resolved = Dist::Conformance::Check::SystemPackages->resolve( $declared, packager => $packager, distro => $distro, release => $release );
        is_deeply( $resolved->{unresolved}, [],                     "$distro/$release resolves every dependency" );
        is_deeply( $resolved->{packages},   [qw{aspell aspell-en}], "and installs aspell and aspell-en" );
    }

    my ($aspell) = grep { -x "$_/aspell" } split m/:/, $ENV{PATH} // q{};    ## no critic (ValuesAndExpressions::ProhibitFiletest_rwxRWX) -- the execute bit is what the shell looks for on the PATH
  SKIP: {
        skip 'aspell is not installed here, so its tests cannot run', 2 if !$aspell;
        my $resolved = Dist::Conformance::Check::SystemPackages->resolve( $declared, packager => 'deb' );

        # aspell -a reads standard input to its end, and an installer runs a test with no input.
        open( STDIN, '<', '/dev/null' ) or die "/dev/null: $!";
        foreach my $test ( @{ $resolved->{programs} } ) {
            my ( $said, $status ) = Capture::Tiny::capture_merged( sub { system( split m/\ /, $test ) } );    ## no critic (logicLAB::ProhibitShellDispatch) -- the test of a package is a program, and running it is what this asks
            is( $status, 0, "the test '$test' passes where aspell is installed" ) or diag($said);
        }
    }
};

subtest 'a placeholder that nothing fills stops its file, and says which' => sub {
    my %without = %VARIABLES;
    delete $without{CPAN_ID};
    my $repo = repository( 'troglodyne-5.040', %without );
    my $plan = conformance($repo)->update;

    ok( !-e "$repo/dist.ini", 'dist.ini is not written with {{CPAN_ID}} in it' );
    ok( -e "$repo/Changes",   'while the files that do not need it are' );
    my @manual = map { @{ $_->{manual} } } @$plan;
    is( scalar( grep { index( $_, 'CPAN_ID' ) >= 0 } @manual ), 1, 'and the update names the variable' ) or diag( explain \@manual );
};

done_testing();
