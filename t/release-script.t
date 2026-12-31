#!/usr/bin/env perl
use 5.014;
use strict;
use warnings FATAL => 'all';
use re '/aasx';

=head1 NAME

t/release-script.t - F<scripts/release> against a fake plugin and marketplace

=head1 DESCRIPTION

F<scripts/release> pushes to two repositories and updates the plugin that
Claude Code has installed.  This test gives it a bare repository of a plugin
and one of a marketplace, in a temporary directory, and fakes C<claude> and
C<prove> with scripts that note how they were called.  It asserts on what
ends up in the two repositories, and on what the fakes were asked.

=cut

use Test::More;
use File::Path qw{make_path};
use File::Temp qw{tempdir};
use FindBin;
use IO::File   ();
use IPC::Open3 ();

my $SCRIPT = "$FindBin::Bin/../scripts/release";
my $tmp    = tempdir( CLEANUP => 1 );

# A git that the hook of a commit to this repository cannot point at this
# repository, and that reads no configuration of the user.
delete @ENV{ grep { /\AGIT_/ } keys %ENV };
local $ENV{HOME}                = $tmp;
local $ENV{GIT_CONFIG_NOSYSTEM} = 1;
local $ENV{GIT_AUTHOR_NAME}     = local $ENV{GIT_COMMITTER_NAME}  = 'Jane Doe';
local $ENV{GIT_AUTHOR_EMAIL}    = local $ENV{GIT_COMMITTER_EMAIL} = 'jane@test.test';

sub write_file {
    my ( $path, $text, $mode ) = @_;
    my $fh = IO::File->new( $path, '>' ) or die "Cannot write $path: $!";
    print {$fh} $text;
    $fh->close or die "Cannot close $path: $!";
    chmod $mode, $path or die "Cannot chmod $path: $!" if $mode;
    return;
}

sub read_file {
    my ($path) = @_;
    my $fh = IO::File->new( $path, '<' ) or return q{};
    local $/ = undef;
    return scalar <$fh>;
}

# Run a command, and give back its exit status and what it printed.
sub run {
    my (@command) = @_;
    my $pid = IPC::Open3::open3( my $in, my $out, undef, @command );
    $in->close;
    my $output = do { local $/ = undef; <$out> }
      // q{};
    waitpid $pid, 0;
    return ( $? >> 8, $output );
}

sub git {
    my ( $dir,    @args )   = @_;
    my ( $status, $output ) = run( qw{git -C}, $dir, @args );
    die "git @args in $dir: $output" if $status;
    chomp $output;
    return $output;
}

sub plugin_json {
    my ($version) = @_;
    return qq({\n  "name": "perl-slop",\n  "description": "skills",\n  "version": "$version",\n  "skills": "./skills/"\n}\n);
}

# The bare repositories, and a checkout of the plugin whose origin is its bare repository.
my $plugin_git = "$tmp/perl-slop-plugin.git";
my $market_git = "$tmp/claude-plugins-marketplace.git";
git( $tmp, qw{init -q --bare -b master}, $plugin_git );
git( $tmp, qw{init -q --bare -b master}, $market_git );

my $seed = "$tmp/seed";
git( $tmp, qw{clone -q}, $plugin_git, $seed );
make_path( "$seed/.claude-plugin", "$seed/scripts" );
write_file( "$seed/.claude-plugin/plugin.json", plugin_json('0.1.0') );
write_file( "$seed/scripts/release", read_file($SCRIPT), oct 755 );
git( $seed, qw{add -A} );
git( $seed, qw{commit -q -m},                'Start the plugin' );
git( $seed, qw{tag -a perl-slop--v0.1.0 -m}, 'perl-slop 0.1.0' );
write_file( "$seed/README", "a thing\n" );
git( $seed, qw{add -A} );
git( $seed, qw{commit -q -m}, 'Add a thing' );
git( $seed, qw{push -q origin master --tags} );

