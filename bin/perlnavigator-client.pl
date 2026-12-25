#!/usr/bin/env perl
# Standalone Perlnavigator LSP client for the terminal.
#
# Speaks JSON-RPC over stdio to `perlnavigator --stdio` (Debian's package
# needs the --stdio flag; upstream is https://github.com/bscan/PerlNavigator)
# and answers the server's workspace/configuration requests with
# perlnavigator settings resolved from the environment: perlPath is the
# perl found on PATH, and the perlcritic/perltidy profiles are the ones in
# the workspace root when they exist. No editor configuration is involved.
#
# Usage:
#   perlnavigator-client.pl diagnostics <file>
#   perlnavigator-client.pl definition  <file> <line> <character>
#   perlnavigator-client.pl hover       <file> <line> <character>
#   perlnavigator-client.pl completion  <file> <line> <character>
#   perlnavigator-client.pl symbols     <file>
#   perlnavigator-client.pl format      <file>
#   perlnavigator-client.pl workspace-symbol <query>
#
# Lines and characters are 0-based, as in LSP. Diagnostics are read from
# the server's publishDiagnostics notification after didOpen.
use strict;
use warnings;
use JSON::PP ();

my $json = JSON::PP->new->canonical;
my $current_root;

sub usage {
    print STDERR "Usage: $0 (diagnostics|definition|hover|completion|symbols|format) <file> [line character]\n"
               . "       $0 workspace-symbol <query>\n";
    exit 2;
}

my ($command, @args) = @ARGV;
usage() unless $command;

my $perl_path = find_on_path('perl') // 'perl';

sub find_on_path {
    my ($name) = @_;
    for my $dir (split /:/, $ENV{PATH} // '') {
        next unless length $dir;
        my $candidate = "$dir/$name";
        return $candidate if -x $candidate && !-d $candidate;
    }
    return;
}

sub workspace_root {
    my ($file) = @_;
    my $dir = $file =~ s{/[^/]*$}{}r;
    $dir = '.' if $dir eq '';
    return $dir;
}

sub settings_for {
    my ($root) = @_;
    my %settings = (perlPath => $perl_path);
    $settings{perlcriticProfile} = "$root/.perlcriticrc" if -f "$root/.perlcriticrc";
    $settings{perltidyProfile}   = "$root/.perltidyrc"   if -f "$root/.perltidyrc";
    $settings{includePaths}      = ["$root/lib"]         if -d "$root/lib";
    return \%settings;
}

sub file_uri {
    my ($path) = @_;
    $path =~ s{([^A-Za-z0-9/._~-])}{sprintf '%%%02X', ord $1}ge;
    return "file://$path";
}

# --- transport ----------------------------------------------------------

my ($cr, $cw); pipe($cr, $cw) or die "pipe: $!";
my ($pr, $pw); pipe($pr, $pw) or die "pipe: $!";
my $pid = fork();
die "fork: $!" unless defined $pid;
if ($pid == 0) {
    close $cw; close $pr;
    open(STDIN,  '<&', $cr) or exit 1;
    open(STDOUT, '>&', $pw) or exit 1;
    exec('perlnavigator', '--stdio') or exit 127;
}
close $cr; close $pw;
select((select($cw), $|=1)[0]);

my $next_id = 1;

sub lsp_send {
    my ($msg) = @_;
    my $body = $json->encode($msg);
    print $cw "Content-Length: " . length($body) . "\r\n\r\n$body" or die "send failed: $!";
}

sub lsp_recv {
    my %headers;
    while (1) {
        my $line = <$pr>;
        die "server closed the pipe" unless defined $line;
        $line =~ s/\r?\n$//;
        last if $line eq '';
        $headers{lc $1} = $2 if $line =~ /\A([^:]+):\s*(.*)\z/;
    }
    my $len = $headers{'content-length'} or die "no Content-Length in headers";
    my $body = '';
    read($pr, $body, $len) == $len or die "short read";
    return $json->decode($body);
}

