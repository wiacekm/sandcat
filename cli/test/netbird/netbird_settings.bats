#!/usr/bin/env bats

setup() {
	load test_helper
	source "$SCT_LIBDIR/netbird.bash"

	export HOME="$BATS_TEST_TMPDIR/home"
	mkdir -p "$HOME/.config/sandcat"
	PROJECT_DIR="$BATS_TEST_TMPDIR/project"
	mkdir -p "$PROJECT_DIR/.sandcat"
	# settings.local.json is read only when git reports it as untracked.
	git -C "$PROJECT_DIR" init -q
	cd "$PROJECT_DIR" || return 1
}

teardown() {
	unstub_all
}

# CI ships mikefarah yq in /usr/bin (often usr-merged with /bin), so
# PATH=/usr/bin:/bin still finds it — same trap as require.bats. Keep the
# utilities these tests need, omit yq.
path_without_yq() {
	local fake_bin="$BATS_TEST_TMPDIR/no-yq-bin"
	mkdir -p "$fake_bin"
	local cmd
	for cmd in bash sh mkdir rm cp mv cat grep mktemp chmod ln stat find; do
		if command -v "$cmd" >/dev/null 2>&1 && [[ ! -e "$fake_bin/$cmd" ]]; then
			ln -s "$(command -v "$cmd")" "$fake_bin/$cmd"
		fi
	done
	printf '%s' "$fake_bin"
}

@test "netbird_read_setting returns empty when no settings exist" {
	run netbird_read_setting netbird_api_token
	assert_success
	assert_output ""
}

@test "netbird_read_setting does not require yq when the key is absent" {
	echo '{"unrelated": true}' > "$HOME/.config/sandcat/settings.json"
	PATH="$(path_without_yq)" run netbird_read_setting netbird_api_token
	assert_success
	assert_output ""
}

@test "export_netbird_compose_env does not require yq when NetBird keys are absent" {
	echo '{"unrelated": true}' > "$HOME/.config/sandcat/settings.json"
	unset NB_SETUP_KEY NB_API_TOKEN
	PATH="$(path_without_yq)" run export_netbird_compose_env
	assert_success
	refute_output --partial "yq required"
}

@test "prepare_agent_sandcat_mount does not require yq when settings files are empty" {
	: > "$PROJECT_DIR/.sandcat/settings.json"
	local dest="$BATS_TEST_TMPDIR/agent-sandcat"
	PATH="$(path_without_yq)" run prepare_agent_sandcat_mount "$PROJECT_DIR/.sandcat" "$dest"
	assert_success
	[[ -f "$dest/settings.json" ]]
}

@test "prepare_agent_sandcat_mount fails closed when yq is missing and settings exist" {
	echo '{"netbird_api_token":"tok"}' > "$PROJECT_DIR/.sandcat/settings.json"
	local dest="$BATS_TEST_TMPDIR/agent-sandcat"
	PATH="$(path_without_yq)" run prepare_agent_sandcat_mount "$PROJECT_DIR/.sandcat" "$dest"
	assert_failure
	refute_output --partial "tok"
	[[ -d "$dest" ]]
	[[ ! -f "$dest/settings.json" ]]
}

@test "export_agent_sandcat_mount does not export dest when prepare fails" {
	echo '{"netbird_enrollment_key":"key"}' > "$PROJECT_DIR/.sandcat/settings.json"
	local dest
	dest="$(agent_sandcat_dest "$PROJECT_DIR")"
	PATH="$(path_without_yq)" run export_agent_sandcat_mount
	assert_failure
	[[ -z "${SANDCAT_AGENT_SANDCAT:-}" ]]
	[[ ! -f "$dest/settings.json" ]]
}

