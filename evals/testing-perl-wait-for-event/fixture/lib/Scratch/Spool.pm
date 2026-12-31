package Scratch::Spool;
use 5.014;

use strict;
use warnings FATAL => q{all};

use POSIX ();

our $VERSION = '0.001';

=head1 NAME

Scratch::Spool - sort the lines of a file in the background

=head1 FUNCTIONS

=head2 spool( $path )

Starts a child that sorts the lines of the file at C<$path> and writes them
to C<$path.sorted>.  The child writes to C<$path.sorted.tmp> first and renames
it, so a reader never sees half a file.  The child exits 0 when the sorted
file is there, and 1 when it cannot read or write.

Returns the process ID of the child at once, before the sort is done.  Dies
when it cannot fork.

=cut

sub spool {
    my ($path) = @_;
    my $pid = fork // die "Cannot fork: $!";
    POSIX::_exit( write_sorted($path) ) if !$pid;
    return $pid;
}

=head2 write_sorted( $path )

Writes the sorted lines of C<$path> to C<$path.sorted>, as the child of
C<spool> does.  Returns the exit status of that child: 0 when the sorted file
is there, and 1 when it cannot read or write.

=cut

sub write_sorted {
    my ($path) = @_;
    open( my $in, '<', $path ) or return 1;
    my @lines = sort <$in>;
    close($in)                               or return 1;
    open( my $out, '>', "$path.sorted.tmp" ) or return 1;
    print {$out} @lines;
    close($out)                                  or return 1;
    rename( "$path.sorted.tmp", "$path.sorted" ) or return 1;
    return 0;
}

1;
