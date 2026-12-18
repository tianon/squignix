#!/usr/bin/env bash
#
# lightweight integration tests: runs the real configuration in throwaway NGINX instances against fake origins and fake DNS servers, all on loopback
# no root, no Docker, and no network access required
#
#   requires: NGINX 1.27.3+ (set NGINX_BIN=/path/to/nginx if it isn't in your PATH), curl, perl, and (optionally, for the TLS passthrough test) openssl
#   usage:    test/run.sh              (set KEEP=1 to keep the temporary directory, VERBOSE=1 to always print the NGINX error log)
#   in the Docker image: docker run --rm tianon/squignix squignix-test   (see "in-docker.sh")
#
# the configuration under test is not modified except for the handful of "sed" substitutions in "mk_instance" below, which only swap fixed ports, paths, and instance names for test ones
set -Euo pipefail

here="$(dirname "$(readlink -f "$BASH_SOURCE")")"
root="$(dirname "$here")"
nginx="${NGINX_BIN:-nginx}"

for cmd in "$nginx" curl perl; do
	command -v "$cmd" > /dev/null || { echo >&2 "error: '$cmd' not found"; exit 2; }
done

tmp="$(mktemp -d)"
P="$(shuf -i 20000-39999 -n 1)" # the port everything http-ish happens on (squignix on 127.0.0.1 and 127.0.0.4, origins on 127.0.0.2 and 127.0.0.3)
P_HKP=$((P + 1)) # replaces 11371
P_DNS=$((P + 2)) # fake DNS for the main instance
P_TLS=$((P + 3)) # replaces 443
P_OTHER=$((P + 4)) # an unrelated "server" in the same NGINX as the main instance
P_DNS_B=$((P + 5)) # fake DNS for the second instance
A=127.0.0.2
B=127.0.0.3
SQ_B=127.0.0.4 # where the second squignix instance (for chaining) listens

m="$tmp/main"
b="$tmp/second"

declare -A peer_pid=()
nginx_pids=()
dns_pids=()
tls_pid=
cleanup() {
	local p
	for p in "${peer_pid[@]}" "${nginx_pids[@]}" "${dns_pids[@]}" "$tls_pid"; do
		[ -z "$p" ] || kill "$p" 2> /dev/null || true
	done
	wait 2> /dev/null || true
	if [ -n "${KEEP:-}" ]; then
		echo "# kept: $tmp"
	else
		rm -rf "$tmp"
	fi
}
trap cleanup EXIT

# have_stream: the static "stream" module is only there if NGINX was built with it (as the nginx.org packages and Docker images are)
have_stream=
"$nginx" -V 2>&1 | grep -qE -- '--with-stream( |$)' && have_stream=1