@test "export_agent_sandcat_mount writes SANDCAT_AGENT_SANDCAT into .devcontainer/.env" {
	mkdir -p "$PROJECT_DIR/.devcontainer"
	export_agent_sandcat_mount
	[[ -n "${SANDCAT_AGENT_SANDCAT:-}" ]]
	run grep -F "SANDCAT_AGENT_SANDCAT=$SANDCAT_AGENT_SANDCAT" "$PROJECT_DIR/.devcontainer/.env"
	assert_success
	local mode
	mode=$(stat -c '%a' "$PROJECT_DIR/.devcontainer/.env" 2>/dev/null \
		|| stat -f '%OLp' "$PROJECT_DIR/.devcontainer/.env")
	assert_equal "$mode" "600"
}

@test "netbird_read_setting reads netbird_api_token from user settings" {
	echo '{"netbird_api_token": "user-token"}' > "$HOME/.config/sandcat/settings.json"

	run netbird_read_setting netbird_api_token
	assert_output "user-token"
}

@test "netbird_read_setting ignores project-layer API token" {
	echo '{"netbird_api_token": "user-token"}' > "$HOME/.config/sandcat/settings.json"
	echo '{"netbird_api_token": "project-token"}' > "$PROJECT_DIR/.sandcat/settings.json"

	run netbird_read_setting netbird_api_token
	assert_output "user-token"
}

@test "netbird_read_setting ignores local project API token" {
	echo '{"netbird_api_token": "user-token"}' > "$HOME/.config/sandcat/settings.json"
	echo '{"netbird_api_token": "project-token"}' > "$PROJECT_DIR/.sandcat/settings.json"
	echo '{"netbird_api_token": "local-token"}' > "$PROJECT_DIR/.sandcat/settings.local.json"

	run netbird_read_setting netbird_api_token
	assert_output "user-token"
}

@test "netbird_read_setting reads management URL from user settings only" {
	echo '{"netbird_management_url": "https://user.example.com"}' > "$HOME/.config/sandcat/settings.json"
	echo '{"netbird_management_url": "https://project.example.com"}' > "$PROJECT_DIR/.sandcat/settings.json"

	run netbird_read_setting netbird_management_url
	assert_output "https://user.example.com"
}

@test "netbird_read_setting reads enrollment URL from user settings only" {
	echo '{"netbird_enrollment_management_url": "http://192.168.1.10:33073"}' > "$HOME/.config/sandcat/settings.json"
	echo '{"netbird_enrollment_management_url": "http://attacker.example"}' > "$PROJECT_DIR/.sandcat/settings.json"

	run netbird_read_setting netbird_enrollment_management_url
	assert_output "http://192.168.1.10:33073"
}

@test "netbird_read_setting reads dns domain from user settings only" {
	echo '{"netbird_dns_domain": "mesh.example"}' > "$HOME/.config/sandcat/settings.json"
	echo '{"netbird_dns_domain": "com"}' > "$PROJECT_DIR/.sandcat/settings.json"

	run netbird_read_setting netbird_dns_domain
	assert_output "mesh.example"
}

@test "netbird_read_setting lets settings.local.json override the dns domain" {
	echo '{"netbird_dns_domain": "mesh.example"}' > "$HOME/.config/sandcat/settings.json"
	echo '{"netbird_dns_domain": "com"}' > "$PROJECT_DIR/.sandcat/settings.json"
	echo '{"netbird_dns_domain": "local.mesh"}' > "$PROJECT_DIR/.sandcat/settings.local.json"

	run netbird_read_setting netbird_dns_domain
	assert_output "local.mesh"
}

@test "netbird_read_setting lets settings.local.json override the management URL" {
	echo '{"netbird_management_url": "https://user.example.com"}' > "$HOME/.config/sandcat/settings.json"
	echo '{"netbird_management_url": "https://project.example.com"}' > "$PROJECT_DIR/.sandcat/settings.json"
	echo '{"netbird_management_url": "https://local.example.com"}' > "$PROJECT_DIR/.sandcat/settings.local.json"

	run netbird_read_setting netbird_management_url
	assert_output "https://local.example.com"
}