my $mseed = "$tmp/mseed";
git( $tmp, qw{clone -q}, $market_git, $mseed );
make_path("$mseed/.claude-plugin");
write_file( "$mseed/.claude-plugin/marketplace.json", <<'JSON' );
{
  "name": "troglodyne-marketplace",
  "metadata": {
    "version": "0.0.1"
  },
  "plugins": [
    {
      "name": "perl-slop",
      "version": "0.1.0"
    },
    {
      "name": "other",
      "version": "9.9.9"
    }
  ]
}
JSON
git( $mseed, qw{add -A} );
git( $mseed, qw{commit -q -m}, 'Start the marketplace' );
git( $mseed, qw{push -q origin master} );

my $checkout = "$tmp/perl-slop-plugin";
git( $tmp, qw{clone -q}, $plugin_git, $checkout );

# The fakes note their arguments, and claude notes what its stdin is.
my $claude_log = "$tmp/claude.log";
my $prove_log  = "$tmp/prove.log";
write_file( "$tmp/claude",     qq(#!/bin/sh\necho "\$* stdin=\$(readlink /proc/self/fd/0)" >> $claude_log\n),          oct 755 );
write_file( "$tmp/prove-pass", qq(#!/bin/sh\necho "\$* RELEASE_TESTING=\$RELEASE_TESTING in \$(pwd)" >> $prove_log\n), oct 755 );
write_file( "$tmp/prove-fail", qq(#!/bin/sh\necho "\$*" >> $prove_log\nexit 1\n),                                      oct 755 );
local $ENV{MARKETPLACE_URL} = $market_git;
local $ENV{CLAUDE}          = "$tmp/claude";
local $ENV{PROVE}           = "$tmp/prove-pass";

sub release {
    my (@args) = @_;
    return run( "$checkout/scripts/release", @args );
}

sub remote_file {
    my ( $bare, $path ) = @_;
    return git( $bare, 'show', "master:$path" );
}

my $plugin_master = git( $plugin_git, qw{rev-parse master} );
my $market_master = git( $market_git, qw{rev-parse master} );

subtest 'a dry run' => sub {
    my ( $status, $output ) = release( qw{--dry-run --skip-evals --why}, 'it fixes the wording.' );
    is( $status, 0, 'exits 0' ) or diag $output;
    like( $output, qr/Release[ ]0\.1\.1/,      'shows the release commit of the next patch version' );
    like( $output, qr/^-[ ]Add[ ]a[ ]thing$/m, 'with the commits since the last release' );
    is( git( $plugin_git, qw{rev-parse master} ),                                            $plugin_master, 'and pushes nothing to the plugin' );
    is( git( $market_git, qw{rev-parse master} ),                                            $market_master, 'nor to the marketplace' );
    is( git( $checkout, qw{tag -l perl-slop--v0.1.1} ),                                      q{},            'and leaves no tag in the checkout' );
    is( read_file($claude_log),                                                              q{},            'and does not update the plugin' );
    is( scalar( () = git( $checkout, qw{worktree list --porcelain} ) =~ m{^worktree[ ]}mg ), 1,              'and removes its worktree' );
};

subtest 'evals that fail' => sub {
    local $ENV{PROVE} = "$tmp/prove-fail";
    my ( $status, $output ) = release( '--why', 'it fixes the wording.' );
    isnt( $status, 0, 'stop the release' );
    like( $output,               qr/The[ ]evals[ ]failed/,        'and say so' );
    like( read_file($prove_log), qr/^-v[ ]t\/release-evals\.t$/m, 'after prove ran the evals' );
    is( git( $plugin_git, qw{rev-parse master} ),         $plugin_master, 'and nothing is pushed' );
    is( git( $checkout,   qw{tag -l perl-slop--v0.1.1} ), q{},            'and no tag is left' );
    unlink $prove_log;
};

subtest 'a patch release' => sub {
    my ( $status, $output ) = release( '--why', 'it fixes the wording.' );
    is( $status, 0, 'exits 0' ) or diag $output;
    like( read_file($prove_log),                                    qr/RELEASE_TESTING=1/,      'after the evals ran with RELEASE_TESTING' );
    like( remote_file( $plugin_git, '.claude-plugin/plugin.json' ), qr/"version":[ ]"0\.1\.1"/, 'master of the plugin says 0.1.1' );
    is( git( $plugin_git, 'rev-parse', 'perl-slop--v0.1.1^{commit}' ), git( $plugin_git, qw{rev-parse master} ), 'and is tagged perl-slop--v0.1.1' );
    is( git( $plugin_git, qw{cat-file -t perl-slop--v0.1.1} ),    'tag',                        'with an annotated tag' );
    is( git( $plugin_git, qw{diff --name-only master~1 master} ), '.claude-plugin/plugin.json', 'and the release commit changes only plugin.json' );
    my $message = git( $plugin_git, qw{log -1 --format=%B master} );
    my $reason  = qr/Patch,[ ]because[ ]it[ ]fixes[ ]the[ ]wording\./;
    like( $message, qr/\ARelease[ ]0\.1\.1\n\n$reason/, 'its message gives the version and the reason' );
    like( $message, qr/^-[ ]Add[ ]a[ ]thing$/m,         'the changes since the last release' );
    like( $message, qr/ran\s+and\s+passed/,             'and that the evals passed' );

    my $market = remote_file( $market_git, '.claude-plugin/marketplace.json' );
    like( $market, qr/"perl-slop",\s*"version":[ ]"0\.1\.1"/,     'the marketplace pins perl-slop 0.1.1' );
    like( $market, qr/"other",\s*"version":[ ]"9\.9\.9"/,         'and leaves the other plugin alone' );
    like( $market, qr/"metadata":\s*\{\s*"version":[ ]"0\.0\.1"/, 'and its own version' );
    is( git( $market_git, qw{log -1 --format=%s master} ), 'perl-slop 0.1.1', 'in a commit named after the release' );

    is(
        read_file($claude_log),
        "plugin marketplace update troglodyne-marketplace stdin=/dev/null\nplugin update perl-slop\@troglodyne-marketplace stdin=/dev/null\n",
        'then the marketplace is refreshed and the plugin updated, each with stdin closed'
    );
    unlink $claude_log;
};

subtest 'refusals' => sub {
    my ( $status, $output ) = release(qw{--skip-evals --why again.});
    isnt( $status, 0, 'a release with nothing new since the last one is refused' );
    like( $output, qr/Nothing[ ]changed[ ]since[ ]perl-slop--v0\.1\.1/, 'and says so' );

    git( $seed, qw{pull -q --rebase origin master} );
    write_file( "$seed/README", "a second thing\n" );
    git( $seed, qw{commit -q -am}, 'Add a second thing' );
    git( $seed, qw{push -q origin master} );

    ( $status, $output ) = release(qw{--skip-evals --version 0.1.1 --why again.});
    isnt( $status, 0, 'a version that has a tag is refused' );
    like( $output, qr/perl-slop--v0\.1\.1[ ]exists[ ]already/, 'and says so' );

    ( $status, $output ) = release('--skip-evals');
    isnt( $status, 0, 'a release with no reason is refused' );

    write_file( "$tmp/message", "Release 0.1.9\n\nWrong.\n" );
    ( $status, $output ) = release( qw{--skip-evals --minor --message}, "$tmp/message" );
    isnt( $status, 0, 'a message whose first line names another version is refused' );
    is( git( $plugin_git, qw{tag -l perl-slop--v0.2.0} ), q{}, 'and nothing is tagged' );
};

subtest 'a minor release with a message' => sub {
    write_file( "$tmp/message", "Release 0.2.0\n\nMinor, because a gate refuses more.\n" );
    my ( $status, $output ) = release( qw{--skip-evals --minor --message}, "$tmp/message" );
    is( $status, 0, 'exits 0' ) or diag $output;
    like( remote_file( $plugin_git, '.claude-plugin/plugin.json' ), qr/"version":[ ]"0\.2\.0"/, '--minor gives 0.2.0' );
    is( git( $plugin_git, qw{log -1 --format=%B master} ) =~ s{\s+\z}{}r, "Release 0.2.0\n\nMinor, because a gate refuses more.", 'with the message as it was given' );
    like( remote_file( $market_git, '.claude-plugin/marketplace.json' ), qr/"perl-slop",\s*"version":[ ]"0\.2\.0"/, 'and the marketplace pins it' );
};

done_testing();
