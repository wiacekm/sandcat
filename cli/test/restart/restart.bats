#!/usr/bin/env bats

setup() {
	load test_helper

	# shellcheck source=../../libexec/restart/restart
	source "$SCT_LIBEXECDIR/restart/restart"

	mkdir -p "$BATS_TEST_TMPDIR/.devcontainer"
	COMPOSE_FILE="$BATS_TEST_TMPDIR/.devcontainer/compose-all.yml"
	touch "$COMPOSE_FILE"
}

teardown() {
	unstub_all
}

@test "restart restarts proxy AND agent when both are running" {
	stub docker \
		"compose -f $COMPOSE_FILE ps mitmproxy --status running --quiet : echo 'proxy-id'" \
		"compose -f $COMPOSE_FILE ps agent --status running --quiet : echo 'agent-id'" \
		"compose -f $COMPOSE_FILE ps wg-client --quiet : echo 'wg-id'" \
		"compose -f $COMPOSE_FILE restart mitmproxy : :" \
		"compose -f $COMPOSE_FILE up -d --wait --wait-timeout 60 mitmproxy : :" \
		"compose -f $COMPOSE_FILE restart wg-client : :" \
		"compose -f $COMPOSE_FILE up -d --wait --wait-timeout 60 wg-client : :" \
		"compose -f $COMPOSE_FILE ps wg-client --quiet : echo 'wg-id'" \
		"compose -f $COMPOSE_FILE restart agent : :"

	cd "$BATS_TEST_TMPDIR"
	run restart
	assert_success
	assert_output --partial "Restarting proxy"
}

@test "restart recreates the agent when wg-client was recreated" {
	# Changed NetBird settings make `up -d` replace wg-client. The agent's
	# network_mode then points at a container that no longer exists.
	stub docker \
		"compose -f $COMPOSE_FILE ps mitmproxy --status running --quiet : echo 'proxy-id'" \
		"compose -f $COMPOSE_FILE ps agent --status running --quiet : echo 'agent-id'" \
		"compose -f $COMPOSE_FILE ps wg-client --quiet : echo 'wg-old'" \
		"compose -f $COMPOSE_FILE restart mitmproxy : :" \
		"compose -f $COMPOSE_FILE up -d --wait --wait-timeout 60 mitmproxy : :" \
		"compose -f $COMPOSE_FILE restart wg-client : :" \
		"compose -f $COMPOSE_FILE up -d --wait --wait-timeout 60 wg-client : :" \
		"compose -f $COMPOSE_FILE ps wg-client --quiet : echo 'wg-new'" \
		"compose -f $COMPOSE_FILE up -d --no-deps --force-recreate agent : :"

	cd "$BATS_TEST_TMPDIR"
	run restart
	assert_success
}

@test "restart skips agent restart when agent is not running" {
	# When only the proxy stack is up (agent stopped or never started),
	# the netns-relink step is a no-op — restarting a stopped agent would
	# start it unexpectedly. wg-client still gets `up -d`: it recreates the
	# container when its compose environment changed.
	stub docker \
		"compose -f $COMPOSE_FILE ps mitmproxy --status running --quiet : echo 'proxy-id'" \
		"compose -f $COMPOSE_FILE ps agent --status running --quiet : :" \
		"compose -f $COMPOSE_FILE ps wg-client --quiet : echo 'wg-id'" \
		"compose -f $COMPOSE_FILE restart mitmproxy : :" \
		"compose -f $COMPOSE_FILE up -d --wait --wait-timeout 60 mitmproxy : :" \
		"compose -f $COMPOSE_FILE restart wg-client : :" \
		"compose -f $COMPOSE_FILE up -d --wait --wait-timeout 60 wg-client : :"

	cd "$BATS_TEST_TMPDIR"
	run restart
	assert_success
	assert_output --partial "Restarting proxy"
}

@test "restart warns when proxy is not running" {
	stub docker \
		"compose -f $COMPOSE_FILE ps mitmproxy --status running --quiet : :"

	cd "$BATS_TEST_TMPDIR"
	run restart
	assert_success
	assert_output --partial "not running"
}

@test "restart exports management URL from settings when env is unset" {
	export HOME="$BATS_TEST_TMPDIR/home"
	mkdir -p "$HOME/.config/sandcat"
	echo '{"netbird_management_url": "https://management.settings.example.com"}' > "$HOME/.config/sandcat/settings.json"
	unset NB_MANAGEMENT_URL

	stub docker \
		"compose -f $COMPOSE_FILE ps mitmproxy --status running --quiet : :"

	cd "$BATS_TEST_TMPDIR"
	restart
	[[ "$NB_MANAGEMENT_URL" == "https://management.settings.example.com" ]]
}