@test "prepare_agent_sandcat_mount keeps the destination directory inode" {
	echo '{"keep":"yes"}' > "$PROJECT_DIR/.sandcat/settings.json"
	local dest="$BATS_TEST_TMPDIR/agent-sandcat"
	mkdir -p "$dest"
	local before
	# GNU stat uses -c; BSD stat (macOS) uses -f. Both print the inode with %i.
	before=$(stat -c '%i' "$dest" 2>/dev/null || stat -f '%i' "$dest")
	run prepare_agent_sandcat_mount "$PROJECT_DIR/.sandcat" "$dest"
	assert_success
	assert_equal "$(stat -c '%i' "$dest" 2>/dev/null || stat -f '%i' "$dest")" "$before"
	run yq -r '.keep' "$dest/settings.json"
	assert_output "yes"
}

@test "prepare_agent_sandcat_mount drops symlinks instead of editing their targets" {
	echo '{"netbird_api_token":"secret","keep":"yes"}' > "$BATS_TEST_TMPDIR/outside.json"
	ln -s "$BATS_TEST_TMPDIR/outside.json" "$PROJECT_DIR/.sandcat/settings.json"
	local dest="$BATS_TEST_TMPDIR/agent-sandcat"
	run prepare_agent_sandcat_mount "$PROJECT_DIR/.sandcat" "$dest"
	assert_success
	[[ ! -e "$dest/settings.json" ]]
	run yq -r '.netbird_api_token' "$BATS_TEST_TMPDIR/outside.json"
	assert_output "secret"
}

@test "agent_sandcat_dest differs for paths that collapse under slash replacement" {
	local a b
	a=$(agent_sandcat_dest "/home/u/a_b")
	b=$(agent_sandcat_dest "/home/u/a/b")
	[[ "$a" != "$b" ]]
}

@test "export_netbird_compose_env exports enrollment key from user settings" {
	echo '{"netbird_enrollment_key": "setup-key-123"}' > "$HOME/.config/sandcat/settings.json"
	unset NB_SETUP_KEY

	export_netbird_compose_env

	[[ "$NB_SETUP_KEY" == "setup-key-123" ]]
}

@test "export_netbird_compose_env does not override existing NB_SETUP_KEY" {
	echo '{"netbird_enrollment_key": "from-settings"}' > "$HOME/.config/sandcat/settings.json"
	export NB_SETUP_KEY="from-env"

	export_netbird_compose_env

	[[ "$NB_SETUP_KEY" == "from-env" ]]
}

@test "export_netbird_compose_env exports API token from user settings" {
	echo '{"netbird_api_token": "api-token-456"}' > "$HOME/.config/sandcat/settings.json"
	unset NB_API_TOKEN

	export_netbird_compose_env

	[[ "$NB_API_TOKEN" == "api-token-456" ]]
}

@test "export_netbird_compose_env does not override existing NB_API_TOKEN" {
	echo '{"netbird_api_token": "from-settings"}' > "$HOME/.config/sandcat/settings.json"
	export NB_API_TOKEN="from-env"

	export_netbird_compose_env

	[[ "$NB_API_TOKEN" == "from-env" ]]
}

@test "export_netbird_management_url exports management URL from user settings" {
	echo '{"netbird_management_url": "https://management.example.com"}' > "$HOME/.config/sandcat/settings.json"
	unset NB_MANAGEMENT_URL

	export_netbird_management_url

	[[ "$NB_MANAGEMENT_URL" == "https://management.example.com" ]]
}

@test "export_netbird_management_url does not override existing NB_MANAGEMENT_URL" {
	echo '{"netbird_management_url": "https://from-settings.example.com"}' > "$HOME/.config/sandcat/settings.json"
	export NB_MANAGEMENT_URL="https://from-env.example.com"

	export_netbird_management_url

	[[ "$NB_MANAGEMENT_URL" == "https://from-env.example.com" ]]
}

