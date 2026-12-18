# the "resolve" parameter of "upstream ... server" (used for snapshot.debian.org) is NGINX 1.27.3+
FROM nginx:alpine

# this variable controls the directory parameter of "proxy_cache_path" (https://nginx.org/en/docs/http/ngx_http_proxy_module.html#proxy_cache_path)
ENV SQUIGNIX_CACHE_PATH /var/cache/nginx
# this variable controls the "max_size" parameter of "proxy_cache_path" (https://nginx.org/en/docs/http/ngx_http_proxy_module.html#proxy_cache_path)
ENV SQUIGNIX_CACHE_MAX_SIZE 800m
# this variable controls the "resolver" directive (https://nginx.org/en/docs/http/ngx_http_core_module.html#resolver); the "ipv6=off" is because docker + ipv6 = bad vibes
ENV SQUIGNIX_RESOLVER 1.1.1.1 1.0.0.1 ipv6=off

RUN set -eux; \
# pre-seed our templating
	mkdir /etc/nginx/templates; \
	echo 'proxy_cache_path ${SQUIGNIX_CACHE_PATH} levels=1:2 keys_zone=squignix:10m inactive=365d max_size=${SQUIGNIX_CACHE_MAX_SIZE} use_temp_path=off;' > /etc/nginx/templates/squignix-cache.inc.template; \
	echo 'resolver ${SQUIGNIX_RESOLVER};' > /etc/nginx/templates/squignix-resolver.inc.template; \
# pre-generate with the defaults for compatibility with read-only containers
	for template in /etc/nginx/templates/*.template; do \
		envsubst '${SQUIGNIX_CACHE_PATH} ${SQUIGNIX_CACHE_MAX_SIZE} ${SQUIGNIX_RESOLVER}' < "$template" | tee "/etc/nginx/conf.d/$(basename "$template" .template)"; \
	done; \
	\
# use more workers
	sed -ri -e 's/^worker_processes.*$/worker_processes auto;/g' /etc/nginx/nginx.conf; \
	grep -n 'worker_processes auto' /etc/nginx/nginx.conf; \
	\
# naming this to match https://github.com/nginxinc/docker-nginx/commit/b053826f5ddc6cccd43ada260c8077744319363d (but in a way that supports a read-only container)
	mkdir /etc/nginx/stream-conf.d; \
	{ \
		echo; \
		echo 'stream {'; \
		echo '  include /etc/nginx/stream-conf.d/*.conf;'; \
		echo '}'; \
	} >> /etc/nginx/nginx.conf; \
	\
	apkArch="$(apk --print-arch)"; \
	case "$apkArch" in \
		ppc64le | s390x) echo 'server_names_hash_bucket_size 64;' >> "/etc/nginx/conf.d/$apkArch.conf" ;; \
	esac

# this repository is meant to be cloned into "conf.d/squignix" (see the README), so that is what the image gets (just the parts NGINX needs)
COPY *.inc *.conf /etc/nginx/conf.d/squignix/
# the tests come along too (they are tiny), so they can be run against exactly what is in the image: "docker run --rm IMAGE squignix-test"
COPY test/ /etc/nginx/conf.d/squignix/test/
# and, as the README suggests, the two entry points are symlinked from where NGINX looks for them (replacing the stock "default.conf")
RUN set -eux; \
	ln -sf squignix/servers.conf /etc/nginx/conf.d/default.conf; \
	ln -sf ../conf.d/squignix/stream-tls.conf /etc/nginx/stream-conf.d/tls.conf; \
	ln -s /etc/nginx/conf.d/squignix/test/in-docker.sh /usr/local/bin/squignix-test; \
	nginx-debug -t

EXPOSE 80 443 11371
