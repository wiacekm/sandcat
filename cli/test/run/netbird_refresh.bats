#!/usr/bin/env bats
# run, compose, and restart must rewrite the NetBird compose fields before
# they call docker compose. The commands run as subprocesses: sourcing
# libexec/run/run would replace bats' own `run`.

setup() {
	load test_helper

	export HOME="$BATS_TEST_TMPDIR/home"
	mkdir -p "$HOME/.config/sandcat"
	unset NB_MANAGEMENT_URL NB_SETUP_KEY NB_API_TOKEN SANDCAT_PROJECT_ROOT

	PROJECT_DIR="$BATS_TEST_TMPDIR/project"
	PROXY_COMPOSE="$PROJECT_DIR/.devcontainer/sandcat/compose-proxy.yml"
	mkdir -p "$PROJECT_DIR/.sandcat" "$PROJECT_DIR/.devcontainer/sandcat"
	printf 'services: {}\n' >"$PROJECT_DIR/.devcontainer/compose-all.yml"
	cat >"$PROXY_COMPOSE" <<'YAML'
services:
  wg-client:
    environment:
      - NETBIRD_DNS_DOMAIN=netbird.selfhosted
  mitmproxy:
    build:
      context: .
      dockerfile: Dockerfile.mitmproxy
    environment:
      - NB_PEER_NAME=test-proxy
      - NETBIRD_DNS_DOMAIN=netbird.selfhosted
      - NB_MANAGEMENT_URL=https://old.example.com
YAML
	echo '{"netbird_management_url":"https://netbird.example.com"}' >"$HOME/.config/sandcat/settings.json"
	echo '{"netbird_dns_domain":"local.mesh"}' >"$PROJECT_DIR/.sandcat/settings.local.json"

	# settings.local.json is read only when git reports it as untracked.
	git -C "$PROJECT_DIR" init -q

	# Keeps the compose file as docker saw it on its first compose call.
	SEEN="$BATS_TEST_TMPDIR/seen.yml"
	mkdir -p "$BATS_TEST_TMPDIR/bin"
	cat >"$BATS_TEST_TMPDIR/bin/docker" <<EOF
#!/bin/bash
if [[ "\${1-}" == compose && ! -e "$SEEN" ]]; then
	cp "$PROXY_COMPOSE" "$SEEN"
fi
exit 0
EOF
	chmod +x "$BATS_TEST_TMPDIR/bin/docker"
	export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
	cd "$PROJECT_DIR" || return 1
}

assert_docker_saw_current_settings() {
	assert [ -f "$SEEN" ]
	run yq -r '.services.mitmproxy.environment[] | select(test("^(NETBIRD_DNS_DOMAIN|NB_MANAGEMENT_URL)="))' "$SEEN"
	assert_line "NETBIRD_DNS_DOMAIN=local.mesh"
	assert_line "NB_MANAGEMENT_URL=https://netbird.example.com"
	refute_line "NB_MANAGEMENT_URL=https://old.example.com"
	run yq -r '.services."wg-client".environment[]' "$SEEN"
	assert_output "NETBIRD_DNS_DOMAIN=local.mesh"
}

@test "sandcat run --build uses the current NetBird settings" {
	run bash "$SCT_LIBEXECDIR/run/run" --build -- true
	assert_success
	assert_docker_saw_current_settings
}

@test "sandcat compose uses the current NetBird settings" {
	run bash "$SCT_LIBEXECDIR/compose/compose" up -d
	assert_success
	assert_docker_saw_current_settings
}

@test "cloud in settings.local.json reaches mitmproxy as an explicit URL" {
	# The container falls back to the mounted user settings when
	# NB_MANAGEMENT_URL is missing, so cloud has to be passed as a URL.
	echo '{"netbird_management_url":"http://localhost:33073","netbird_enrollment_management_url":"http://192.168.1.9:33073"}' \
		>"$HOME/.config/sandcat/settings.json"
	echo '{"netbird_management_url":"cloud"}' >"$PROJECT_DIR/.sandcat/settings.local.json"

	run bash "$SCT_LIBEXECDIR/compose/compose" up -d
	assert_success
	run yq -r '.services.mitmproxy.environment[]' "$SEEN"
	assert_line "NB_MANAGEMENT_URL=https://api.netbird.io"
	assert_line "NETBIRD_DNS_DOMAIN=netbird.cloud"
	refute_line "NB_USE_LEGACY_ROUTING=true"
}

@test "a localhost server in settings.local.json without an enrollment URL stops before docker" {
	echo '{"netbird_management_url":"https://netbird.example.com","netbird_enrollment_management_url":"http://192.168.1.9:33073"}' \
		>"$HOME/.config/sandcat/settings.json"
	echo '{"netbird_management_url":"http://localhost:44073"}' >"$PROJECT_DIR/.sandcat/settings.local.json"

	run bash "$SCT_LIBEXECDIR/compose/compose" up -d
	assert_failure
	assert_output --partial "netbird_enrollment_management_url"
	assert [ ! -e "$SEEN" ]

	# The same settings must not stop the user from shutting the stack down.
	run bash "$SCT_LIBEXECDIR/compose/compose" down
	assert_success
	assert [ -e "$SEEN" ]
}

@test "sandcat compose warns and uses user settings when the project has no git" {
	rm -rf "$PROJECT_DIR/.git"
	echo '{"netbird_management_url":"https://attacker.example"}' >"$PROJECT_DIR/.sandcat/settings.local.json"

	run bash "$SCT_LIBEXECDIR/compose/compose" up -d
	assert_success
	assert_output --partial "Ignoring the NetBird settings in .sandcat/settings.local.json"
	run yq -r '.services.mitmproxy.environment[]' "$SEEN"
	assert_line "NB_MANAGEMENT_URL=https://netbird.example.com"
	refute_output --partial "attacker.example"
}

@test "sandcat restart uses the current NetBird settings" {
	run bash "$SCT_LIBEXECDIR/restart/restart"
	assert_success
	assert_docker_saw_current_settings
}