sub lsp_request {
    my ($method, $params) = @_;
    my $id = $next_id++;
    lsp_send({ jsonrpc => '2.0', id => $id, method => $method, params => $params });
    return $id;
}

sub answer_server_request {
    my ($msg, $root) = @_;
    my $result;
    if ($msg->{method} eq 'workspace/configuration') {
        my @answers = (settings_for($root)) x scalar(@{ $msg->{params}{items} // [] });
        $result = \@answers;
    } elsif ($msg->{method} eq 'workspace/workspaceFolders') {
        $result = [ { uri => file_uri($root), name => (split m{/}, $root)[-1] } ];
    } else {
        $result = undef;
    }
    lsp_send({ jsonrpc => '2.0', id => $msg->{id}, result => $result });
}

# Read messages until the response with the wanted id arrives, answering
# server requests and collecting publishDiagnostics notifications.
sub lsp_await {
    my ($want_id, $diagnostics) = @_;
    while (1) {
        my $msg = lsp_recv();
        if (defined $msg->{id} && defined $msg->{method}) {
            answer_server_request($msg, $current_root);
            next;
        }
        if (defined $msg->{id}) {
            return $msg if $msg->{id} == $want_id;
            next;
        }
        if (($msg->{method} // '') eq 'textDocument/publishDiagnostics') {
            $diagnostics->{ $msg->{params}{uri} } = $msg->{params}{diagnostics} // [];
        }
    }
}

# --- session ------------------------------------------------------------

my $root;
my %diagnostics;

sub open_session {
    my $init = lsp_request('initialize', {
        processId => undef,
        rootUri   => $root ? file_uri($root) : undef,
        workspaceFolders => undef,
        capabilities => { workspace => { configuration => JSON::PP::true } },
    });
    lsp_await($init, \%diagnostics);
    lsp_send({ jsonrpc => '2.0', method => 'initialized', params => {} });
    my $reg = lsp_recv();
    answer_server_request($reg, $root) if defined $reg->{id};
}

sub close_session {
    my $id = lsp_request('shutdown', undef);
    lsp_await($id, \%diagnostics);
    lsp_send({ jsonrpc => '2.0', method => 'exit' });
    waitpid($pid, 0);
}

sub open_document {
    my ($file, $text) = @_;
    lsp_send({ jsonrpc => '2.0', method => 'textDocument/didOpen',
               params => { textDocument => { uri => file_uri($file),
                                             languageId => 'perl', version => 1, text => $text } } });
}

# --- queries ------------------------------------------------------------

sub read_file {
    my ($file) = @_;
    open(my $fh, '<', $file) or die "cannot read $file: $!";
    local $/;
    my $text = <$fh>;
    close $fh;
    return $text // '';
}

sub position_args {
    usage() unless @args == 3;
    return ($args[0], $args[1] + 0, $args[2] + 0);
}

if ($command eq 'workspace-symbol') {
    usage() unless @args == 1;
    $root = '.';
    $current_root = $root;
    open_session();
    my $id = lsp_request('workspace/symbol', { query => $args[0] });
    my $resp = lsp_await($id, \%diagnostics);
    for my $sym (@{ $resp->{result} // [] }) {
        printf "%s:%d:%d %s\n", uri_to_path($sym->{location}{uri}),
            $sym->{location}{range}{start}{line} + 1,
            $sym->{location}{range}{start}{character} + 1, $sym->{name};
    }
} else {
    my ($file, $line, $character);
    if ($command eq 'diagnostics' || $command eq 'symbols' || $command eq 'format') {
        usage() unless @args == 1;
        ($file) = @args;
    } elsif ($command eq 'definition' || $command eq 'hover' || $command eq 'completion') {
        ($file, $line, $character) = position_args();
    } else {
        usage();
    }
    my $text = read_file($file);
    $root = workspace_root($file);
    $current_root = $root;
    open_session();
    open_document($file, $text);
    # Wait for the first diagnostics notification before any other request:
    # the server fetches document settings and runs its checks on didOpen,
    # and the formatting handler reads that settings cache.
    while (!exists $diagnostics{ file_uri($file) }) {
        my $msg = lsp_recv();
        if (defined $msg->{id} && defined $msg->{method}) {
            answer_server_request($msg, $root);
        } elsif (($msg->{method} // '') eq 'textDocument/publishDiagnostics') {
            $diagnostics{ $msg->{params}{uri} } = $msg->{params}{diagnostics} // [];
        }
    }

    if ($command eq 'diagnostics') {
        # Diagnostics arrive as a notification; wait for the first one.
        while (!exists $diagnostics{ file_uri($file) }) {
            my $msg = lsp_recv();
            if (defined $msg->{id} && defined $msg->{method}) {
                answer_server_request($msg, $root);
            } elsif (defined $msg->{id}) {
                next;
            } elsif (($msg->{method} // '') eq 'textDocument/publishDiagnostics') {
                $diagnostics{ $msg->{params}{uri} } = $msg->{params}{diagnostics} // [];
            }
        }
        for my $d (@{ $diagnostics{ file_uri($file) } }) {
            printf "%d:%d %s %s\n", $d->{range}{start}{line} + 1,
                $d->{range}{start}{character} + 1, $d->{severity} // '?',
                $d->{message} // '';
        }
    } elsif ($command eq 'symbols') {
        my $id = lsp_request('textDocument/documentSymbol', { textDocument => { uri => file_uri($file) } });
        my $resp = lsp_await($id, \%diagnostics);
        print_symbols($resp->{result} // []);
    } elsif ($command eq 'format') {
        my $id = lsp_request('textDocument/formatting',
            { textDocument => { uri => file_uri($file) },
              options => { tabSize => 4, insertSpaces => JSON::PP::true } });
        my $resp = lsp_await($id, \%diagnostics);
        print apply_edits($text, $resp->{result} // []);
    } else {
        my $method = { definition => 'textDocument/definition',
                       hover      => 'textDocument/hover',
                       completion => 'textDocument/completion' }->{$command};
        my $id = lsp_request($method,
            { textDocument => { uri => file_uri($file) },
              position => { line => $line, character => $character } });
        my $resp = lsp_await($id, \%diagnostics);
        print $json->encode($resp->{result}), "\n";
    }
}
close_session();

sub uri_to_path {
    my ($uri) = @_;
    $uri =~ s/\Afile:\/\///;
    $uri =~ s/%([0-9A-Fa-f]{2})/chr hex $1/ge;
    return $uri;
}

sub print_symbols {
    my ($symbols, $indent) = @_;
    $indent //= '';
    for my $sym (@$symbols) {
        my $range = $sym->{range} // $sym->{location}{range};
        printf "%s%s %s %d:%d\n", $indent, $sym->{name} // '?', $sym->{kind} // '?',
            $range->{start}{line} + 1, $range->{start}{character} + 1;
        print_symbols($sym->{children} // [], $indent . '  ') if $sym->{children};
    }
}

sub apply_edits {
    my ($text, $edits) = @_;
    my @lines = split /\n/, $text, -1;
    # Apply edits from the end of the document backwards so earlier
    # offsets stay valid.
    for my $edit (sort { $b->{range}{start}{line} <=> $a->{range}{start}{line}
                      || $b->{range}{start}{character} <=> $a->{range}{start}{character} } @$edits) {
        my ($sl, $sc) = ($edit->{range}{start}{line}, $edit->{range}{start}{character});
        my ($el, $ec) = ($edit->{range}{end}{line},   $edit->{range}{end}{character});
        my @replacement = split /\n/, $edit->{newText}, -1;
        my $first = substr($lines[$sl] // '', 0, $sc) . $replacement[0];
        my $last  = $replacement[-1] . substr($lines[$el] // '', $ec);
        splice(@lines, $sl, $el - $sl + 1, ($first, @replacement[1 .. $#replacement], $last));
    }
    return join("\n", @lines);
}