# config under test
# mk_instance DIR LISTEN-IP RESOLVER-PORT INSTANCE-NAME [EXTRA-HTTP-CONFIG]: our configuration laid out exactly like the README (and Docker image) say, just not under "/etc/nginx":
# the repository's files in "conf.d/squignix/", the two entry points symlinked from "conf.d/" and "stream-conf.d/", and the two files we are expected to be given next to them
mk_instance() {
	local d="$1" ip="$2" dns="$3" name="$4" extra="${5:-}"
	mkdir -p "$d"/{conf.d/squignix,stream-conf.d,logs,cache,tmp}
	cp "$root"/*.inc "$root"/*.conf "$d/conf.d/squignix/"

	# (what the Dockerfile generates from its templates)
	echo "resolver 127.0.0.1:$dns ipv6=off;" > "$d/conf.d/squignix-resolver.inc"
	echo "proxy_cache_path $d/cache levels=1:2 keys_zone=squignix:10m inactive=365d max_size=100m use_temp_path=off;" > "$d/conf.d/squignix-cache.inc"

	# the only edits: where logs go, which port the snapshot upstream is on, the name this instance goes by, and which addresses and ports to listen on (so none of it needs root)
	sed -Ei -e "s#/var/log/nginx/#$d/logs/#g" "$d/conf.d/squignix/common.inc" "$d/conf.d/squignix/stream-tls.conf"
	sed -Ei -e "s/snapshot\.debian\.org:80\b/snapshot.debian.org:$P/" "$d/conf.d/squignix/debian-snapshot-http.inc"
	sed -Ei -e "s/default \\\$hostname;/default $name;/" "$d/conf.d/squignix/http.inc"
	sed -Ei -e "s/listen 80\b/listen $ip:$P/" -e "s/listen 11371\b/listen $ip:$P_HKP/" "$d/conf.d/squignix/servers.conf"
	sed -Ei -e "s/listen 443\b/listen $ip:$P_TLS/" "$d/conf.d/squignix/stream-tls.conf"

	# (the symlinks come after the edits, since "sed -i" would replace a symlink with a plain file)
	ln -s squignix/servers.conf "$d/conf.d/squignix.conf"
	ln -s ../conf.d/squignix/stream-tls.conf "$d/stream-conf.d/squignix.conf"

	# (like the stock nginx.conf, there's an "access_log" at the "http" level before our config is included, which our servers must not also write to)
	{
		# (as root, NGINX would run its workers as "nobody", which is not allowed to use the root-owned temporary directory; this is what happens inside the Docker image)
		[ "$(id -u)" != 0 ] || echo "user root;"
		echo "daemon off; pid $d/nginx.pid; error_log $d/logs/error.log info; events {}"
		echo "http {"
		echo "	access_log $d/logs/main.log;"
		echo "	client_body_temp_path $d/tmp/c; proxy_temp_path $d/tmp/p; fastcgi_temp_path $d/tmp/f; uwsgi_temp_path $d/tmp/u; scgi_temp_path $d/tmp/s;"
		echo "	include conf.d/*.conf;"
		echo "$extra"
		echo "}"
		[ -z "$have_stream" ] || echo "stream { include stream-conf.d/*.conf; }"
	} > "$d/nginx.conf"
}

# an unrelated server sharing the main instance's NGINX, to check that squignix does not change how it behaves
other="
	server {
		listen 127.0.0.1:$P_OTHER;
		location / { return 200 \"other\\n\"; }
		location /proxied { proxy_pass http://$A:$P/other-proxied; }
	}"
mk_instance "$m" 127.0.0.1 "$P_DNS" instance-a "$other"
mk_instance "$b" "$SQ_B" "$P_DNS_B" instance-b
# (this one gets only the generic part, with no Debian snapshot support loaded at all, which has to work on its own; it replaces the copy of "servers.conf" that its symlink points at)
cat > "$b/conf.d/squignix/servers.conf" <<EOF
include conf.d/squignix/http.inc;
server { listen $SQ_B:$P; server_name _; include conf.d/squignix/transparent.inc; }
EOF

# helpers
n=0
failed=0
t() { # t DESCRIPTION COMMAND [ARGS...]
	local desc="$1"
	shift
	n=$((n + 1))
	if "$@"; then
		echo "ok $n - $desc"
	else
		echo "not ok $n - $desc"
		failed=$((failed + 1))
	fi
}
skip() { n=$((n + 1)); echo "ok $n - # SKIP $1"; }

eq() { [ "$1" = "$2" ]; }
has() { grep -qiE -- "$2" <<< "$1"; }
lacks() { ! has "$@"; }

# http HOST PATH [CURL ARGS...]: one request to squignix with the given "Host" header, printing headers and body (with the CRs removed)
http() {
	local host="$1" path="$2"
	shift 2
	curl -sS -i -m 15 --http1.1 -H "Host: $host" "$@" "http://127.0.0.1:$P$path" | tr -d '\r'
}
status() { awk 'NR == 1 { print $2 }' <<< "$1"; }
header() { grep -i "^$1:" <<< "$2" | cut -d: -f2- | sed -e 's/^ *//' || true; } # every value of header NAME, one per line, in order

# ttl PATH-SUFFIX: seconds of freshness left on the cache entry for a URL ending in that (regex) suffix, read straight out of the cache file header ("valid_sec" is the second 8-byte field)
ttl() {
	local f
	f="$(grep -rlaE "^KEY: .*$1\$" "$m/cache" | head -1)"
	[ -n "$f" ] || { echo none; return; }
	echo $(($(od -An -j8 -N8 -tu8 "$f" | tr -d ' ') - $(date +%s)))
}
ttl_between() { local v; v="$(ttl "$1")"; [ "$v" != none ] && [ "$v" -ge "$2" ] && [ "$v" -le "$3" ]; }
min=60
day=$((60 * 60 * 24))

hits() { grep -cE "$1" "$tmp/peers.log" || true; } # how many requests the fake origins saw matching a regex ("LABEL METHOD URI")

wait_port() { local i; for i in $(seq 100); do (exec 3<> "/dev/tcp/$1/$2") 2> /dev/null && return 0; sleep 0.05; done; return 1; }
start_peer() { # start_peer LABEL IP [VERSION]
	VERSION="${3:-1}" perl "$here/fake-upstream.pl" "$2" "$P" "$1" "$tmp/peers.log" &
	peer_pid[$1]=$!
	wait_port "$2" "$P"
}
stop_peer() {
	kill "${peer_pid[$1]}" 2> /dev/null || true
	wait "${peer_pid[$1]}" 2> /dev/null || true
	unset "peer_pid[$1]"
}
start_dns() { # start_dns PORT ZONEFILE
	perl "$here/fake-dns.pl" "$1" "$2" &
	dns_pids+=("$!")
}
start_nginx() { # start_nginx DIR LISTEN-IP
	"$nginx" -p "$1/" -c "$1/nginx.conf" > "$1/logs/stdout" 2>&1 &
	nginx_pids+=("$!")
	wait_port "$2" "$P"
}

# start everything
: > "$tmp/peers.log"
# the main instance's DNS: "snapshot.debian.org" has two addresses; "nested.test" and "loop.test" are names that lead to the second instance
printf 'snapshot.debian.org %s %s\nsnapshot.test %s\nnested.test %s\nloop.test %s\n' "$A" "$B" "$A" "$SQ_B" "$SQ_B" > "$tmp/zone"
# the second instance's DNS: "nested.test" is a real origin as far as it is concerned, and "loop.test" leads back to the main instance
printf 'nested.test %s\nloop.test 127.0.0.1\n' "$A" > "$tmp/zone_b"
start_dns "$P_DNS" "$tmp/zone"
start_dns "$P_DNS_B" "$tmp/zone_b"
start_peer A "$A"
start_peer B "$B"

echo "TAP version 13"
"$nginx" -v 2>&1 | sed 's/^/# /'
for d in "$m" "$b"; do
	if ! out="$("$nginx" -p "$d/" -c "$d/nginx.conf" -t 2>&1)"; then
		echo "not ok 1 - configuration is valid"
		echo "$out" | sed 's/^/# /'
		exit 1
	fi
done
n=1
echo "ok 1 - configuration is valid"

start_nginx "$m" 127.0.0.1
start_nginx "$b" "$SQ_B"
for _ in $(seq 100); do [ "$(status "$(http snapshot.debian.org /archive/debian/20200101T000000Z/warmup)")" = 200 ] && break; sleep 0.1; done # (the snapshot upstream is resolved in the background)
: > "$tmp/peers.log"

# the generic (default) server
echo "# health"
r="$(http x /__squignix_health__)"
t "health: 200 and a body" has "$r" '^vigorous$'
t "health: exactly one Content-Type" eq "$(grep -ci '^content-type:' <<< "$r")" 1

# (the HKP port is only for the server that proxies anything, so asking it for snapshot.debian.org still gets that one, and the snapshot server is not on it)
r="$(curl -sS -i -m 15 --http1.1 -H 'Host: snapshot.debian.org' "http://127.0.0.1:$P_HKP/__squignix_health__" | tr -d '\r')"
t "HKP port: served by the transparent server, even for snapshot.debian.org" has "$r" '^vigorous$'
t "the snapshot server is on the HTTP port" lacks "$(http snapshot.debian.org /__squignix_health__)" '^vigorous$'

echo "# headers sent to (and from) the origin"
r="$(http "$A" /headers -H 'Pragma: no-cache')"
t "proxies whatever Host the client asked for" has "$(header X-Saw "$r")" "host=\[$A\]"
t "tells the origin it is being proxied (X-Squignix), as who it is" has "$(header X-Saw "$r")" 'squignix=\[instance-a\]'
t "does not forward Pragma" has "$(header X-Saw "$r")" 'pragma=\[\]'
t "hides HSTS from the origin's response" lacks "$r" '^Strict-Transport-Security:'

echo "# loop protection and chaining"
# (this instance is called "instance-a")
for chain in instance-a 'instance-b, instance-a' 'instance-a, instance-b' 'instance-b,instance-a,instance-c' 'instance-b ,  instance-a  , instance-c'; do
	t "a chain with this instance in it is a loop: \"$chain\" is refused" eq "$(status "$(http "$A" "/loop/$RANDOM" -H "X-Squignix: $chain")")" 429
done
for chain in true instance-b 'instance-b, instance-c' instance-a2 xinstance-a 'instance-a:80' 'a, instance, instance-'; do
	r="$(http "$A" "/chain/$RANDOM" -H "X-Squignix: $chain")"
	t "...but \"$chain\" is not" eq "$(status "$r")" 200
done
t "an instance adds itself to the end of the chain" has "$(header X-Saw "$r")" 'squignix=\[a, instance, instance-, instance-a\]'
# (asking squignix to proxy to itself used to hang until the client gave up)
r="$(http 127.0.0.1 /loop -m 5)"
t "a request that loops back to the same squignix ends quickly with 429" eq "$(status "$r")" 429
r="$(http loop.test /loop -m 5)"
t "...and so does one that loops through two" eq "$(status "$r")" 429
r="$(http nested.test /nested/hello)"
t "one squignix in front of another works" eq "$(status "$r")" 200
t "...the origin sees both of them, in order" has "$(header X-Saw "$r")" 'squignix=\[instance-a, instance-b\]'
t "...and every cache in the chain is in Cache-Status, origin first" eq "$(header Cache-Status "$r" | cut -d';' -f1 | paste -sd',')" 'upstream,squignix,squignix'

echo "# caching and cache headers"
r="$(http "$A" /cache/me)"
t "first request is a MISS" has "$(header X-Cache-Status "$r" | tail -1)" '^MISS$'
t "origin's own Cache-Status is kept, ours is appended last (RFC 9211)" eq "$(header Cache-Status "$r" | paste -sd'|')" 'upstream; fwd=uri-miss; stored|squignix; fwd=uri-miss; stored'
t "origin's own X-Cache-Status is kept too, ours is last" eq "$(header X-Cache-Status "$r" | paste -sd'|')" 'UPSTREAM|MISS'
r="$(http "$A" /cache/me)"
t "second request is a HIT" eq "$(header Cache-Status "$r" | tail -1)" 'squignix; hit'
t "...which did not bother the origin again" eq "$(hits " /cache/me\$")" 1
t "HEAD is answered from the cache a GET filled" has "$(http "$A" /cache/me -I)" '^X-Cache-Status: (UPSTREAM|HIT)'
t "the \"access_log\" of the enclosing \"http\" does not also get our requests" lacks "$(cat "$m/logs/main.log")" '/cache/me'
t "our own access log has the cache status in it" grep -qE "^HIT 200 GET \"http://$A:$P/cache/me\"" "$m/logs/access.log"

echo "# an unrelated server in the same NGINX is left alone"
o() { curl -sS -i -m 10 --http1.1 "$@" | tr -d '\r'; }
r="$(o "http://127.0.0.1:$P_OTHER/")"
t "still answers" has "$r" '^other$'
t "no squignix headers" lacks "$r" '^(Cache-Status|X-Cache-Status):'
t "keeps connections alive (squignix turns that off for its own servers)" has "$r" '^Connection: keep-alive'
: > "$tmp/peers.log"
r="$(o -H 'Pragma: no-cache' "http://127.0.0.1:$P_OTHER/proxied")"
o -H 'Pragma: no-cache' "http://127.0.0.1:$P_OTHER/proxied" > /dev/null
t "its own proxying is not cached by us" eq "$(hits '/other-proxied$')" 2
t "...is not marked as going through squignix" has "$(header X-Saw "$r")" 'squignix=\[\]'
t "...gets only the origin's own cache headers on what it proxies (none of ours added)" eq "$(header X-Cache-Status "$r" | paste -sd'|')|$(header Cache-Status "$r" | paste -sd'|')" 'UPSTREAM|upstream; fwd=uri-miss; stored'
t "...gets its Pragma through" has "$(header X-Saw "$r")" 'pragma=\[no-cache\]'
t "...gets its Host the way NGINX would normally send it" has "$(header X-Saw "$r")" "host=\[$A:$P\]"
t "...gets the origin's HSTS" has "$r" '^Strict-Transport-Security:'
t "...logs where it always did" grep -q 'GET /proxied' "$m/logs/main.log"
t "...and not to our access log" bash -c '! grep -q "/proxied" "$1"' _ "$m/logs/access.log"

echo "# cache lifetimes"
for p in debian/dists/x/InRelease debian/dists/x/Release debian/dists/x/Release.gpg debian/dists/x/main/binary-amd64/Packages.xz debian/dists/x/main/source/Sources.gz \
	debian/dists/x/main/Contents-amd64.gz debian/dists/x/main/i18n/Translation-en.zst alpine/v3/main/x86_64/APKINDEX.tar.gz; do
	http "$A" "/$p" > /dev/null
	t "5m: $p" ttl_between "/$p" $((4 * min)) $((5 * min))
done
http "$A" /debian/pool/main/h/hello/hello_1_amd64.deb > /dev/null
t "60m: a .deb" ttl_between /hello_1_amd64.deb $((59 * min)) $((60 * min))
http "$A" /debian/pool/main/p/Packages-are-not-here.deb > /dev/null
t "60m: not fooled by names that merely contain an index name" ttl_between /Packages-are-not-here.deb $((59 * min)) $((60 * min))
hash="$(printf 'c%.0s' $(seq 64))"
http "$A" "/debian/dists/x/main/binary-amd64/by-hash/SHA256/$hash" > /dev/null
t "365d: by-hash/SHA256/<hash>" ttl_between "/by-hash/SHA256/$hash" $((364 * day)) $((365 * day))
http "$A" "/debian/dists/x/main/binary-amd64/by-hash/SHA256/$hash/Packages" > /dev/null
t "5m: ...but only the hash itself" ttl_between "/by-hash/SHA256/$hash/Packages" $((4 * min)) $((5 * min))
# (what is specific to snapshot.debian.org stays in the Debian snapshot files: the same paths asked of the generic server are just paths)
g="$(printf 'd%.0s' $(seq 40))"
http "$A" "/file/$g/g.deb" > /dev/null
t "60m: /file/<sha1>/<name> is only special for snapshot.debian.org" ttl_between "/file/$g/g.deb" $((59 * min)) $((60 * min))
r="$(http "$A" /archive/debian/generic/bare -A 'Debian APT-HTTP/1.3')"
t "redirects are left alone, even for an APT too old to follow them (only snapshot.debian.org does that)" eq "$(status "$r")" 302

echo "# upstream going away and coming back"
# (the origin gives these a lifetime of one second so we can watch them expire)
http "$A" /short/stale-me > /dev/null
http "$A" /short/reval-me > /dev/null
http "$A" /debian/dists/short/InRelease > /dev/null
sleep 2
stop_peer A
r="$(http "$A" /short/stale-me)"
t "expired content is still served while the origin is down" has "$r" '^body /short/stale-me from A v1$'
t "...and says so" has "$(header Cache-Status "$r" | tail -1)" '^squignix; hit; detail=stale$'
r="$(http "$A" /debian/dists/short/InRelease)"
t "...except package indexes (mixing ages risks \"Hash Sum mismatch\")" has "$(status "$r")" '^50[24]$'
start_peer A "$A" 2
r="$(http "$A" /short/stale-me)"
t "origin back with new content: replaced (EXPIRED)" has "$r" '^body /short/stale-me from A v2$'
t "...and says so" eq "$(header X-Cache-Status "$r" | tail -1)" EXPIRED
stop_peer A
start_peer A "$A" 1
r="$(http "$A" /short/reval-me)"
t "origin back with the same content: revalidated (REVALIDATED)" eq "$(header X-Cache-Status "$r" | tail -1)" REVALIDATED
t "...and says so, RFC 9211 style" eq "$(header Cache-Status "$r" | tail -1)" 'squignix; fwd=stale; fwd-status=304'

# snapshot.debian.org
echo "# snapshot.debian.org"
s=snapshot.debian.org
arch=/archive/debian/20200101T000000Z
sha="$(printf 'a%.0s' $(seq 40))"
modern='Debian APT-HTTP/1.3 (2.6.1)'
r="$(http $s "$arch/bare" -A "$modern")"
t "modern clients get the redirect untouched" eq "$(status "$r")" 302
t "...bare path and all" eq "$(header Location "$r")" "/file/$sha/a.deb"
for ua in 'Debian APT-HTTP/1.3' 'Debian APT-HTTP/1.3 (0.7.20.2+lenny2)' 'Debian APT-HTTP/1.3 (0.7.9)' 'Debian APT-HTTP/1.3 (0.6.46.4)'; do
	r="$(http $s "$arch/bare" -A "$ua")"
	t "redirect followed for \"$ua\"" has "$r" "^body /file/$sha/a.deb from "
	t "...as a plain 200 for \"$ua\"" eq "$(status "$r")" 200
done
for ua in 'Debian APT-HTTP/1.3 (0.7.21)' 'Debian APT-HTTP/1.3 (0.8.0)' 'Debian APT-HTTP/1.3 (1.0)' 'Debian APT-HTTP/1.3 (0.7.22)' curl/8; do
	t "redirect left alone for \"$ua\"" eq "$(status "$(http $s "$arch/bare" -A "$ua")")" 302
done
r="$(http $s "$arch/full" -A 'Debian APT-HTTP/1.3')"
t "followed when Location is a full URL" has "$r" "^body /file/$sha/b.deb from "
r="$(http $s "$arch/nolocation" -A 'Debian APT-HTTP/1.3')"
t "a redirect without a Location is an error (and not a request for our internal location)" eq "$(status "$r")" 502
t "...which never reached the origin" eq "$(hits '__squignix_follow')" 0
t "365d: /archive/..." ttl_between "$arch/bare" $((364 * day)) $((365 * day))
t "365d: the file it redirects to" ttl_between "/file/$sha/a.deb" $((364 * day)) $((365 * day))
c="$(printf 'c%.0s' $(seq 40))"
http $s "/file/$c/c.deb" > /dev/null
t "365d: /file/<sha1>/<name> asked for directly" ttl_between "/file/$c/c.deb" $((364 * day)) $((365 * day))
http $s /mr/package/foo > /dev/null
t "60m: everything else" ttl_between /mr/package/foo $((59 * min)) $((60 * min))

echo "# snapshot.debian.org: spreading load and retries (the fake DNS says it has two addresses)"
: > "$tmp/peers.log"
for i in $(seq 8); do http $s "$arch/spread$i" > /dev/null; done
t "requests are spread across every address" test "$(hits '^A ')" -gt 0 -a "$(hits '^B ')" -gt 0
: > "$tmp/peers.log"
r="$(http $s /status/503)"
t "a 503 is retried on the other address..." eq "$(hits ' /status/503$')" 2
t "...once, and then we give up" has "$(status "$r")" '^50[23]$'
: > "$tmp/peers.log"
r="$(http $s /status/429)"
t "a 429 is not retried (the origin asked us to back off)" eq "$(hits ' /status/429$')" 1
t "...and is passed along when there is nothing cached" eq "$(status "$r")" 429
http $s /short/stale-snapshot > /dev/null
sleep 2
stop_peer A
stop_peer B
r="$(http $s /short/stale-snapshot)"
t "with every address down, cached content still works" has "$r" '^body /short/stale-snapshot from '
start_peer B "$B"
# (with every address benched, requests fail until "fail_timeout" (10s) has passed, so that is how long we wait before expecting the live one to be used)
sleep 11
: > "$tmp/peers.log"
for i in $(seq 6); do r="$(http $s "$arch/failover$i")"; [ "$(status "$r")" = 200 ] || break; done
t "a dead address is routed around" eq "$(status "$r")" 200
t "...so the live one served everything" eq "$(hits '^B .*/failover')" 6
start_peer A "$A"
printf 'snapshot.debian.org %s\nsnapshot.test %s\n' "$B" "$A" > "$tmp/zone"
sleep 4 # (the fake DNS gives out a TTL of 1 second)
: > "$tmp/peers.log"
for i in $(seq 6); do http $s "$arch/moved$i" > /dev/null; done
t "DNS changes are noticed while running" eq "$(hits '^A ')" 0

# TLS passthrough (stream)
echo "# TLS passthrough"
if [ -z "$have_stream" ] || ! command -v openssl > /dev/null; then
	skip "needs NGINX with the stream module, and openssl"
else
	openssl req -x509 -newkey rsa:2048 -nodes -keyout "$tmp/key.pem" -out "$tmp/cert.pem" -subj /CN=snapshot.test -days 1 2> /dev/null
	openssl s_server -accept "$A:$P_TLS" -cert "$tmp/cert.pem" -key "$tmp/key.pem" -www -quiet > /dev/null 2>&1 &
	tls_pid=$!
	wait_port "$A" "$P_TLS"
	# (squignix connects to whatever name the client sent as SNI -- resolved by our "resolver" -- on the port it was contacted on)
	r="$(curl -sk -m 10 --connect-to "snapshot.test:$P_TLS:127.0.0.1:$P_TLS" "https://snapshot.test:$P_TLS/")"
	t "TLS is passed through by SNI" has "$r" 's_server'
	t "...and logged" grep -q "^TLS 200 .* snapshot.test:$P_TLS " "$m/logs/access.log"
fi

# wrap up
echo "1..$n"
if [ "$failed" -gt 0 ] || [ -n "${VERBOSE:-}" ]; then
	echo "# NGINX warnings and errors:"
	grep -hE '\[(warn|error|crit|alert|emerg)\]' "$m/logs/error.log" "$b/logs/error.log" | cut -c1-300 | sed 's/^/# /' | tail -20 || true
fi
echo "# $((n - failed))/$n passed"
[ "$failed" -eq 0 ]
