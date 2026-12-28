#!/usr/bin/env bash
# Test exeflux-setup in booted containers of the exe flavor.
#
# Usage: ci/test-setup.sh <image>
#
# Real systemd, Postgres and Miniflux. Reflection is a TLS server in the
# container, under its real name and trusted through the CA store; `new --env`
# is the profile file exe.dev writes. Boots run in parallel.

# shellcheck disable=SC2317,SC2329 # wait_for calls functions by name

set -euo pipefail

readonly image="${1:?usage: ci/test-setup.sh <image>}"
readonly prefix="exeflux-setup-$$"
tmp="$(mktemp -d)"
readonly tmp
pids=()
cleanup() {
	if ((${#pids[@]} > 0)); then
		kill "${pids[@]}" 2>/dev/null || true
		wait "${pids[@]}" 2>/dev/null || true
	fi
	docker rm -f "$prefix-env" "$prefix-reflection" "$prefix-plus" "$prefix-pending" >/dev/null 2>&1 || true
	rm -rf -- "$tmp"
}
trap cleanup EXIT

fail() {
	echo "FAIL [${c:-main}]: $*" >&2
	docker exec "$c" journalctl -b --no-pager -u exeflux-setup -u svc-miniflux -u reflection | tail -n 60 >&2 || true
	exit 1
}
in_vm() { docker exec "$c" "$@"; }
sql() { in_vm runuser -u postgres -- psql miniflux -tAc "$1"; }
active() { [[ $(in_vm systemctl is-active svc-miniflux) == active ]]; }
wait_for() { # seconds, command...
	local end=$((SECONDS + $1))
	shift
	until "$@"; do
		((SECONDS < end)) || fail "timed out waiting for: $*"
		sleep 0.5
	done
}
booted() { [[ $(in_vm systemctl is-system-running 2>/dev/null) =~ ^(running|degraded)$ ]]; }
# The unit found setup done and did not run the script.
skipped() { [[ $(in_vm systemctl show -P Result exeflux-setup) == exec-condition ]]; }
# The status and target of a visit, signed in as $1 by the exe.dev proxy.
visit() {
	in_vm curl -s -o /dev/null -w '%{http_code} %{redirect_url}' \
		-H "X-ExeDev-Email: $1" http://127.0.0.1:8000/
}
refused() { # expected message, command...
	local want="$1" out
	shift
	! out="$(in_vm "$@" 2>&1 </dev/null)" || fail "accepted: $*"
	[[ $out == *"$want"* ]] || fail "refused for another reason: $*: $out"
}
boot() { # optional --env line
	local env_mount=()
	if [[ -n ${1-} ]]; then
		printf '%s\n' "$1" >"$tmp/$c.sh"
		env_mount=(-v "$tmp/$c.sh:/etc/profile.d/exe-env.sh:ro")
	fi
	docker run -d --name "$c" --hostname "test-vm.exe.xyz" --privileged \
		--tmpfs /run --tmpfs /run/lock --add-host reflection.int.exe.xyz:127.0.0.1 \
		"${env_mount[@]}" "$image" >/dev/null
	wait_for 120 booted
}

# The admin comes from --env; then what a rerun by hand does.
test_env() {
	c="$prefix-env"
	boot "export EXEFLUX_ADMIN='Owner@example.com' OTHER='two words'"
	wait_for 60 active
	[[ $(sql 'SELECT username, is_admin FROM users') == 'owner@example.com|t' ]] || fail "no admin from --env"
	[[ $(visit Owner@example.com) == 302\ */unread ]] ||
		fail "the admin is not signed in: $(visit Owner@example.com)"
	[[ $(sql 'SELECT count(*) FROM users') == 1 ]] || fail "the visit created a second user"
	in_vm grep -qx 'BASE_URL=https://test-vm.exe.xyz' /etc/miniflux.conf || fail "wrong BASE_URL"
	[[ $(in_vm stat -c '%U %a' /etc/miniflux.conf) == 'root 600' ]] || fail "miniflux.conf is not root only"

	# Bad input changes nothing and leaves Miniflux running.
	local before bad
	before="$(in_vm sha256sum /etc/miniflux.conf)"
	for bad in not-an-email a@b@c $'x@example.com\nDISABLE_LOCAL_AUTH=0'; do
		refused "not an email address" env EXEFLUX_ADMIN="$bad" exeflux-setup
	done
	for bad in ftp://x.example nonsense; do
		refused "not a base URL" env EXEFLUX_BASE_URL="$bad" exeflux-setup
	done
	refused "Miniflux refuses these settings" env EXEFLUX_BASE_URL=https://x:abc exeflux-setup
	local out
	! out="$(in_vm env EXEFLUX_ADMIN=me+rss@example.com EXEFLUX_BASE_URL=https://x:abc exeflux-setup 2>&1 </dev/null)" ||
		fail "accepted bad URL with + admin"
	[[ $out == *"Miniflux refuses these settings"* && $out != *"warning:"* ]] ||
		fail "unexpected output for + admin with bad URL: $out"
	for bad in -x stray; do
		refused "usage:" exeflux-setup "$bad"
	done
	[[ $(in_vm sha256sum /etc/miniflux.conf) == "$before" ]] || fail "bad input changed miniflux.conf"
	active || fail "bad input stopped Miniflux"

	# A rerun replaces its own settings and keeps the rest.
	in_vm bash -c 'echo POLLING_FREQUENCY=15 >>/etc/miniflux.conf'
	in_vm grep -vE '^(BASE_URL|CREATE_ADMIN|ADMIN_USERNAME|ADMIN_PASSWORD)=' /etc/miniflux.conf >"$tmp/kept"
	in_vm env EXEFLUX_ADMIN=second@example.com EXEFLUX_BASE_URL=https://rss.example.com/feeds exeflux-setup >/dev/null || fail "rerun failed"
	in_vm grep -vE '^(BASE_URL|CREATE_ADMIN|ADMIN_USERNAME|ADMIN_PASSWORD)=' /etc/miniflux.conf | cmp - "$tmp/kept" ||
		fail "the rerun changed other settings"
	[[ $(in_vm grep -E '^(BASE_URL|ADMIN_USERNAME)=' /etc/miniflux.conf) == $'BASE_URL=https://rss.example.com/feeds\nADMIN_USERNAME=second@example.com' ]] ||
		fail "the rerun did not replace its settings"
	[[ $(sql "SELECT is_admin FROM users WHERE username = 'second@example.com'") == t ]] || fail "no second admin"

	# Changing only the URL keeps the admin and password untouched.
	local pw
	pw="$(in_vm grep '^ADMIN_PASSWORD=' /etc/miniflux.conf)"
	in_vm env EXEFLUX_BASE_URL=https://rss.example.com exeflux-setup >/dev/null || fail "URL alone failed"
	in_vm grep -qx ADMIN_USERNAME=second@example.com /etc/miniflux.conf || fail "URL alone changed the admin"
	[[ $(in_vm grep '^ADMIN_PASSWORD=' /etc/miniflux.conf) == "$pw" ]] || fail "URL alone churned ADMIN_PASSWORD"

	# Changing only the admin keeps the URL.
	in_vm env EXEFLUX_ADMIN=third@example.com exeflux-setup >/dev/null || fail "admin alone failed"
	in_vm grep -qx 'BASE_URL=https://rss.example.com' /etc/miniflux.conf || fail "admin alone changed the URL"

	# A later boot keeps the answers rather than going back to --env.
	docker restart "$c" >/dev/null
	wait_for 120 booted
	wait_for 60 active
	in_vm grep -qx 'BASE_URL=https://rss.example.com' /etc/miniflux.conf || fail "a reboot changed the URL"
	wait_for 10 skipped
	echo "ok: --env, bad input, rerun, reboot"
}

# Reflection unreachable, then refusing, then answering: Miniflux waits and
# then starts by itself.
test_reflection() {
	c="$prefix-reflection"
	boot
	wait_for 30 in_vm bash -c 'journalctl -u exeflux-setup | grep -q "no admin email"'
	in_vm bash -c 'journalctl -u exeflux-setup | grep -q "Reflection did not answer"' || fail "no reason logged"
	! active || fail "Miniflux runs without an admin"
	! in_vm curl -s -o /dev/null http://127.0.0.1:8000/ || fail "something answers on port 8000"
	[[ $(in_vm systemctl show -P RestartUSec exeflux-setup) == 1min ]] || fail "setup does not retry every minute"

	in_vm bash -euc '
		mkdir /srv/reflection && cd /srv/reflection
		openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=reflection.int.exe.xyz \
			-addext subjectAltName=DNS:reflection.int.exe.xyz -keyout key.pem -out cert.pem 2>/dev/null
		cp cert.pem /usr/local/share/ca-certificates/reflection.crt
		update-ca-certificates >/dev/null 2>&1
		cat >server.py <<-"PY"
			import http.server, os, ssl
			class H(http.server.BaseHTTPRequestHandler):
			    def do_GET(self):
			        if self.path != "/email":
			            self.send_error(404)
			            return
			        ok = os.path.exists("email.json")
			        body = open("email.json", "rb").read() if ok else b"email field not enabled\n"
			        self.send_response(200 if ok else 403)
			        self.send_header("Content-Length", str(len(body)))
			        self.end_headers()
			        self.wfile.write(body)
			s = http.server.HTTPServer(("127.0.0.1", 443), H)
			t = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
			t.load_cert_chain("cert.pem", "key.pem")
			s.socket = t.wrap_socket(s.socket, server_side=True)
			s.serve_forever()
		PY
		systemd-run -q --unit=reflection --working-directory=/srv/reflection python3 server.py
		# Not a minute per retry here.
		mkdir -p /run/systemd/system/exeflux-setup.service.d
		printf "[Service]\nRestartSec=1s\n" >/run/systemd/system/exeflux-setup.service.d/test.conf
		systemctl daemon-reload'
	# The pending retry keeps its minute; this starts one now.
	in_vm systemctl restart --no-block exeflux-setup
	wait_for 30 in_vm bash -c 'journalctl -u exeflux-setup | grep -q "HTTP 403.*email field not enabled"'
	! active || fail "Miniflux runs without an admin"

	in_vm bash -c 'printf "{\n  \"email\": \"vm.owner@example.com\"\n}\n" >/srv/reflection/email.new && mv /srv/reflection/email.new /srv/reflection/email.json'
	wait_for 60 active
	[[ $(sql 'SELECT username, is_admin FROM users') == 'vm.owner@example.com|t' ]] || fail "no admin from Reflection"
	[[ $(in_vm systemctl is-active exeflux-setup) == inactive ]] || fail "setup did not finish"

	# Other replies: plain text is fine, two addresses are not.
	in_vm rm /var/lib/exeflux/setup-done
	in_vm bash -c 'echo plain@example.com >/srv/reflection/email.json'
	in_vm exeflux-setup -n >/dev/null || fail "plain text reply refused"
	in_vm grep -qx ADMIN_USERNAME=plain@example.com /etc/miniflux.conf || fail "plain text reply misread"
	in_vm rm /var/lib/exeflux/setup-done
	in_vm bash -c 'echo "[\"a@example.com\",\"b@example.com\"]" >/srv/reflection/email.json'
	refused "does not hold exactly one email address" exeflux-setup -n

	# A hostname without a domain gives no URL.
	in_vm sed -i /^BASE_URL=/d /etc/miniflux.conf
	in_vm bash -c 'echo 127.0.0.1 short >>/etc/hosts; hostname short'
	refused "hostname has no domain: short" env EXEFLUX_ADMIN=a@example.com exeflux-setup -n
	echo "ok: Reflection down, refusing, answering"
}

# Miniflux cannot create this admin, and would not start if told to.
test_plus() {
	c="$prefix-plus"
	boot "export EXEFLUX_ADMIN='me+rss@example.com' EXEFLUX_BASE_URL='https://rss.example.com'"
	wait_for 60 active
	in_vm bash -c 'journalctl -u exeflux-setup | grep -q "warning: Miniflux cannot create an admin"' || fail "no warning"
	in_vm grep -qx 'BASE_URL=https://rss.example.com' /etc/miniflux.conf || fail "EXEFLUX_BASE_URL ignored"
	[[ $(visit me+rss@example.com) == 302\ */unread ]] || fail "the owner cannot sign in"
	# The README's way to promote.
	sql "UPDATE users SET is_admin = true WHERE username = LOWER('me+rss@example.com')" | grep -qx 'UPDATE 1' || fail "cannot promote"
	echo "ok: address Miniflux refuses"
}

# The pending retry has come and gone.
retried() {
	[[ $(in_vm systemctl show -P NRestarts exeflux-setup) -ge 1 &&
		$(in_vm systemctl is-active exeflux-setup) == inactive ]]
}

# Setup by hand while a retry is pending: the retry must not undo it.
test_pending() {
	c="$prefix-pending"
	boot
	in_vm bash -euc '
		mkdir -p /run/systemd/system/exeflux-setup.service.d
		printf "[Service]\nRestartSec=8s\n" >/run/systemd/system/exeflux-setup.service.d/test.conf
		systemctl daemon-reload
		systemctl restart exeflux-setup || true'
	[[ $(in_vm systemctl show -P SubState exeflux-setup) == auto-restart* ]] || fail "no retry is pending"
	in_vm env EXEFLUX_ADMIN=me+rss@example.com EXEFLUX_BASE_URL=https://rss.example.com exeflux-setup >/dev/null 2>&1 || fail "setup by hand failed"
	active || fail "setup by hand did not start Miniflux"
	wait_for 20 retried
	wait_for 10 skipped
	in_vm grep -qx 'BASE_URL=https://rss.example.com' /etc/miniflux.conf || fail "the retry undid setup by hand"
	# A URL-only rerun keeps the admin untouched and does not re-warn for +.
	local err
	err="$(in_vm env EXEFLUX_BASE_URL=https://two.example.com exeflux-setup 2>&1 >/dev/null)" || fail "URL alone failed: $err"
	[[ -z $err ]] || fail "URL alone emitted unexpected stderr: $err"
	in_vm grep -qx 'BASE_URL=https://two.example.com' /etc/miniflux.conf || fail "URL ignored"
	echo "ok: pending retry, URL-only rerun"
}

test_env & pids+=($!)
test_reflection & pids+=($!)
test_plus & pids+=($!)
test_pending & pids+=($!)
rc=0
for i in "${!pids[@]}"; do wait "${pids[i]}" || rc=1; unset 'pids[i]'; done
exit "$rc"
