#!/usr/bin/env perl
use 5.014;
use strict;
use warnings FATAL => 'all';
use re '/aasx';

=head1 NAME

t/pi-gates.t - the Pi extension harnesses in F<t/pi/>

=head1 DESCRIPTION

The Pi port (F<extensions/perl-slop-gates.ts>, F<extensions/shell.ts> and
F<extensions/perlnavigator.ts>) has no Perl test of its own, so this runs
the Node harnesses in F<t/pi/> against it and asserts on their exit
status: the gates block what F<hooks/skill-gates.pl> blocks, the
TypeScript shell lexer agrees with the Perl C<shell_commands()> on the
whole corpus, and the Perlnavigator tools answer against the real server.

It skips where Node or a Pi install (which carries jiti) is missing, and
the Perlnavigator checks skip where the server is not on C<PATH>.

=cut

use Test::More;
use File::Temp qw{tempdir};
use JSON::PP   ();              ## no critic (PreferredModules) -- core-only, as the POD says
use FindBin;

my $ROOT = "$FindBin::Bin/..";
my $PI   = "$ROOT/t/pi";

sub version_sort {
    my ( $x, $y ) = @_;
    my @a = split m/\./, $x; my @b = split m/\./, $y;
    for my $i ( 0 .. $#a ) {
        return $a[$i] <=> $b[$i] if ( $a[$i] // 0 ) != ( $b[$i] // 0 );
    }
    return scalar(@a) <=> scalar(@b);
}

my $NODE = first_on_path('node');
my $MODULES;
if ( $ENV{PI_NODE_MODULES} ) {
    $MODULES = $ENV{PI_NODE_MODULES};
}
else {
    my @found = sort { version_sort( ( $a =~ m{/releases/([^/]+)/} )[0], ( $b =~ m{/releases/([^/]+)/} )[0] ) } glob("$ENV{HOME}/.pi/agent/install/releases/*/node_modules/jiti/lib/jiti.mjs");
    $MODULES = $found[-1] =~ s{/jiti/lib/jiti\.mjs\z}{}r if @found;
}
plan skip_all => 'node is not installed' unless $NODE;
plan skip_all => 'no Pi install with jiti found (set PI_NODE_MODULES)' unless $MODULES;

sub first_on_path {
    my ($name) = @_;
    for my $dir ( split m/:/, $ENV{PATH} // q{} ) {
        return "$dir/$name" if -x "$dir/$name";    ## no critic (ValuesAndExpressions::ProhibitFiletest_rwxRWX) -- the execute bit is what the shell looks for on the PATH
    }
    return;
}

sub run {
    my ( $env, @argv ) = @_;
    my $scratch = tempdir( CLEANUP => 1 );
    my $out     = "$scratch/out";
    my $cmd     = join ' ', map { quotemeta } @argv;
    $cmd = "$env $cmd" if $env;
    system("$cmd >$out 2>&1");    ## no critic (ProhibitShellDispatch) -- Node runs the harness, and the harness is what is under test
    my $exit = $? >> 8;
    open my $fh, '<', $out or die "$out: $!";
    local $/;
    my $text = <$fh>;
    close $fh or die "$out: $!";
    return ( $exit, $text // q{} );
}

sub slurp {
    my ($path) = @_;
    open my $fh, '<', $path or return q{};
    local $/;
    my $text = <$fh>;
    close $fh or return q{};
    return $text // q{};
}

sub slurp_json {
    my ($path) = @_;
    open my $fh, '<', $path or die "$path: $!";
    local $/;
    my $text = <$fh>;
    close $fh or die "$path: $!";
    return JSON::PP->new->decode($text);
}

subtest 'the gates block what the Perl hook blocks' => sub {
    my ( $exit, $text ) = run( undef, $NODE, "$PI/gates-test.mjs" );
    is( $exit, 0, 'the main gate checks pass' ) or diag $text;
    like( $text, qr/all\ checks\ passed/, 'the harness reports all checks passed' );
};

subtest 'the lexer-specific gates' => sub {
    my ( $exit, $text ) = run( 'EXTRA_ONLY=1', $NODE, "$PI/gates-test.mjs" );
    is( $exit, 0, 'the lexer-specific gate checks pass' ) or diag $text;
    like( $text, qr/all\ checks\ passed/, 'the harness reports all checks passed' );
};

subtest 'PERL_SLOP_GATES=0 turns the gates extension off' => sub {
    my ( $exit, $text ) = run( 'DISABLED_ONLY=1', $NODE, "$PI/gates-test.mjs" );
    is( $exit, 0, 'the disabled-extension check passes' ) or diag $text;
    like( $text, qr/all\ checks\ passed/, 'the harness reports all checks passed' );
};

subtest 'the TypeScript shell lexer agrees with shell_commands()' => sub {
    my $scratch = tempdir( CLEANUP => 1 );
    system( quotemeta($^X) . ' ' . quotemeta("$PI/shell-oracle.pl") . " >$scratch/perl.json 2>$scratch/perl.err" );    ## no critic (ProhibitShellDispatch) -- the oracle is a Perl script, run the way prove runs one
    is( $? >> 8, 0, 'the Perl oracle runs' ) or diag slurp("$scratch/perl.err");

    system( quotemeta($NODE) . ' ' . quotemeta("$PI/shell-ts.mjs") . " >$scratch/ts.json 2>$scratch/ts.err" );    ## no critic (ProhibitShellDispatch) -- Node runs the TypeScript lexer
    is( $? >> 8, 0, 'the TypeScript lexer runs' ) or diag slurp("$scratch/ts.err");

    is_deeply( slurp_json("$scratch/ts.json"), slurp_json("$scratch/perl.json"), 'identical words, writes, input and expansions for every corpus case' );
};

subtest 'the Perlnavigator client reports a missing server' => sub {
    my ( $exit, $text ) = run( 'LSP_NO_SERVER=1', $NODE, "$PI/lsp-test.mjs" );
    is( $exit, 0, 'the missing-server check passes' ) or diag $text;
    like( $text, qr/all\ checks\ passed/, 'the harness reports all checks passed' );
};

subtest 'the Perlnavigator client answers configuration from the workspace' => sub {
    my ( $exit, $text ) = run( undef, $NODE, "$PI/lsp-settings-test.mjs" );
    is( $exit, 0, 'the configuration-answer checks pass' ) or diag $text;
    like( $text, qr/all\ checks\ passed/, 'the harness reports all checks passed' );
};

SKIP: {
    skip 'perlnavigator is not installed', 1 unless first_on_path('perlnavigator');
    subtest 'the Perlnavigator tools answer against the real server' => sub {
        my ( $exit, $text ) = run( undef, $NODE, "$PI/lsp-test.mjs" );
        is( $exit, 0, 'the LSP tool checks pass' ) or diag $text;
        like( $text, qr/all\ checks\ passed/, 'the harness reports all checks passed' );
    };
}

done_testing();