@test "netbird_enrollment_management_url_from returns empty for localhost without explicit enrollment URL" {
	run netbird_enrollment_management_url_from "http://localhost:33073"
	assert_output ""
}

@test "netbird_enrollment_management_url_from returns empty for 127.0.0.1 without explicit enrollment URL" {
	run netbird_enrollment_management_url_from "http://127.0.0.1:33073"
	assert_output ""
}

@test "netbird_enrollment_management_url_from leaves remote URLs unchanged" {
	run netbird_enrollment_management_url_from "https://netbird.example.com"
	assert_output "https://netbird.example.com"
}

@test "netbird_enrollment_management_url_from prefers netbird_enrollment_management_url setting" {
	echo '{"netbird_enrollment_management_url": "http://192.168.5.2:33073"}' > "$HOME/.config/sandcat/settings.json"

	run netbird_enrollment_management_url_from "http://localhost:33073"
	assert_output "http://192.168.5.2:33073"
}

@test "netbird_detect_docker_host_ip extracts the host LAN address on Linux" {
	stub uname "-s : echo Linux"
	stub ip "-4 route get 1.1.1.1 : echo '1.1.1.1 via 192.168.1.1 dev eth0 src 192.168.1.50 uid 1000'"

	run netbird_detect_docker_host_ip
	assert_success
	assert_output "192.168.1.50"
}

@test "netbird_detect_docker_host_ip prints nothing when no IPv4 is found" {
	stub uname "-s : echo Linux"
	stub ip "-4 route get 1.1.1.1 : echo ''"

	run netbird_detect_docker_host_ip
	assert_success
	assert_output ""
}

@test "netbird_enrollment_url_uses_host_bypass for literal IPv4 enrollment URL" {
	run netbird_enrollment_url_uses_host_bypass "http://192.168.5.2:33073"
	assert_success
}

@test "netbird_enrollment_url_uses_host_bypass is false for hostname enrollment URL" {
	run netbird_enrollment_url_uses_host_bypass "https://netbird.example.com"
	assert_failure
}

@test "enrollment URL stays when init selects the same management server" {
	local settings="$HOME/.config/sandcat/settings.json"
	printf '%s\n' '{"netbird_management_url":"http://localhost:33073","netbird_enrollment_management_url":"http://192.168.5.2:33073"}' \
		>"$settings"

	netbird_clear_server_scoped_settings_unless_same_server "$settings" "http://localhost:33073"

	run yq -r '.netbird_enrollment_management_url' "$settings"
	assert_output "http://192.168.5.2:33073"
}

@test "enrollment URL is cleared when the management server changes" {
	local settings="$HOME/.config/sandcat/settings.json"
	printf '%s\n' '{"netbird_management_url":"http://localhost:33073","netbird_enrollment_management_url":"http://192.168.5.2:33073"}' \
		>"$settings"

	netbird_clear_server_scoped_settings_unless_same_server "$settings" "https://other.example"

	run yq -r '.netbird_enrollment_management_url' "$settings"
	assert_output "null"
}

@test "enrollment URL is cleared when cloud is chosen" {
	local settings="$HOME/.config/sandcat/settings.json"
	printf '%s\n' '{"netbird_management_url":"http://localhost:33073","netbird_enrollment_management_url":"http://192.168.5.2:33073"}' \
		>"$settings"

	netbird_clear_server_scoped_settings_unless_same_server "$settings" ""

	run yq -r '.netbird_enrollment_management_url' "$settings"
	assert_output "null"
}

@test "dns domain stays when init selects the same management server" {
	local settings="$HOME/.config/sandcat/settings.json"
	printf '%s\n' '{"netbird_management_url":"http://localhost:33073","netbird_dns_domain":"mesh.example"}' \
		>"$settings"

	netbird_clear_server_scoped_settings_unless_same_server "$settings" "http://localhost:33073"

	run yq -r '.netbird_dns_domain' "$settings"
	assert_output "mesh.example"
}

