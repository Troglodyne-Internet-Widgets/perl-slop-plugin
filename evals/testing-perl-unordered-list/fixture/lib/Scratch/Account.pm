package Scratch::Account;
use 5.014;

use strict;
use warnings FATAL => q{all};

our $VERSION = '0.001';

# The limits that an account takes, each with the option of the command
# that sets it.
my %LIMITS = (
    quota     => '--quota',
    cores     => '--cores',
    io_weight => '--io-weight',
);

=head1 NAME

Scratch::Account - the limits of an account, and the commands that make it

=head1 FUNCTIONS

=head2 limit_names()

Returns the names of the limits that an account takes, as a list of strings.

=cut

sub limit_names {
    my @names = sort keys %LIMITS;
    return @names;
}

=head2 steps( $user )

Returns the commands that make the account of C<$user>, as a list of strings, in
the order that they must run: the user, then the directory of its pool, then
the owner of that directory.

=cut

sub steps {
    my ($user) = @_;
    return ( "useradd $user", "mkdir /srv/pools/$user", "chown $user /srv/pools/$user" );
}

1;
