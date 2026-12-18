# the parts of the Debian snapshot support that live at the "http" level (the rest is "debian-snapshot.inc"): include this once, inside "http { ... }", after "http.inc", if (and only if) you are using "debian-snapshot.inc"
#
# like "http.inc", this only *defines* things, and all of the names start with "squignix", so it does not change how any "server" behaves
# needs NGINX 1.27.3+ for the "resolve" parameter of "upstream ... server" (nothing else in squignix does), and "conf.d/squignix-resolver.inc" (see "http.inc")

# snapshot.debian.org is behind a CDN, so its name has several addresses (and sometimes one of them is having a bad time)
# "resolve" makes NGINX look up all of them, spread requests across them, and keep up with DNS changes, using the "resolver" below (and not whatever DNS the machine itself uses, which might well send the name right back to us)
# an address that fails twice in a row gets left alone for 10s instead of making every request find out again
# https://bugs.debian.org/941903 (sometimes snapshot.debian.org ends up 404ing but only for certain servers)
upstream squignix_debian_snapshot {
	zone squignix_debian_snapshot 64k;
	include conf.d/squignix-resolver.inc;
	server snapshot.debian.org:80 resolve max_fails=2 fail_timeout=10s;
}

# snapshot.debian.org redirects (almost) every "/archive/..." request to a "/file/<sha1>/<name>" URL, but APT older than 0.7.21 (etch, lenny, woody, ...) cannot follow redirects at all ("302 FOUND" is a hard failure for them)
# the "merge support for http redirects" entry is in the 0.7.21 changelog, and lenny shipped 0.7.20.2
# those versions are easy to spot: etch and older send "User-Agent: Debian APT-HTTP/1.3" with no version, and lenny sends "Debian APT-HTTP/1.3 (0.7.20.2+lenny2)"
map $http_user_agent $squignix_debian_snapshot_redirect_unaware {
	default 0;
	'~^Debian APT-HTTP/\d+\.\d+$' 1;
	'~^Debian APT-HTTP/\d+\.\d+ \(0\.(?:[0-6]\.|7\.(?:[0-9]|1[0-9]|20)[^0-9])' 1;
}

# the "Location" header is currently a bare path, but if it ever turns into a full URL, only keep the path (we always send it to the same upstream)
# (named captures are global variables, hence the very specific name)
map $upstream_http_location $squignix_debian_snapshot_redirect_path {
	default $upstream_http_location;
	'~^https?://[^/]+(?<squignix_debian_snapshot_redirect_target_path>/.*)$' $squignix_debian_snapshot_redirect_target_path;
}