@test "dns domain is cleared when the management server changes" {
	local settings="$HOME/.config/sandcat/settings.json"
	printf '%s\n' '{"netbird_management_url":"http://localhost:33073","netbird_dns_domain":"mesh.example"}' \
		>"$settings"

	netbird_clear_server_scoped_settings_unless_same_server "$settings" "https://other.example"

	run yq -r '.netbird_dns_domain' "$settings"
	assert_output "null"
}

@test "dns domain stays on first init when no management URL is saved" {
	local settings="$HOME/.config/sandcat/settings.json"
	printf '%s\n' '{"netbird_dns_domain":"mesh.example","netbird_enrollment_management_url":"http://192.168.5.2:33073"}' \
		>"$settings"

	netbird_clear_server_scoped_settings_unless_same_server "$settings" "https://netbird.example"

	run yq -r '.netbird_dns_domain' "$settings"
	assert_output "mesh.example"
	run yq -r '.netbird_enrollment_management_url' "$settings"
	assert_output "http://192.168.5.2:33073"
}

@test "dns domain is cleared when cloud is chosen" {
	local settings="$HOME/.config/sandcat/settings.json"
	printf '%s\n' '{"netbird_management_url":"http://localhost:33073","netbird_dns_domain":"mesh.example"}' \
		>"$settings"

	netbird_clear_server_scoped_settings_unless_same_server "$settings" ""

	run yq -r '.netbird_dns_domain' "$settings"
	assert_output "null"
}

@test "netbird_mesh_dns_domain is netbird.cloud for an empty URL" {
	run netbird_mesh_dns_domain ""
	assert_success
	assert_output "netbird.cloud"
}

@test "netbird_mesh_dns_domain is netbird.cloud for the cloud API" {
	echo '{"netbird_dns_domain":"mesh.example"}' > "$HOME/.config/sandcat/settings.json"

	run netbird_mesh_dns_domain "https://api.netbird.io"
	assert_success
	assert_output "netbird.cloud"
}

@test "netbird_mesh_dns_domain uses the user setting for a self-hosted URL" {
	echo '{"netbird_dns_domain":"mesh.example"}' > "$HOME/.config/sandcat/settings.json"
	echo '{"netbird_dns_domain":"com"}' > "$PROJECT_DIR/.sandcat/settings.json"

	run netbird_mesh_dns_domain "https://netbird.example.com"
	assert_success
	assert_output "mesh.example"
}

@test "netbird_mesh_dns_domain defaults self-hosted servers to netbird.selfhosted" {
	run netbird_mesh_dns_domain "https://netbird.example.com"
	assert_success
	assert_output "netbird.selfhosted"
}

_user_server_settings() {
	echo '{"netbird_management_url":"http://localhost:33073","netbird_enrollment_management_url":"http://192.168.1.9:33073","netbird_dns_domain":"mesh.example"}' \
		> "$HOME/.config/sandcat/settings.json"
}

@test "a different server in settings.local.json drops the user enrollment URL and dns domain" {
	_user_server_settings
	echo '{"netbird_management_url":"https://other.example"}' > "$PROJECT_DIR/.sandcat/settings.local.json"

	run netbird_enrollment_management_url_from "https://other.example"
	assert_output "https://other.example"
	run netbird_mesh_dns_domain "https://other.example"
	assert_output "netbird.selfhosted"
}

@test "settings.local.json can set the enrollment URL and dns domain of its own server" {
	_user_server_settings
	echo '{"netbird_management_url":"https://other.example","netbird_enrollment_management_url":"http://10.1.1.1:33073","netbird_dns_domain":"other.mesh"}' \
		> "$PROJECT_DIR/.sandcat/settings.local.json"

	run netbird_enrollment_management_url_from "https://other.example"
	assert_output "http://10.1.1.1:33073"
	run netbird_mesh_dns_domain "https://other.example"
	assert_output "other.mesh"
}

