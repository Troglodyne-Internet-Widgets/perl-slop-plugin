#!/usr/bin/env perl
use 5.014;
use strict;
use warnings FATAL => 'all';
use re '/aasx';

=head1 NAME

t/pi/shell-oracle.pl - the Perl half of the shell-lexer differential test

=head1 DESCRIPTION

Runs F<hooks/skill-gates.pl>'s C<shell_commands()> over
F<t/pi/shell-corpus.json> and prints the result as canonical JSON.
F<t/pi-gates.t> compares it with the TypeScript port in
F<extensions/shell.ts> (F<t/pi/shell-ts.mjs>).

=cut

use JSON::PP ();    ## no critic (PreferredModules) -- core-only, as the POD says
use FindBin;

my $hook = "$FindBin::Bin/../../hooks/skill-gates.pl";
require $hook;

open my $fh, '<', "$FindBin::Bin/shell-corpus.json" or die "$FindBin::Bin/shell-corpus.json: $!";
local $/;
my $corpus = JSON::PP->new->decode(<$fh>);
close $fh or die "$FindBin::Bin/shell-corpus.json: $!";

my @out;
for my $cmd (@$corpus) {
    my @cmds;
    for my $s (PerlSlop::SkillGates::shell_commands($cmd)) {
        push @cmds, {
            words      => [ map { { text => $_->{text}, bare => $_->{bare} } } @{ $s->{words} } ],
            writes     => [ @{ $s->{writes} } ],
            input      => [ @{ $s->{input} } ],
            expansions => [ @{ $s->{expansions} } ],
        };
    }
    push @out, { cmd => $cmd, commands => \@cmds };
}
# Corpus cases include wide characters (U+2028, NBSP); encode as UTF-8.
binmode STDOUT, ':encoding(UTF-8)';
print JSON::PP->new->canonical(1)->encode(\@out), "\n";
