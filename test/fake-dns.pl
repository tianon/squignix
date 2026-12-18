#!/usr/bin/env perl
# a tiny authoritative-ish DNS server for tests: answers "A" queries from a zone file that is re-read on every query
#   usage: fake-dns.pl PORT ZONEFILE
#   zone file lines: "name ip [ip ...]"  (unknown names get NXDOMAIN; every answer has a TTL of 1 second)
use strict;
use warnings;
use IO::Socket::INET;

my ($port, $zonefile) = @ARGV;
my $sock = IO::Socket::INET->new(Proto => 'udp', LocalAddr => '127.0.0.1', LocalPort => $port) or die "bind: $!";

sub lookup {
	my ($name) = @_;
	open my $fh, '<', $zonefile or return;
	while (<$fh>) {
		my ($n, @ips) = split;
		return @ips if defined $n && lc $n eq $name;
	}
	return;
}

while (1) {
	$sock->recv(my $q, 512) or next;
	next if length $q < 17;
	my ($id) = unpack 'n', $q;
	my ($off, @labels) = (12);
	while ((my $len = ord substr $q, $off, 1) > 0) {
		push @labels, substr $q, $off + 1, $len;
		$off += $len + 1;
	}
	$off++;
	my ($qtype) = unpack 'n', substr $q, $off, 2;
	my $question = substr $q, 12, $off + 4 - 12;
	my $name = lc join '.', @labels;

	my @ips = lookup($name);
	my $rcode = @ips ? 0 : 3; # NXDOMAIN only for names we do not know at all
	@ips = () unless $qtype == 1; # known names asked for anything but "A" get an empty (NODATA) answer

	my $reply = pack('nnnnnn', $id, 0x8180 | $rcode, 1, scalar(@ips), 0, 0) . $question;
	$reply .= pack('nnnNn', 0xC00C, 1, 1, 1, 4) . pack('C4', split /\./, $_) for @ips;
	$sock->send($reply);
}