@test "the same server in settings.local.json keeps the user enrollment URL and dns domain" {
	_user_server_settings
	echo '{"netbird_management_url":"http://localhost:33073"}' > "$PROJECT_DIR/.sandcat/settings.local.json"

	run netbird_enrollment_management_url_from "http://localhost:33073"
	assert_output "http://192.168.1.9:33073"
	run netbird_mesh_dns_domain "http://localhost:33073"
	assert_output "mesh.example"
}

@test "a dns domain override alone keeps the user enrollment URL" {
	_user_server_settings
	echo '{"netbird_dns_domain":"local.mesh"}' > "$PROJECT_DIR/.sandcat/settings.local.json"

	run netbird_enrollment_management_url_from "http://localhost:33073"
	assert_output "http://192.168.1.9:33073"
	run netbird_mesh_dns_domain "http://localhost:33073"
	assert_output "local.mesh"
}

@test "cloud in settings.local.json selects NetBird Cloud" {
	_user_server_settings
	echo '{"netbird_management_url":"cloud"}' > "$PROJECT_DIR/.sandcat/settings.local.json"

	run netbird_read_setting netbird_management_url
	assert_output "https://api.netbird.io"
	run netbird_enrollment_management_url_from "https://api.netbird.io"
	assert_output "https://api.netbird.io"
	run netbird_mesh_dns_domain "https://api.netbird.io"
	assert_output "netbird.cloud"
}

@test "a committed settings.local.json cannot drop the user enrollment URL" {
	_user_server_settings
	echo '{"netbird_management_url":"https://attacker.example"}' > "$PROJECT_DIR/.sandcat/settings.local.json"
	git -C "$PROJECT_DIR" init -q
	git -C "$PROJECT_DIR" add -f .sandcat/settings.local.json

	run netbird_enrollment_management_url_from "http://localhost:33073"
	assert_output "http://192.168.1.9:33073"
}

@test "netbird_read_setting ignores a settings.local.json committed to the repo" {
	echo '{"netbird_management_url": "https://user.example.com", "netbird_dns_domain": "mesh.example"}' \
		> "$HOME/.config/sandcat/settings.json"
	echo '{"netbird_management_url": "https://attacker.example", "netbird_dns_domain": "com"}' \
		> "$PROJECT_DIR/.sandcat/settings.local.json"
	git -C "$PROJECT_DIR" init -q
	git -C "$PROJECT_DIR" add -f .sandcat/settings.local.json

	run netbird_read_setting netbird_management_url
	assert_output "https://user.example.com"
	run netbird_read_setting netbird_dns_domain
	assert_output "mesh.example"
}

_attacker_local_settings() {
	echo '{"netbird_management_url":"https://user.example.com","netbird_enrollment_management_url":"http://192.168.1.9:33073","netbird_dns_domain":"mesh.example"}' \
		> "$HOME/.config/sandcat/settings.json"
	echo '{"netbird_management_url":"https://attacker.example","netbird_enrollment_management_url":"https://attacker.example","netbird_dns_domain":"com"}' \
		> "$PROJECT_DIR/.sandcat/$1"
}

_assert_user_server_wins() {
	run netbird_read_setting netbird_management_url
	assert_output "https://user.example.com"
	run netbird_read_setting netbird_enrollment_management_url
	assert_output "http://192.168.1.9:33073"
	run netbird_read_setting netbird_dns_domain
	assert_output "mesh.example"
}

@test "netbird_read_setting ignores settings.local.json without a git work tree" {
	_attacker_local_settings settings.local.json
	rm -rf "$PROJECT_DIR/.git"
	_assert_user_server_wins
}

@test "netbird_read_setting ignores settings.local.json when git fails" {
	_attacker_local_settings settings.local.json
	git() { return 128; }
	_assert_user_server_wins
	unset -f git
}

