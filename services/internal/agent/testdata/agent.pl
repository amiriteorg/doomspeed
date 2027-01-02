#!/usr/bin/perl
# Plays the agent's side of a recorded conversation.
#   < text    wait for a line that contains the text, and remember its id as NAME when written "<NAME text"
#   > json    send a line, with $NAME replaced by a remembered id
#   ! code    write the rest of the line to standard error and exit with the code
use strict; use warnings;
$| = 1;
open my $script, '<', $ARGV[0] or die "no script";
my (%ids, @unread);
while (my $step = <$script>) {
    chomp $step;
    next if $step =~ /^\s*(#|$)/;
    if ($step =~ /^<(\w*) (.*)$/) {
        my ($name, $text) = ($1, $2);
        my $found;
        # Requests that don't depend on each other may arrive in either order.
        for my $i (0 .. $#unread) { if (index($unread[$i], $text) >= 0) { $found = splice(@unread, $i, 1); last } }
        while (!defined $found) {
            # Without an end, a line that never comes stops a test for ten minutes, and nobody learns which one it was.
            local $SIG{ALRM} = sub { print STDERR "never received: $text"; exit 9 };
            alarm 15; my $line = <STDIN>; alarm 0;
            if (!defined $line) { print STDERR "never received: $text"; exit 9 }
            if (index($line, $text) >= 0) { $found = $line } else { push @unread, $line }
        }
        $ids{$name} = $1 if $name ne '' && $found =~ /"(?:id|request_id)":("?[\w-]+"?)/;
    } elsif ($step =~ /^> (.*)$/) {
        my $json = $1;
        $json =~ s/\$(\w+)/exists $ids{$1} ? $ids{$1} : "\$$1"/ge;
        print "$json\n";
    } elsif ($step =~ /^! (\d+) (.*)$/) {
        print STDERR $2; exit $1;
    }
}
# Stay until the client hangs up, as real agents do.
while (<STDIN>) {}
