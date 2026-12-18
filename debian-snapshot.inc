# the squignix treatment for snapshot.debian.org (which is a lot more cacheable than most things): include this inside "server { ... }" with 'server_name snapshot.debian.org;'
# it needs "debian-snapshot-http.inc" included once at the "http" level (which defines the "squignix_debian_snapshot" upstream it always talks to, regardless of the "$squignix_upstream" knob) and, like everything in squignix, "http.inc"

include conf.d/squignix/common.inc;

# a retry is only worth it for something that might be different the next time we ask: another address, or a server having a hiccup
# (specifically not "http_429": that is upstream asking us to back off, not a reason to ask the next address too, and "proxy_cache_use_stale" covers it)
proxy_next_upstream error timeout http_403 http_500 http_502 http_503 http_504; # TODO add back http_404 if servers get flaky again

# these are all immutable (names include a timestamp, or are the content's own SHA1), so they can live "forever"
location ~ '(?x)
	^ /archive/ [^/]+ / \d\d\d\d\d\d\d\dT\d\d\d\d\d\dZ /
	|
	^ /file/ [0-9a-f]{40} (?: / | $ )
' {
	proxy_cache_valid 365d;

	# clients that can't follow redirects get them followed for them (everyone else gets the exact same response as always)
	if ($squignix_debian_snapshot_redirect_unaware) {
		rewrite ^ /__squignix_follow_redirects__ last;
	}

	proxy_pass http://squignix_debian_snapshot;
}

location / {
	proxy_pass http://squignix_debian_snapshot;
}

location = /__squignix_follow_redirects__ {
	internal;

	# the redirect itself is tiny, and when it comes out of the cache the "Location" header is not available to us (see below), so we always ask for it fresh
	# (what it redirects to is the part worth caching, and that still is)
	proxy_cache off;

	# "$request_uri" is still the original request here
	proxy_pass http://squignix_debian_snapshot$request_uri;

	proxy_intercept_errors on;
	error_page 301 302 303 307 308 = @squignix_follow_redirects;
}

location @squignix_follow_redirects {
	# we trust snapshot's redirect targets to be immutable (in practice "/file/<sha1>/<name>", which is content-addressed), but nothing here enforces that, so this applies to whatever "Location" points at
	proxy_cache_valid 365d;

	# "$upstream_http_*" refers to the current upstream response, so anything derived from "Location" has to be evaluated (which "set" does) before "proxy_pass" starts the next request
	set $squignix_debian_snapshot_target $squignix_debian_snapshot_redirect_path;

	# a redirect with nowhere to go would otherwise ask upstream for this internal location's own name
	if ($squignix_debian_snapshot_target = '') {
		return 502 'Squignix Redirect Without Location\n';
	}

	proxy_pass http://squignix_debian_snapshot$squignix_debian_snapshot_target;
}