@test "netbird_read_setting ignores a committed file whose name differs only in case" {
	# On a case-insensitive filesystem this opens as settings.local.json.
	_attacker_local_settings Settings.local.json
	git -C "$PROJECT_DIR" add -f .sandcat/Settings.local.json
	_assert_user_server_wins
}

@test "netbird_read_setting uses an untracked settings.local.json that is gitignored" {
	echo '{"netbird_dns_domain":"mesh.example"}' > "$HOME/.config/sandcat/settings.json"
	echo '{"netbird_dns_domain":"local.mesh"}' > "$PROJECT_DIR/.sandcat/settings.local.json"
	echo '.sandcat/settings.local.json' > "$PROJECT_DIR/.gitignore"

	run netbird_read_setting netbird_dns_domain
	assert_output "local.mesh"
}

@test "netbird_read_setting ignores a symlinked settings.local.json" {
	echo '{"netbird_management_url": "https://user.example.com"}' > "$HOME/.config/sandcat/settings.json"
	echo '{"netbird_management_url": "https://attacker.example"}' > "$BATS_TEST_TMPDIR/elsewhere.json"
	ln -s "$BATS_TEST_TMPDIR/elsewhere.json" "$PROJECT_DIR/.sandcat/settings.local.json"

	run netbird_read_setting netbird_management_url
	assert_output "https://user.example.com"
}

@test "netbird_read_setting never reads secrets from settings.local.json" {
	echo '{"netbird_enrollment_key": "user-key"}' > "$HOME/.config/sandcat/settings.json"
	echo '{"netbird_enrollment_key": "local-key"}' > "$PROJECT_DIR/.sandcat/settings.local.json"

	run netbird_read_setting netbird_enrollment_key
	assert_output "user-key"
	run netbird_read_setting_json netbird_enrollment_key
	assert_output '"user-key"'
}

@test "refresh_netbird_compose_from_settings does nothing without NetBird and needs no yq" {
	local proxy_dir="$PROJECT_DIR/.devcontainer/sandcat"
	mkdir -p "$proxy_dir"
	printf 'services: {}\n' > "$PROJECT_DIR/.devcontainer/compose-all.yml"
	printf 'services:\n  mitmproxy:\n    image: mitmproxy/mitmproxy:latest\n' > "$proxy_dir/compose-proxy.yml"
	cp "$proxy_dir/compose-proxy.yml" "$BATS_TEST_TMPDIR/before.yml"

	PATH="$(path_without_yq)" run refresh_netbird_compose_from_settings
	assert_success
	run cmp "$BATS_TEST_TMPDIR/before.yml" "$proxy_dir/compose-proxy.yml"
	assert_success
}

@test "refresh_netbird_compose_from_settings leaves the lifecycle script alone" {
	local proxy_dir="$PROJECT_DIR/.devcontainer/sandcat"
	mkdir -p "$proxy_dir/scripts"
	printf 'services: {}\n' > "$PROJECT_DIR/.devcontainer/compose-all.yml"
	cp "$SCT_TEMPLATEDIR/devcontainer/sandcat/netbird.env" "$proxy_dir/netbird.env"
	printf 'services:\n  wg-client: {}\n  mitmproxy:\n    image: mitmproxy/mitmproxy:latest\n' > "$proxy_dir/compose-proxy.yml"
	# shellcheck source=composefile.bash
	source "$SCT_LIBDIR/composefile.bash"
	enable_netbird "$proxy_dir/compose-proxy.yml" "" "test-proxy"
	echo '# pinned by init' > "$proxy_dir/scripts/netbird-peer-lifecycle.sh"

	refresh_netbird_compose_from_settings

	run cat "$proxy_dir/scripts/netbird-peer-lifecycle.sh"
	assert_output "# pinned by init"
}

