FROM rpios-trixie-armv6
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
		build-essential dpkg-dev git patch pkgconf \
		libjpeg62-turbo-dev libevent-dev libbsd-dev libgpiod-dev libsystemd-dev \
		python3-dev python3-build python3-installer python3-setuptools python3-wheel \
	&& rm -rf /var/lib/apt/lists/*
