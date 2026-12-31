#!/usr/bin/env perl
use 5.014;
use strict;
use warnings FATAL => 'all';

=head1 NAME

t/Scratch-Spool.t - the tests of Scratch::Spool

=cut

use Test::More;
use FindBin::libs;

use_ok('Scratch::Spool') or BAIL_OUT('Scratch::Spool does not load');

done_testing();
