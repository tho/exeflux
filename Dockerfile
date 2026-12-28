# exeflux: Miniflux + PostgreSQL on exeslim, in two flavors. See README.md.
#
#   docker build --target exe -t exeflux:exe .
#   docker build --target tailscale -t exeflux:tailscale .

# Immutable <date>.<run>.<attempt> tag; exeslim's <date> tag moves.
ARG BASE=ghcr.io/tho/exeslim:2026-11-26.43.1
FROM ${BASE} AS common
SHELL ["/bin/bash", "-euxo", "pipefail", "-c"]

ARG MINIFLUX_VERSION=2.3.7
ARG MINIFLUX_SHA256=90090bb08a5d7775ce417b00c4be64cc73ac04d1b6e8868f28ef148eae0f2811

RUN curl -fsSLo /tmp/miniflux.deb \
		"https://github.com/miniflux/v2/releases/download/${MINIFLUX_VERSION}/miniflux_${MINIFLUX_VERSION}_amd64.deb" \
	&& echo "${MINIFLUX_SHA256}  /tmp/miniflux.deb" | sha256sum -c - \
	&& apt-get update \
	&& DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
		postgresql-16 /tmp/miniflux.deb \
		unattended-upgrades update-notifier-common \
	&& apt-get clean \
	&& rm -rf /var/lib/apt/lists/* /tmp/miniflux.deb \
	# exeslim empties this after its last apt layer; keep it empty after ours.
	&& : >/etc/machine-id

# exeslim masks these; turn them back on, rebooting when an upgrade needs it.
RUN systemctl unmask apt-daily.timer apt-daily-upgrade.timer unattended-upgrades.service \
	&& systemctl enable apt-daily.timer apt-daily-upgrade.timer unattended-upgrades.service \
	&& printf '%s\n' \
		'APT::Periodic::Update-Package-Lists "1";' \
		'APT::Periodic::Unattended-Upgrade "1";' >/etc/apt/apt.conf.d/20auto-upgrades \
	&& echo 'Unattended-Upgrade::Automatic-Reboot "true";' >/etc/apt/apt.conf.d/52exeflux-reboot \
	&& rm /etc/apt/apt.conf.d/docker-disable-periodic-update

# Postgres over its socket with peer authentication: the kernel reports the
# connecting UID, nss-systemd names it svc-miniflux (the unit's dynamic user),
# and pg_ident maps that name to the miniflux role. root is mapped too, for
# miniflux -create-admin, -flush-sessions and upgrade-miniflux. No password,
# and no other user can connect as miniflux. Inserted first: the stock
# "local all all peer" line would otherwise match and fail without the map.
# Socket only: listen_addresses='' drops the default loopback TCP listener,
# which the tailscale flavor's userspace networking would otherwise expose to
# tailnet peers. Nothing here speaks TCP to Postgres.
RUN sed -i '1i local miniflux miniflux peer map=svc' /etc/postgresql/16/main/pg_hba.conf \
	&& printf '%s\n' 'svc svc-miniflux miniflux' 'svc root miniflux' >>/etc/postgresql/16/main/pg_ident.conf \
	&& echo "listen_addresses = ''" >/etc/postgresql/16/main/conf.d/10-exeflux-socket-only.conf \
	&& pg_ctlcluster 16 main start \
	&& runuser -u postgres -- psql -v ON_ERROR_STOP=1 \
		-c 'CREATE ROLE miniflux LOGIN' \
		-c 'CREATE DATABASE miniflux OWNER miniflux' \
	&& pg_ctlcluster 16 main stop

# POLLING_FREQUENCY is how often due feeds are looked for, not how often a feed
# is fetched (at most hourly). At the default 60 a feed is due seconds after the
# next check and waits for the one after. POLLING_LIMIT_PER_HOST is per check.
RUN printf '%s\n' \
		'DATABASE_URL=postgres://miniflux@/miniflux?host=/var/run/postgresql&sslmode=disable' \
		'AUTH_PROXY_USER_CREATION=1' \
		'DISABLE_LOCAL_AUTH=1' \
		'HTTPS=1' \
		'MEDIA_PROXY_MODE=all' \
		'FETCH_YOUTUBE_WATCH_TIME=1' \
		'POLLING_FREQUENCY=10' \
		'POLLING_LIMIT_PER_HOST=4' >>/etc/miniflux.conf

COPY --chmod=0644 svc-miniflux.service /etc/systemd/system/
COPY --chmod=0755 upgrade-miniflux /usr/local/sbin/
RUN systemctl disable miniflux.service \
	&& systemctl enable svc-miniflux.service

FROM common AS exe

# Port 8000 is exeslim's EXPOSEd default, so https://$VM.exe.xyz/ lands here.
# The exe.dev proxy arrives over loopback.
RUN printf '%s\n' \
		'LISTEN_ADDR=127.0.0.1:8000' \
		'AUTH_PROXY_HEADER=X-ExeDev-Email' \
		'TRUSTED_REVERSE_PROXY_NETWORKS=127.0.0.1/32' >>/etc/miniflux.conf

# BASE_URL and the admin differ per VM, so first boot sets them. Miniflux is
# skipped, not failed, until that has worked.
COPY --chmod=0755 exeflux-setup /usr/local/sbin/
COPY --chmod=0644 exeflux-setup.service /etc/systemd/system/
RUN mkdir /etc/systemd/system/svc-miniflux.service.d \
	&& printf '%s\n' '[Unit]' 'ConditionPathExists=/var/lib/exeflux/setup-done' \
		>/etc/systemd/system/svc-miniflux.service.d/10-exeflux-setup.conf \
	&& systemctl enable exeflux-setup.service

LABEL org.opencontainers.image.title="exeflux" \
	org.opencontainers.image.description="Miniflux and PostgreSQL on exeslim, served through the exe.dev proxy."

FROM common AS tailscale

ARG TAILSCALE_VERSION=1.104.6
ARG TAILSCALE_KEY_SHA256=3e03dacf222698c60b8e2f990b809ca1b3e104de127767864284e6c228f1fb39

RUN . /etc/os-release \
	&& curl -fsSLo /usr/share/keyrings/tailscale-archive-keyring.gpg \
		https://pkgs.tailscale.com/stable/ubuntu/${VERSION_CODENAME}.noarmor.gpg \
	&& echo "${TAILSCALE_KEY_SHA256}  /usr/share/keyrings/tailscale-archive-keyring.gpg" | sha256sum -c - \
	&& curl -fsSLo /etc/apt/sources.list.d/tailscale.list \
		https://pkgs.tailscale.com/stable/ubuntu/${VERSION_CODENAME}.tailscale-keyring.list \
	&& apt-get update \
	&& DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
		"tailscale=${TAILSCALE_VERSION}" \
	&& apt-get clean \
	&& rm -rf /var/lib/apt/lists/* \
	&& : >/etc/machine-id

# A socket in the unit's RuntimeDirectory=, 0660 to the dynamic user, so only
# root (tailscaled) reaches it: no port for the exe.dev proxy or a local process
# to find. Miniflux reports a socket peer as 127.0.0.1.
#
# Userspace networking: no TUN device or interface, and the VM gets no route
# into the tailnet. Serve runs inside tailscaled and is all this flavor uses.
# Peers' connections to the node's ports land on 127.0.0.1, so no service may
# listen on loopback TCP: Miniflux and Postgres are socket only.
RUN printf '%s\n' \
		'LISTEN_ADDR=/run/miniflux/miniflux.sock' \
		'AUTH_PROXY_HEADER=Tailscale-User-Login' \
		'TRUSTED_REVERSE_PROXY_NETWORKS=127.0.0.1/32' >>/etc/miniflux.conf \
	&& sed -i 's/^FLAGS=.*/FLAGS="--tun=userspace-networking"/' /etc/default/tailscaled \
	&& systemctl enable tailscaled.service

LABEL org.opencontainers.image.title="exeflux" \
	org.opencontainers.image.description="Miniflux and PostgreSQL on exeslim, served over Tailscale Serve."
