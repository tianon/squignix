#!/bin/sh
set -eu

# runs the integration tests inside a Docker container that has NGINX in it, whether that is our image (where this is installed as "squignix-test") or a plain "nginx" one with this repository mounted in:
#   docker run --rm tianon/squignix squignix-test
#   docker run --rm --volume "$PWD":/squignix:ro nginx:mainline /squignix/test/in-docker.sh
#
# the images are deliberately small, so the tests' dependencies are installed into the (throwaway) container when the tests are asked for
# that is bash, curl, perl, and openssl, plus (on Alpine) GNU versions of a few tools that BusyBox does a little differently
# (Debian images already have bash and a "perl-base" that is enough for the fake servers, so they only need curl and openssl)
if command -v apk > /dev/null; then
	apk add --no-cache --quiet bash coreutils curl grep openssl perl sed
elif command -v apt-get > /dev/null; then
	export DEBIAN_FRONTEND=noninteractive
	apt-get update -qq
	apt-get install -y -qq --no-install-recommends curl openssl > /dev/null
else
	echo >&2 'error: neither "apk" nor "apt-get" found, so the dependencies of the tests (bash, curl, perl, openssl) have to be installed some other way'
	exit 1
fi

exec "$(dirname "$(readlink -f "$0")")/run.sh" "$@"
