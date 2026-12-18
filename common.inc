# the directives every squignix-enabled "server" needs: include this *inside* "server { ... }" (via "transparent.inc" or "debian-snapshot.inc", which do it for you)
# these are all scoped to that one "server", so nothing here leaks into unrelated servers of the same NGINX, but it does mean they apply to everything that "server" does
#
# NGINX gotcha: "proxy_set_header" and "add_header" are only inherited into a "location" if that "location" sets none of its own
# so a "location" in a server that includes this must not use either one (or it silently stops sending and adding every one of the ones below), and must repeat the lot if it needs to

include conf.d/squignix-resolver.inc;

proxy_cache squignix;
proxy_cache_convert_head on;
proxy_cache_lock on;
proxy_cache_methods GET HEAD;
proxy_cache_revalidate on;
# if upstream is having a bad time (or is gone entirely), keep serving what we have instead of passing the failure along
# once it answers again, the next request for an expired entry revalidates it (a conditional request, so cheap if nothing changed) or replaces it
# "updating" serves the old copy to everyone else while one request is busy fetching a new one
# "http_429" is upstream asking us to slow down, so we serve from cache instead of asking again (see also "proxy_next_upstream" in "debian-snapshot.inc")
# the flip side: an outage upstream can go unnoticed for a long time, and a file that was removed upstream keeps being served until it falls out of the cache (we ignore "Cache-Control", so there is no upper bound on how stale)
# package indexes are the exception (see "transparent.inc"), since mixing indexes of different ages is worse than an error
proxy_cache_use_stale error timeout updating http_429 http_500 http_502 http_503 http_504;
proxy_cache_valid 60m;

# be patient, but not that patient: at most one retry on another address, and no more than 30s overall spent retrying
proxy_connect_timeout 20s;
proxy_next_upstream error timeout;
proxy_next_upstream_tries 2;
proxy_next_upstream_timeout 30s;

proxy_ignore_headers
	Cache-Control
	Expires
	Set-Cookie
	Vary;

proxy_set_header Host $squignix_upstream_host;
# "Pragma" ends up with things like "no-cache" in it, which also cramps our style
proxy_set_header Pragma '';
# every squignix a request has gone through, which is how loops are noticed (see "http.inc")
proxy_set_header X-Squignix $squignix_chain;

# HSTS is good, but it really cramps our style (and makes wget sad)
# this is a response header, so it has to be hidden (blanking it with "proxy_set_header" only edits the request we send)
proxy_hide_header Strict-Transport-Security;

# "X-Cache-Status" is the de facto equivalent of "Cache-Status" (from before RFC 9211), and gets the same treatment: if there is a cache upstream of us, its value is kept and ours comes after it
# (a second header line is the same as a comma-separated list, per RFC 9110)
add_header X-Cache-Status $upstream_cache_status;
add_header Cache-Status $squignix_cache_status;

# avoid "Error reading from server - read (104: Connection reset by peer)" when returning *many* cache hits concurrently
keepalive_timeout 0;

# KNOB: where our access log goes (a "server" that sets "access_log" does not also log to the outer one)
access_log /var/log/nginx/access.log squignix;

if ($squignix_loop) {
	return 429 'Squignix Redirecting To Itself\n';
}
