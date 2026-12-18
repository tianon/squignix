# a squignix that proxies (and caches) whatever hostname the client asked for: include this inside "server { ... }"
# the "server" decides which hostnames get this treatment, for example 'server_name .debian.org .ubuntu.com;' (or nothing at all, in the Docker image, where it is the "default_server")
# where requests actually go is the "$squignix_upstream" knob in "http.inc"

include conf.d/squignix/common.inc;

location /__squignix_health__ {
	default_type text/plain;
	return 200 "vigorous\n";
}

# don't cache package indexes for too long (hash sum mismatch); regexes adapted from squid-deb-proxy <3
# (Debian "Release", "Packages", "Sources", "Contents", and "Translation" files, plus Alpine's "APKINDEX.tar.gz")
location ~ '(?x)
	/
	(?:
		(?: Packages | Sources | Contents-[^/]+ | Translation-[^/]+ ) (?: \.(?:bz2|gz|xz|lzma|lz4|zst) )?
	|
		Release (?: \.gpg )?
	|
		InRelease
	|
		APKINDEX\.tar\.gz
	) $
' {
	proxy_cache_use_stale off;
	proxy_cache_valid 5m;

	proxy_pass $squignix_upstream;
}

# files in "by-hash" directories are named after (and verified against) their own SHA256, so they can never change
location ~ '/by-hash/SHA256/[0-9a-f]{64}$' {
	proxy_cache_valid 365d;
	proxy_cache_revalidate off;

	proxy_pass $squignix_upstream;
}

location / {
	proxy_pass $squignix_upstream;
}
