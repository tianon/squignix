# the parts of squignix that live at the "http" level: include this once, inside "http { ... }"
# https://nginx.org/en/docs/http/ngx_http_proxy_module.html
#
# everything in here only *defines* things, and all of the names start with "squignix", so it is safe to include in an NGINX that is also serving unrelated content
# nothing here changes how any other "server" behaves; the per-server directives are in "common.inc" (see "transparent.inc" and "debian-snapshot.inc" for how to use them)
#
# this is expected to live in "conf.d/squignix/" (a clone of the repository), and every "include" assumes it does: paths in "include" are relative to the NGINX configuration prefix (the directory that "nginx.conf" is in), like the stock "include conf.d/*.conf"
# if it lives somewhere else, "grep -rn conf.d/squignix" finds every path to adjust

# a "proxy_cache_path" with "keys_zone=squignix:10m", provided by whoever deploys this (it is deliberately not part of this repository, since the path and size are deployment-specific)
# in the Docker image this is generated from SQUIGNIX_CACHE_PATH and SQUIGNIX_CACHE_MAX_SIZE, but it is plain NGINX configuration that can just as well be written by hand
include conf.d/squignix-cache.inc;

# KNOB: where requests are forwarded to, and the "Host" header sent along with them
# the default is exactly what the client asked for (a transparent proxy), and the "$host" being matched means you can pin individual hostnames to a different backend instead
# (for example, 'backend.example.com https://backend.internal:8443;' plus '$proxy_host' for the "Host" if the backend does not know the name it is being reached by)
map $host $squignix_upstream      { default $scheme://$host:$server_port; }
map $host $squignix_upstream_host { default $http_host; }

# KNOB: how this instance names itself in "X-Squignix", which is sent to every origin we talk to
# it needs to be different for every squignix that might end up in the same chain (and can not contain a "|"), and "$hostname" is the container ID in Docker
map $host $squignix_id { default $hostname; }

# squignix instances can be chained (one squignix as the origin of another), so "X-Squignix" is a comma-separated list of every instance a request has gone through
map $http_x_squignix $squignix_chain {
	''      $squignix_id;
	default '$http_x_squignix, $squignix_id';
}

# a request that already lists us has gone in a circle, which is how a loop gets recognized (and refused) without getting in the way of a long, but finite, chain
# a regex can not contain a variable, but it can refer back to a group, so our own id goes in front of the list (and a "|", which an id must not contain) in the string being matched
# "capture the id, then find that same text as a whole entry of the list"
map "$squignix_id|$http_x_squignix" $squignix_loop {
	default 0;
	'~^([^|]+)\|(?:.*,)?\s*\1\s*(?:,|$)' 1;
}

# RFC 9211 says each cache appends its own member to "Cache-Status" and leaves the others alone, so a cache upstream of us (listed first, since its header line arrives first) stays visible
# https://www.rfc-editor.org/rfc/rfc9211
map $upstream_cache_status $squignix_cache_status {
	default     '';
	HIT         'squignix; hit';
	STALE       'squignix; hit; detail=stale';
	UPDATING    'squignix; hit; detail=updating';
	MISS        'squignix; fwd=uri-miss; stored';
	EXPIRED     'squignix; fwd=stale; stored';
	REVALIDATED 'squignix; fwd=stale; fwd-status=304';
	BYPASS      'squignix; fwd=bypass';
}

log_format squignix
	'$upstream_cache_status $status $request_method "$scheme://$host:$server_port$request_uri" $server_protocol '
	'[$time_local] $remote_addr '
	'"$http_user_agent"';
