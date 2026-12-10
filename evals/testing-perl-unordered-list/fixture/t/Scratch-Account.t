#!/usr/bin/env perl
use 5.014;
use strict;
use warnings FATAL => 'all';

=head1 NAME

t/Scratch-Account.t - the limits of an account, and the commands that make it

=cut

use Test::More;
use FindBin::libs;

use_ok('Scratch::Account') or BAIL_OUT('Scratch::Account does not load');

done_testing();
