# Why?

I'm not a fan of configuring [Squid](http://www.squid-cache.org/), and the NGINX configuration format has always seemed simpler.

When I saw the cute hack of doing `proxy_pass http://$host;`, I couldn't resist trying it, especially since I haven't been 100% satisfied with [Apt-Cacher NG](https://www.unix-ag.uni-kl.de/~bloch/acng/) either.

The configuration I've ended up with is probably a tad overaggressive about caching things (I haven't been testing it for very long, after all!), but it's speeding things up, so I'm happy with it anyhow!

# Usage

This is how I use it -- your mileage may vary.

```console
$ docker volume create \
	--driver local \
	--opt type=tmpfs \
	--opt device=tmpfs \
	--opt o=size=1048576k \
	squignix
```

(The size of this `tmpfs` controls how much RAM will be used for cache and also how much cache will be available, but `max_size` has to be set to a slightly lower value since NGINX will burst beyond the `max_size` and then reign it back in.  If having the cache in RAM isn't your thing or you want a different upper limit, set `SQUIGNIX_CACHE_MAX_SIZE` (see below) to your desired value.)

```console
$ docker run -dit --name squignix -v squignix:/var/cache/nginx tianon/squignix
```

Once I've got that running, I add something like this to my [rawdns](https://github.com/tianon/rawdns#readme) configuration:

```json
	"deb.debian.org.": {
		"type": "static",
		"cnames": [ "squignix.docker" ],
		"nameservers": [ "127.0.0.1" ]
	},
	"dl-cdn.alpinelinux.org.": {
		"type": "static",
		"cnames": [ "squignix.docker" ],
		"nameservers": [ "127.0.0.1" ]
	},
	...
```

Since both my host and all my containers are configured to point at rawdns, this works transparently.  There are other ways to accomplish this, but they'll be left as an exercise for the reader.

(Squignix proxies *whatever hostname the client asks for*, so it is an open proxy to anything it can reach, including your private network; only expose it to networks you'd trust with that.)

# Configuration

These environment variables are templated into the configuration when the container starts:

- `SQUIGNIX_CACHE_PATH` (`/var/cache/nginx`) and `SQUIGNIX_CACHE_MAX_SIZE` (`800m`) are the directory and `max_size` of `proxy_cache_path`
- `SQUIGNIX_RESOLVER` (`1.1.1.1 1.0.0.1 ipv6=off`) is the [`resolver`](https://nginx.org/en/docs/http/ngx_http_core_module.html#resolver) used to look up whatever hostnames clients ask for, which is deliberately *not* the container's own DNS (that is usually what sent the traffic here in the first place)

Two behaviors worth knowing about before the comments in [`common.inc`](common.inc), [`transparent.inc`](transparent.inc), and [`debian-snapshot.inc`](debian-snapshot.inc) tell you the rest:

- if the origin errors, times out, or answers `429`, whatever is in the cache is served instead, even if it is stale (an outage can go unnoticed, and a file removed upstream keeps being served until it falls out of the cache)
- squignix instances can be chained (one as the origin of another): each adds its own name (its `$hostname`, which is the container ID in Docker) to an `X-Squignix` header that every origin sees, and a request that comes back to an instance already listed is refused with `429`

The Debian snapshot support needs NGINX 1.27.3 or newer (for the `resolve` parameter of `upstream ... server`); the rest is accepted by older versions too (`test/check-config.sh` checks that on 1.27.2 and 1.26.3 on every push, using nothing but `nginx -t`).

# Adding squignix to an NGINX that is already serving other things

Clone this repository into your NGINX configuration as `conf.d/squignix` (`conf.d/*.conf` doesn't recurse, so nothing in it is loaded until you ask):

```console
$ git clone https://github.com/tianon/squignix.git /etc/nginx/conf.d/squignix
```

Files NGINX reads end in `.conf` and files they `include` end in `.inc`, so [`servers.conf`](servers.conf) (what the Docker image runs: a catch-all server, plus one for `snapshot.debian.org`) and [`stream-tls.conf`](stream-tls.conf) (optional TLS passthrough on `443`) are the two to symlink or copy into `conf.d/` and `stream-conf.d/`.  To use squignix for only *some* hostnames, write your own `server` blocks instead:

```nginx
include conf.d/squignix/http.inc;
include conf.d/squignix/debian-snapshot-http.inc; # only needed for debian-snapshot.inc below

# transparent proxy and cache for these hostnames
server {
	listen 80;
	server_name .debian.org .ubuntu.com dl-cdn.alpinelinux.org;
	include conf.d/squignix/transparent.inc;
}

# optional, and more specific than ".debian.org" so it wins for this name
server {
	listen 80;
	server_name snapshot.debian.org;
	include conf.d/squignix/debian-snapshot.inc;
}
```

You provide two small files next to the clone, since both are about *your* setup (the [`Dockerfile`](Dockerfile) shows what the image puts in them): `conf.d/squignix-cache.inc` (a `proxy_cache_path` with `keys_zone=squignix:10m`) and `conf.d/squignix-resolver.inc` (a `resolver`).

Everything squignix defines is prefixed `squignix`, and everything that changes behavior is scoped to the `server` that includes `transparent.inc` or `debian-snapshot.inc`, so your other servers are unaffected.  The one thing to watch for is that `proxy_set_header` and `add_header` in a `location` replace *all* of the ones from the `server`, so a `location` you add to a squignix server must not use either (or must repeat all of them).  The comments at the top of each file say what you are likely to want to change, and if the clone isn't at `conf.d/squignix`, `grep -rn conf.d/squignix` finds every path to adjust.

# Tests

```console
$ docker run --rm tianon/squignix squignix-test
```

runs the configuration in the image in a throwaway NGINX, against fake origins and a fake DNS server on loopback (it installs `bash`, `curl`, and `perl` into the throwaway container first, so it needs network access).  Without Docker, `test/run.sh` does the same with a local `nginx` 1.27.3+ (set `NGINX_BIN` if it isn't in your `PATH`), `curl`, and `perl`.  Both run on every push, along with `test/in-docker.sh` against stock `nginx` images and `test/check-config.sh` against old ones (see [`.github/workflows/test.yml`](.github/workflows/test.yml)).
