#!/bin/sh
set -eu

# checks that NGINX accepts our configuration ("nginx -t", so nothing is started and no network, DNS, or Perl is involved), which is how we know what an *older* NGINX can and can not use:
#   the generic parts (everything except the Debian snapshot support) have to be accepted by any NGINX
#   the Debian snapshot support needs NGINX 1.27.3+ (for "resolve" in "upstream"), so an older NGINX has to refuse it, and for that reason and no other
#
# usage: test/check-config.sh   (set NGINX_BIN=/path/to/nginx if it isn't in your PATH)
# it needs nothing but NGINX and a POSIX shell, so it runs fine inside any stock "nginx" image with this repository mounted in:
#   docker run --rm --volume "$PWD":/etc/nginx/conf.d/squignix:ro nginx:1.26.3 sh /etc/nginx/conf.d/squignix/test/check-config.sh

nginx="${NGINX_BIN:-nginx}"
root="$(dirname "$(dirname "$(readlink -f "$0")")")"

command -v "$nginx" > /dev/null || { echo >&2 "error: '$nginx' not found"; exit 2; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

version="$("$nginx" -v 2>&1 | sed -e 's|.*nginx/||' -e 's| .*||')"
echo "# nginx $version"

# version_at_least A B: whether version A (like 1.26.3) is B or newer
version_at_least() {
	awk -v a="$1" -v b="$2" 'BEGIN {
		split(a, x, "."); split(b, y, ".")
		for (i = 1; i <= 3; i++) {
			if (x[i] + 0 > y[i] + 0) exit 0
			if (x[i] + 0 < y[i] + 0) exit 1
		}
	}'
}

# layout DIR: our files laid out the way the README says (a clone in "conf.d/squignix", two files of the deployer'"'"'s next to it), with the "conf.d/squignix.conf" entry point read from stdin
layout() {
	mkdir -p "$1/conf.d/squignix" "$1/stream-conf.d" "$1/logs" "$1/cache" "$1/tmp"
	cp "$root"/*.inc "$root"/*.conf "$1/conf.d/squignix/"
	sed -i -e "s#/var/log/nginx/#$1/logs/#g" "$1/conf.d/squignix/common.inc" "$1/conf.d/squignix/stream-tls.conf"
	echo 'resolver 127.0.0.1 ipv6=off;' > "$1/conf.d/squignix-resolver.inc"
	echo "proxy_cache_path $1/cache levels=1:2 keys_zone=squignix:10m;" > "$1/conf.d/squignix-cache.inc"
	cat > "$1/conf.d/squignix.conf"
	{
		echo "pid $1/nginx.pid; error_log $1/logs/error.log; events {}"
		echo "http {"
		echo "	client_body_temp_path $1/tmp/c; proxy_temp_path $1/tmp/p; fastcgi_temp_path $1/tmp/f; uwsgi_temp_path $1/tmp/u; scgi_temp_path $1/tmp/s;"
		echo "	include conf.d/*.conf;"
		echo "}"
		# (the TLS passthrough is generic too, but it needs a "stream" with "ssl_preread", which not every build has)
		if "$nginx" -V 2>&1 | grep -q -- '--with-stream_ssl_preread_module'; then
			ln -s ../conf.d/squignix/stream-tls.conf "$1/stream-conf.d/squignix.conf"
			echo "stream { include stream-conf.d/*.conf; }"
		fi
	} > "$1/nginx.conf"
}

n=0
failed=0
ok() { n=$((n + 1)); echo "ok $n - $1"; }
not_ok() { n=$((n + 1)); failed=$((failed + 1)); echo "not ok $n - $1"; }

# the generic parts only: the catch-all server and nothing Debian-specific
layout "$tmp/generic" <<'EOF'
include conf.d/squignix/http.inc;
server {
	listen 8080;
	server_name _;
	include conf.d/squignix/transparent.inc;
}
EOF
if out="$("$nginx" -t -p "$tmp/generic/" -c "$tmp/generic/nginx.conf" 2>&1)"; then
	ok "the generic parts are accepted"
else
	not_ok "the generic parts are accepted"
	echo "$out" | sed 's/^/# /'
fi

# everything the Docker image runs, which includes the Debian snapshot support
layout "$tmp/full" < "$root/servers.conf"
out="$("$nginx" -t -p "$tmp/full/" -c "$tmp/full/nginx.conf" 2>&1)" && accepted=1 || accepted=0
if version_at_least "$version" 1.27.3; then
	if [ "$accepted" = 1 ]; then
		ok "the Debian snapshot support is accepted (NGINX 1.27.3+)"
	else
		not_ok "the Debian snapshot support is accepted (NGINX 1.27.3+)"
		echo "$out" | sed 's/^/# /'
	fi
else
	if [ "$accepted" = 0 ] && echo "$out" | grep -q 'resolve'; then
		ok "the Debian snapshot support is refused, because of \"resolve\" (older than NGINX 1.27.3)"
	else
		not_ok "the Debian snapshot support is refused, because of \"resolve\" (older than NGINX 1.27.3)"
		echo "$out" | sed 's/^/# /'
	fi
fi

echo "1..$n"
echo "# $((n - failed))/$n passed"
[ "$failed" = 0 ]