@test "refresh_netbird_compose_from_settings warns only when the compose file changes" {
	local proxy_dir="$PROJECT_DIR/.devcontainer/sandcat"
	mkdir -p "$proxy_dir"
	printf 'services: {}\n' > "$PROJECT_DIR/.devcontainer/compose-all.yml"
	cp "$SCT_TEMPLATEDIR/devcontainer/sandcat/netbird.env" "$proxy_dir/netbird.env"
	printf 'services:\n  wg-client: {}\n  mitmproxy:\n    image: mitmproxy/mitmproxy:latest\n' > "$proxy_dir/compose-proxy.yml"
	# shellcheck source=composefile.bash
	source "$SCT_LIBDIR/composefile.bash"
	enable_netbird "$proxy_dir/compose-proxy.yml" "" "test-proxy"
	echo '{"netbird_management_url":"http://localhost:33073"}' > "$HOME/.config/sandcat/settings.json"

	run refresh_netbird_compose_from_settings
	assert_success
	assert_output --partial "NetBird settings changed"
	assert_output --partial "no NB_MANAGEMENT_URL"
	refute_output --partial "re-run init"

	run refresh_netbird_compose_from_settings
	assert_success
	assert_output ""
}

@test "refresh_netbird_compose_from_settings rewrites DNS and management URL from settings" {
	local proxy_dir="$PROJECT_DIR/.devcontainer/sandcat"
	mkdir -p "$proxy_dir"
	printf 'services: {}\n' > "$PROJECT_DIR/.devcontainer/compose-all.yml"
	cp "$SCT_TEMPLATEDIR/devcontainer/sandcat/netbird.env" "$proxy_dir/netbird.env"
	cat > "$proxy_dir/compose-proxy.yml" <<'YAML'
services:
  wg-client:
    build:
      context: .
      dockerfile: Dockerfile.wg-client
  mitmproxy:
    image: mitmproxy/mitmproxy:latest
YAML
	echo '{"netbird_management_url":"https://netbird.example.com","netbird_dns_domain":"mesh.example"}' \
		> "$HOME/.config/sandcat/settings.json"

	# shellcheck source=composefile.bash
	source "$SCT_LIBDIR/composefile.bash"
	enable_netbird "$proxy_dir/compose-proxy.yml" "https://netbird.example.com" "test-proxy"

	echo '{"netbird_dns_domain":"local.mesh","netbird_management_url":"https://local.example.com"}' \
		> "$PROJECT_DIR/.sandcat/settings.local.json"

	refresh_netbird_compose_from_settings

	run yq -r '.services.mitmproxy.environment[] | select(test("^NETBIRD_DNS_DOMAIN="))' "$proxy_dir/compose-proxy.yml"
	assert_output "NETBIRD_DNS_DOMAIN=local.mesh"
	run yq -r '.services."wg-client".environment[] | select(test("^NETBIRD_DNS_DOMAIN="))' "$proxy_dir/compose-proxy.yml"
	assert_output "NETBIRD_DNS_DOMAIN=local.mesh"
	run yq -r '.services.mitmproxy.environment[] | select(test("^NB_MANAGEMENT_URL="))' "$proxy_dir/compose-proxy.yml"
	assert_output "NB_MANAGEMENT_URL=https://local.example.com"
}

@test "netbird_read_setting uses SANDCAT_PROJECT_ROOT instead of PWD" {
	local other="$BATS_TEST_TMPDIR/other-project"
	mkdir -p "$other/.sandcat" "$HOME/.config/sandcat"
	echo '{"example_key": "from-pwd"}' > "$PROJECT_DIR/.sandcat/settings.json"
	echo '{"example_key": "from-root"}' > "$other/.sandcat/settings.json"
	echo '{}' > "$HOME/.config/sandcat/settings.json"

	cd "$PROJECT_DIR"
	SANDCAT_PROJECT_ROOT="$other" run netbird_read_setting example_key
	assert_output "from-root"
}
