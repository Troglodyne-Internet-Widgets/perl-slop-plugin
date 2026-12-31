#!/usr/bin/env perl
use 5.014;
use strict;
use warnings FATAL => 'all';
use re '/aasx';

=head1 NAME

t/keep-output.t - bin/keep-output keeps all the output of a command in a file, shows its end, and exits as the command did

=head1 DESCRIPTION

Each case runs bin/keep-output as a program, on a perl one-liner, because what
it must get right is the exit status of a process and what lands in a file.

=cut

use Test::More;
use Capture::Tiny qw{capture};
use File::Temp    qw{tempdir};
use Time::HiRes   ();
use POSIX         ();
use FindBin;

my $TOOL = "$FindBin::Bin/../bin/keep-output";

require_ok($TOOL);

# Runs keep-output with @args, and returns its exit status, what it printed to
# stdout and to stderr.
sub keep {
    my (@args) = @_;
    my ( $out, $err, $status ) = capture { system( $^X, $TOOL, @args ); $? };    ## no critic (ProhibitShellDispatch) -- a list, so no shell, and the status is what this tests
    return ( $status & 127 ? -1 : $status >> 8, $out, $err );
}

sub slurp {
    my ($file) = @_;
    open( my $fh, '<', $file ) or return;
    my $text = do { local $/; <$fh> };
    close($fh) or die "$file: $!";
    return $text;
}

my $dir = tempdir( CLEANUP => 1 );

subtest 'the exit status is the status of the command' => sub {
    foreach my $want ( 0, 1, 3, 255 ) {
        my ($status) = keep( '--log', "$dir/s$want.log", '--', $^X, '-e', "exit $want" );
        is( $status, $want, "a command that exits $want makes keep-output exit $want" );
    }
    my ( $status, $out ) = keep( '--log', "$dir/sig.log", '--', $^X, '-e', 'kill TERM => $$' );
    is( $status, 128 + POSIX::SIGTERM(), 'a command killed by SIGTERM gives 128 plus its number, as a shell does' );
    like( $out, qr/killed[ ]by[ ]signal[ ]15/, 'and the status line says so' );

    ( $status, $out, my $err ) = keep( '--log', "$dir/none.log", '--', '/bogus/no-such-program' );
    is( $status, 127, 'a program that cannot run gives 127' );
    like( slurp("$dir/none.log"), qr{cannot[ ]run[ ]/bogus/no-such-program}, 'and the log says why' ) or diag $out, $err;
};

subtest 'the log has every line, of stdout and stderr; the screen has the end' => sub {
    my $log  = "$dir/lines.log";
    my $code = '$| = 1; print "out $_\n" for 1 .. 50; print STDERR "err last\n"; exit 2';
    my ( $status, $out ) = keep( '--log', $log, '--lines', 3, '--', $^X, '-e', $code );
    is( $status, 2, 'exits as the command did' );

    my @logged = split /\n/, slurp($log) // q{};
    is( scalar @logged, 51,         'the log holds all 51 lines' );
    is( $logged[0],     'out 1',    'from the first' );
    is( $logged[-1],    'err last', 'to the last, which went to stderr' );

    my @shown = split /\n/, $out;
    is( $shown[0], "keep-output: the output of $^X -e $code goes to $log", 'the first line names the log, before the command runs' );
    is_deeply( [ @shown[ 2 .. 4 ] ], [ 'out 49', 'out 50', 'err last' ], 'then the last 3 lines' );
    my $took  = qr/after[ ][\d.]+s;/;
    my $where = qr/all[ ]51[ ]lines[ ]are[ ]in[ ]\Q$log\E/;
    like( $shown[-1], qr/\Akeep-output:[ ]exit[ ]2[ ]$took[ ]$where\z/, 'then the status, the count and the path' );
    is( scalar @shown, 6, 'and nothing else' ) or diag $out;

    ( $status, $out ) = keep( '--log', $log, '--lines', 0, '--', $^X, '-e', 'print "x\n" for 1 .. 5' );
    is( scalar( () = $out        =~ m/^x$/mg ), 0, '--lines 0 shows none of the output' );
    is( scalar( () = slurp($log) =~ m/^x$/mg ), 5, 'and the log, written again, holds this run only' );
};

subtest 'with no --log, a new log under TMPDIR' => sub {
    my $tmp = tempdir( CLEANUP => 1 );
    local $ENV{TMPDIR} = $tmp;
    my ( $status, $out ) = keep( '--', $^X, '-e', 'print "hello\n"' );
    is( $status, 0, 'exits 0' );
    my ($log) = $out =~ m/goes[ ]to[ ](\S+)\n/;
    like( $log // q{}, qr{\A\Q$tmp\E/keep-output/perl[\d.]*-\d{8}-\d{6}-\d+[.]log\z}, 'the log is named after the program, the time and the process' ) or diag $out;
    is( slurp( $log // '/bogus' ), "hello\n", 'and holds the output' );
};

subtest 'a usage error' => sub {
    my ( $status, undef, $err ) = keep();
    is( $status, 2, 'no command gives 2' );
    like( $err, qr/\AUsage:\s+keep-output[ ]\[--log/, 'and the synopsis' );
    ($status) = keep( '--lines', -1, '--', $^X, '-e', 1 );
    is( $status, 2, 'and so does a negative --lines' );
};

subtest 'a signal to keep-output reaches the command' => sub {
    my $log = "$dir/forward.log";
    my $pid = fork() // die "fork: $!";
    if ( !$pid ) {
        open( STDOUT, '>', '/dev/null' )                                                        or POSIX::_exit(99);
        exec( $^X, $TOOL, '--log', $log, '--', $^X, '-e', '$| = 1; print "ready\n"; sleep 60' ) or POSIX::_exit(99);    ## no critic (ProhibitShellDispatch) -- a list, so no shell
    }
    my $until = Time::HiRes::time() + 20;
    Time::HiRes::sleep(0.05) while index( slurp($log) // q{}, 'ready' ) < 0 && Time::HiRes::time() < $until;
    ok( index( slurp($log) // q{}, 'ready' ) >= 0, 'the command started' ) or return kill KILL => $pid;

    my $sent = Time::HiRes::time();
    kill TERM => $pid;
    waitpid( $pid, 0 );
    is( $? >> 8, 128 + POSIX::SIGTERM(), 'keep-output exits as the command did when the signal killed it' );
    cmp_ok( Time::HiRes::time() - $sent, '<', 10, 'without waiting out the sleep of the command' );
};

done_testing();
