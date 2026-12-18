#!/usr/bin/env perl
# a tiny, scriptable HTTP "origin" for tests (one process per fake server; raw sockets so we control every byte, including bare-path "Location" headers)
#   usage: VERSION=1 fake-upstream.pl IP PORT LABEL LOGFILE
#   every request is appended to LOGFILE as "LABEL METHOD URI"
#
# behaviours, by request path:
#   /status/NNN                   -> responds with status NNN and an empty body
#   /archive/.../bare             -> 302 with a bare-path "Location: /file/<sha1>/a.deb" (what snapshot.debian.org really does)
#   /archive/.../full             -> 302 with a full-URL "Location"
#   /archive/.../nolocation       -> 302 with no "Location" at all (malformed)
#   anything containing /short/   -> "X-Accel-Expires: 1" so cache entries go stale after a second
#   anything else                 -> 200 with a body that names the label, URI, and VERSION
# every response has an ETag derived from VERSION (and honors "If-None-Match"), "X-Saw" echoing the headers the proxy sent us,
# and some headers a real origin might send that squignix has opinions about (HSTS, a nested cache's X-Cache-Status / Cache-Status)
use strict;
use warnings;
use IO::Socket::INET;

my ($ip, $port, $label, $log) = @ARGV;
my $version = $ENV{VERSION} // 1;
my $sha = 'a' x 40;
$SIG{CHLD} = 'IGNORE';

my $srv = IO::Socket::INET->new(LocalAddr => $ip, LocalPort => $port, Listen => 64, ReuseAddr => 1) or die "listen $ip:$port: $!";
while (my $c = $srv->accept) {
	next if fork;
	my $req = <$c>;
	exit unless defined $req; # (a bare TCP connect, like the test harness uses to see if we are up)
	my ($method, $uri) = $req =~ m{^(\S+) (\S+)} or exit;
	my %h;
	while (my $l = <$c>) {
		last if $l =~ /^\r?\n$/;
		$h{lc $1} = $2 if $l =~ /^([^:]+):\s*(.*?)\r?\n$/;
	}
	if (open my $lf, '>>', $log) { print $lf "$label $method $uri\n"; close $lf }

	my ($status, $body, @extra) = ('200 OK', "body $uri from $label v$version\n");
	if ($uri =~ m{^/status/(\d+)}) {
		($status, $body) = ("$1 Status", '');
	} elsif ($uri =~ m{^/archive/.*/bare$}) {
		($status, $body, @extra) = ('302 FOUND', '', "Location: /file/$sha/a.deb");
	} elsif ($uri =~ m{^/archive/.*/full$}) {
		($status, $body, @extra) = ('302 FOUND', '', "Location: http://snapshot.debian.org/file/$sha/b.deb");
	} elsif ($uri =~ m{^/archive/.*/nolocation$}) {
		($status, $body) = ('302 FOUND', '');
	}
	push @extra, 'X-Accel-Expires: 1' if $uri =~ m{/short/};

	my $etag = qq{"v$version"};
	if ($status =~ /^200/ && ($h{'if-none-match'} // '') eq $etag) {
		($status, $body) = ('304 Not Modified', '');
	}
	my @headers = (
		"ETag: $etag",
		'Last-Modified: Mon, 13 May 2019 20:59:31 GMT',
		"X-Peer: $label",
		'X-Saw: squignix=[' . ($h{'x-squignix'} // '') . '] pragma=[' . ($h{pragma} // '') . '] host=[' . ($h{host} // '') . '] ua=[' . ($h{'user-agent'} // '') . ']',
		'Strict-Transport-Security: max-age=1',
		'X-Cache-Status: UPSTREAM',
		'Cache-Status: upstream; fwd=uri-miss; stored',
		@extra,
	);
	print $c "HTTP/1.1 $status\r\n", join("\r\n", @headers), "\r\nContent-Length: ", length($body), "\r\nConnection: close\r\n\r\n", ($method eq 'HEAD' ? '' : $body);
	close $c;
	exit 0;
}
