#!/usr/bin/env bash

# shellcheck source=constants.bash
source "${BASH_SOURCE%/*}/constants.bash"
# shellcheck source=path.bash
source "${BASH_SOURCE%/*}/path.bash"
# shellcheck source=logging.bash
source "${BASH_SOURCE%/*}/logging.bash"
# shellcheck source=require.bash
source "${BASH_SOURCE%/*}/require.bash"

# Reads a NetBird setting from sandcat settings layers. Later layers win when
# non-empty (user < project < project local), matching mitmproxy addon precedence.
# Tokens and enrollment keys are read from user settings only. Management URLs
# and the DNS domain are read from user settings and from the gitignored
# settings.local.json. A committed project file must not choose where
# credentials are sent or which zone is forwarded to the mesh.
# The enrollment URL and DNS domain belong to one server, so the user values
# are ignored when settings.local.json selects a different server.
# A management URL of "cloud" is returned as the NetBird Cloud API URL.
# Args:
#   $1 - settings key (e.g. netbird_api_token)
netbird_read_setting() {
	local key=$1

	local value=""
	local file layer_value repo_root

	local -a layers=()
	if ! { netbird_setting_is_server_scoped "$key" && netbird_local_server_differs; }; then
		layers+=("$(sct_home)/settings.json")
	fi
	if repo_root=$(netbird_project_root 2>/dev/null); then
		if ! netbird_setting_skips_project_layer "$key"; then
			layers+=("$repo_root/$SCT_PROJECT_DIR/settings.json")
		fi
		if netbird_local_layer_applies "$repo_root" "$key"; then
			layers+=("$(netbird_local_settings_file "$repo_root")")
		fi
	fi

	for file in "${layers[@]}"; do
		[[ -f "$file" ]] || continue
		grep -q "\"$key\"" "$file" 2>/dev/null || continue
		require yq || return 1
		layer_value=$(yq -r ".$key // \"\"" "$file")
		if [[ -n "$layer_value" ]]; then
			value="$layer_value"
		fi
	done

	# A full URL, not empty: compose passes it to mitmproxy, which would
	# otherwise fall back to the server in the mounted user settings.
	if [[ "$key" == "netbird_management_url" && "$value" == "cloud" ]]; then
		value="https://api.netbird.io"
	fi

	printf '%s' "$value"
}

# Settings that settings.local.json may override for one checkout. They decide
# where credentials are sent and which zone goes to the mesh, so a file that
# came with the project must not set them.
NETBIRD_LOCAL_OVERRIDE_KEYS=(
	netbird_management_url
	netbird_enrollment_management_url
	netbird_dns_domain
)

# Args: $1 - repo root
netbird_local_settings_file() {
	printf '%s' "$1/$SCT_PROJECT_DIR/settings.local.json"
}

# Settings that describe one management server and mean nothing for another.
netbird_setting_is_server_scoped() {
	local key=$1
	[[ "$key" == "netbird_enrollment_management_url" || "$key" == "netbird_dns_domain" ]]
}

# True when settings.local.json selects a management server other than the
# one in user settings.
netbird_local_server_differs() {
	local repo_root local_file user_file local_url user_url=""
	repo_root=$(netbird_project_root 2>/dev/null) || return 1
	netbird_local_layer_applies "$repo_root" netbird_management_url || return 1
	local_file=$(netbird_local_settings_file "$repo_root")
	user_file="$(sct_home)/settings.json"
	grep -q '"netbird_management_url"' "$local_file" 2>/dev/null || return 1
	require yq || return 1
	local_url=$(yq -r '.netbird_management_url // ""' "$local_file")
	[[ -n "$local_url" ]] || return 1
	if [[ -f "$user_file" ]]; then
		user_url=$(yq -r '.netbird_management_url // ""' "$user_file")
	fi
	[[ "$local_url" != "$user_url" ]]
}

# Enrollment key and API token are operator credentials. Project files are
# cloned with the repo, so those two keys are read from user settings only.
netbird_setting_is_secret_key() {
	local key=$1
	[[ "$key" == "netbird_api_token" || "$key" == "netbird_enrollment_key" ]]
}

# Keys never read from the committed project file: the credentials, and the
# settings in NETBIRD_LOCAL_OVERRIDE_KEYS.
netbird_setting_skips_project_layer() {
	local key=$1
	local override_key
	netbird_setting_is_secret_key "$key" && return 0
	for override_key in "${NETBIRD_LOCAL_OVERRIDE_KEYS[@]}"; do
		[[ "$key" == "$override_key" ]] && return 0
	done
	return 1
}

# True only when git lists settings.local.json as an untracked file. A repo can
# force-add it despite .gitignore, and an archive of that repo has the file but
# no .git. A tracked file, no work tree, no git, or a git error all fail here.
# Args:
#   $1 - repo root
netbird_local_file_is_untracked() {
	local repo_root=$1
	local rel listed
	rel=$(netbird_local_settings_file "$repo_root")
	rel=${rel#"$repo_root"/}
	listed=$(git -C "$repo_root" ls-files --others -- "$rel" 2>/dev/null) || return 1
	[[ "$listed" == "$rel" ]]
}

# Secrets come from user settings only. The management URL, enrollment URL,
# and DNS domain are read from settings.local.json only when git proves the
# file did not come with the project. A symlink could point anywhere, so it is
# skipped too.
# Args:
#   $1 - repo root
#   $2 - key being read
netbird_local_layer_applies() {
	local repo_root=$1
	local key=$2
	local local_file
	local_file=$(netbird_local_settings_file "$repo_root")
	[[ -f "$local_file" && ! -L "$local_file" ]] || return 1
	netbird_setting_is_secret_key "$key" && return 1
	netbird_setting_skips_project_layer "$key" || return 0
	netbird_local_file_is_untracked "$repo_root"
}

# Without this, an override in a project without git would do nothing and
# give no reason.
netbird_warn_ignored_local_settings() {
	local repo_root local_file key found=false
	repo_root=$(netbird_project_root 2>/dev/null) || return 0
	local_file=$(netbird_local_settings_file "$repo_root")
	for key in "${NETBIRD_LOCAL_OVERRIDE_KEYS[@]}"; do
		if grep -q "\"$key\"" "$local_file" 2>/dev/null; then
			found=true
		fi
	done
	[[ "$found" == "true" ]] || return 0
	netbird_local_layer_applies "$repo_root" netbird_management_url && return 0
	echo "Ignoring the NetBird settings in $SCT_PROJECT_DIR/settings.local.json." | warning
	echo "  They are used only when the file is a regular file that git reports as untracked." | warning
}

# Settings lookup start dir. `sandcat init --path other` exports
# SANDCAT_PROJECT_ROOT so we do not read $PWD's .sandcat.
netbird_project_root() {
	if [[ -n "${SANDCAT_PROJECT_ROOT:-}" ]]; then
		find_repo_root "$SANDCAT_PROJECT_ROOT"
	else
		find_repo_root
	fi
}

# Same layers as netbird_read_setting, but each value is JSON (yq -o json).
# Later non-null layers win. Prints `null` when unset. Keeps JSON string quotes
# so digit-only or boolean-looking tokens are not re-parsed as YAML scalars.
netbird_read_setting_json() {
	local key=$1
	local value="null"
	local file layer_value repo_root
	local -a layers=()
	layers+=("$(sct_home)/settings.json")
	if repo_root=$(netbird_project_root 2>/dev/null); then
		if ! netbird_setting_skips_project_layer "$key"; then
			layers+=("$repo_root/$SCT_PROJECT_DIR/settings.json")
		fi
		if netbird_local_layer_applies "$repo_root" "$key"; then
			layers+=("$(netbird_local_settings_file "$repo_root")")
		fi
	fi
	for file in "${layers[@]}"; do
		[[ -f "$file" ]] || continue
		grep -q "\"$key\"" "$file" 2>/dev/null || continue
		require yq || return 1
		layer_value=$(yq -o json ".$key" "$file")
		layer_value=${layer_value%$'\n'}
		if [[ "$layer_value" != "null" ]]; then
			value="$layer_value"
		fi
	done
	printf '%s' "$value"
}

# Args: $1 JSON (string, object, empty, or null)
# Object must have exactly one of value, op, pass.
netbird_flatten_secret_setting() {
	local json=${1-}
	if [[ -z "$json" || "$json" == "null" ]]; then
		printf ''
		return 0
	fi
	require yq || return 1
	# Parse as JSON so quoted digit-only / boolean-looking strings stay strings.
	# YAML input would type 0123456789 as !!float and abort compose/run.
	local typ
	typ=$(printf '%s' "$json" | yq -p json -r 'type')
	case "$typ" in
	string | !!str | number | !!float | !!int | bool | !!bool)
		printf '%s' "$(printf '%s' "$json" | yq -p json -r '.')"
		return 0
		;;
	object | !!map)
		local n
		n=$(printf '%s' "$json" | yq -p json '[.value, .op, .pass] | map(select(. != null)) | length')
		if [[ "$n" != "1" ]]; then
			echo "netbird secret must specify exactly one of 'value', 'op', or 'pass'" >&2
			return 1
		fi
		printf '%s' "$(printf '%s' "$json" | yq -p json -r '.value // .op // .pass')"
		return 0
		;;
	*)
		echo "netbird secret must be a string or object" >&2
		return 1
		;;
	esac
}

# Always writes netbird_peer_name_proxy as {project}-proxy.
# Committed settings must not choose the name: replace DELETEs that peer.
# Args:
#   $1 - path to a JSON settings file (usually .sandcat/settings.json)
#   $2 - compose project name (e.g. myapp-sandbox)
netbird_ensure_peer_name_settings() {
	local settings_file=$1
	local project_name=$2
	require yq

	mkdir -p "$(dirname "$settings_file")"
	# Replace a symlink with a regular file. yq -i would write through it.
	if [[ -L "$settings_file" ]]; then
		local tmp
		tmp=$(mktemp)
		if [[ -f "$settings_file" ]]; then
			cat "$settings_file" >"$tmp"
		else
			printf '%s\n' '{}' >"$tmp"
		fi
		rm -f "$settings_file"
		mv "$tmp" "$settings_file"
	fi
	[[ -f "$settings_file" ]] || printf '%s\n' '{}' >"$settings_file"

	local proxy
	proxy=$(printf '%s-proxy' "$project_name")

	proxy="$proxy" yq -i -o json '.netbird_peer_name_proxy = env(proxy)' "$settings_file"
}

# Copies project .sandcat to dest and drops enrollment/API secrets so the
# agent bind-mount cannot read them even if they were committed.
# Args:
#   $1 - source .sandcat directory
#   $2 - destination directory (replaced)
# Drop everything inside dest without removing dest. A running container
# bind-mount keeps the directory inode; deleting dest itself leaves it empty.
_clear_agent_sandcat_dir() {
	local dest=$1
	[[ -n "$dest" && "$dest" != "/" && -d "$dest" ]] || return 0
	find "$dest" -mindepth 1 -delete
}

prepare_agent_sandcat_mount() {
	local src=$1
	local dest=$2

	[[ -n "$dest" && "$dest" != "/" ]] || return 1
	mkdir -p "$dest"
	_clear_agent_sandcat_dir "$dest"
	[[ -d "$src" ]] || return 0
	if ! cp -a "$src/." "$dest/"; then
		_clear_agent_sandcat_dir "$dest"
		return 1
	fi
	# cp -a keeps symlinks. yq -i would write through one committed in the repo.
	find "$dest" -type l -delete

	local f
	for f in "$dest/settings.json" "$dest/settings.local.json"; do
		[[ -f "$f" && ! -L "$f" && -s "$f" ]] || continue
		if ! require yq || ! yq -i -o json \
			'del(.netbird_api_token) | del(.netbird_enrollment_key) | del(.netbird_management_url) | del(.netbird_enrollment_management_url)' \
			"$f"; then
			_clear_agent_sandcat_dir "$dest"
			return 1
		fi
	done
}

# Stable cache directory for one repo. Hash the canonical path so
# /home/u/a_b and /home/u/a/b do not share a copy.
agent_sandcat_dest() {
	local repo_root=$1
	local canon hash
	if canon=$(readlink -f "$repo_root" 2>/dev/null) && [[ -n "$canon" ]]; then
		:
	else
		canon=$repo_root
	fi
	if command -v sha256sum >/dev/null 2>&1; then
		hash=$(printf '%s' "$canon" | sha256sum | awk '{print $1}')
	else
		hash=$(printf '%s' "$canon" | shasum -a 256 | awk '{print $1}')
	fi
	printf '%s' "$(sct_home)/agent-sandcat/${hash}"
}

# Prepares a filtered .sandcat copy and exports SANDCAT_AGENT_SANDCAT for compose.
export_agent_sandcat_mount() {
	local repo_root src dest
	repo_root=$(netbird_project_root 2>/dev/null) || return 0
	src="$repo_root/$SCT_PROJECT_DIR"
	dest=$(agent_sandcat_dest "$repo_root")
	prepare_agent_sandcat_mount "$src" "$dest" || return 1
	write_agent_sandcat_compose_env "$repo_root" "$dest" || return 1
	export SANDCAT_AGENT_SANDCAT="$dest"
}

# Writes SANDCAT_AGENT_SANDCAT into .devcontainer/.env so Dev Containers
# compose interpolation works (initializeCommand cannot export into compose).
write_agent_sandcat_compose_env() {
	local repo_root=$1
	local dest=$2
	local envf tmp
	envf="$repo_root/.devcontainer/.env"
	[[ -d "$(dirname "$envf")" ]] || return 0
	tmp=$(mktemp)
	if [[ -f "$envf" ]]; then
		grep -v '^SANDCAT_AGENT_SANDCAT=' "$envf" >"$tmp" || true
	fi
	printf 'SANDCAT_AGENT_SANDCAT=%s\n' "$dest" >>"$tmp"
	chmod 600 "$tmp"
	mv "$tmp" "$envf"
}

# Export NB_SETUP_KEY from settings when not already set in the environment.
# Used before docker compose so wg-client receives the enrollment key on create.
export_netbird_compose_env() {
	if [[ -z "${NB_SETUP_KEY:-}" ]]; then
		local enrollment_key
		enrollment_key=$(netbird_flatten_secret_setting "$(netbird_read_setting_json netbird_enrollment_key)") || return 1
		if [[ -n "$enrollment_key" ]]; then
			export NB_SETUP_KEY="$enrollment_key"
		fi
	fi
	if [[ -z "${NB_API_TOKEN:-}" ]]; then
		local api_token
		api_token=$(netbird_flatten_secret_setting "$(netbird_read_setting_json netbird_api_token)") || return 1
		if [[ -n "$api_token" ]]; then
			export NB_API_TOKEN="$api_token"
		fi
	fi
}

# Export NB_MANAGEMENT_URL from settings when not already set in environment.
export_netbird_management_url() {
	[[ -n "${NB_MANAGEMENT_URL:-}" ]] && return 0

	local management_url
	management_url=$(netbird_read_setting netbird_management_url)
	if [[ -n "$management_url" ]]; then
		export NB_MANAGEMENT_URL="$management_url"
	fi
}

# Returns the management URL wg-client should use for NetBird enrollment.
# netbird_enrollment_management_url in settings wins when set. Remote URLs pass
# through unchanged. localhost / 127.0.0.1 require an explicit enrollment URL
# (wg-client cannot reach the host via localhost).
# Args:
#   $1 - Host-side management URL (e.g. http://localhost:33073)
netbird_enrollment_management_url_from() {
	local management_url=$1
	local explicit

	explicit=$(netbird_read_setting netbird_enrollment_management_url)
	if [[ -n "$explicit" ]]; then
		printf '%s' "$explicit"
		return 0
	fi

	[[ -n "$management_url" ]] || return 0

	if [[ "$management_url" =~ ^https?://(localhost|127\.0\.0\.1)([:/]|$) ]]; then
		return 0
	fi

	printf '%s' "$management_url"
}

# Drop a saved enrollment URL. Callers use
# netbird_clear_server_scoped_settings_unless_same_server so a hand-set address
# for the current server survives a later init.
netbird_clear_enrollment_management_url() {
	local settings_file=$1
	[[ -f "$settings_file" && ! -L "$settings_file" ]] || return 0
	require yq || return 1
	yq -i -o json 'del(.netbird_enrollment_management_url)' "$settings_file"
}

# Drop a saved mesh DNS zone. Same lifetime as the enrollment URL: it belongs
# to one management server.
netbird_clear_dns_domain() {
	local settings_file=$1
	[[ -f "$settings_file" && ! -L "$settings_file" ]] || return 0
	require yq || return 1
	yq -i -o json 'del(.netbird_dns_domain)' "$settings_file"
}

# True when the URL is NetBird Cloud. Empty means cloud, matching init.
netbird_management_url_is_cloud() {
	local url=${1-}
	local rest host
	[[ -z "$url" ]] && return 0
	rest=${url#*://}
	host=${rest%%/*}
	host=${host%%:*}
	host=$(printf '%s' "$host" | tr '[:upper:]' '[:lower:]')
	[[ "$host" == "api.netbird.io" ]]
}

# Zone dnsmasq forwards to mitmproxy. Cloud peers are *.netbird.cloud.
# A self-hosted server defaults to netbird.selfhosted unless the user set
# netbird_dns_domain. A cloud URL ignores that setting.
# Args:
#   $1 - management URL (empty means cloud)
netbird_mesh_dns_domain() {
	local management_url=${1-}
	local custom
	if netbird_management_url_is_cloud "$management_url"; then
		printf '%s' "netbird.cloud"
		return 0
	fi
	custom=$(netbird_read_setting netbird_dns_domain)
	if [[ -n "$custom" && "$custom" != "null" ]]; then
		printf '%s' "$custom"
		return 0
	fi
	printf '%s' "netbird.selfhosted"
}

# Clear settings that belong to one management server when a saved URL
# exists and the selection is a different server. First init has no saved
# URL, so a hand-set enrollment address or netbird_dns_domain survives.
# An empty selection is cloud and clears a previously saved server. The
# same URL keeps both. Compare before persisting the new management URL.
# Args:
#   $1 - settings.json path
#   $2 - selected management URL (empty means cloud)
netbird_clear_server_scoped_settings_unless_same_server() {
	local settings_file=$1
	local selected_url=${2-}
	local current=""
	[[ -f "$settings_file" && ! -L "$settings_file" ]] || return 0
	current=$(yq -r '.netbird_management_url // ""' "$settings_file" 2>/dev/null || true)
	[[ "$current" == "null" ]] && current=""
	if [[ -n "$current" && "$selected_url" != "$current" ]]; then
		netbird_clear_enrollment_management_url "$settings_file"
		netbird_clear_dns_domain "$settings_file"
	fi
}

# Prints a literal IPv4 address of the Docker host that containers can dial,
# or nothing when detection fails. Literal IPv4 rather than host.docker.internal
# so netbird_enrollment_url_uses_host_bypass matches and management traffic is
# routed off wg0.
netbird_detect_docker_host_ip() {
	local ip=""
	local iface

	case "$(uname -s)" in
	Darwin)
		for iface in en0 en1; do
			ip=$(ipconfig getifaddr "$iface" 2>/dev/null || true)
			if [[ -n "$ip" ]]; then
				break
			fi
		done
		;;
	*)
		if command -v ip >/dev/null 2>&1; then
			# Source address the kernel picks for off-link traffic is the
			# host's LAN address, which containers can route to.
			ip=$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.*[[:space:]]src[[:space:]]\([0-9.]*\).*/\1/p' | head -n1)
		fi
		;;
	esac

	if [[ ! "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
		return 0
	fi
	printf '%s' "$ip"
}

# Returns 0 when the enrollment URL targets the Docker host by literal IPv4 and
# wg-client must bypass wg0 for management traffic.
# Args:
#   $1 - Enrollment management URL
netbird_enrollment_url_uses_host_bypass() {
	local url=$1
	[[ "$url" =~ ^https?://([0-9]{1,3}\.){3}[0-9]{1,3}([:/]|$) ]]
}

# Rewrite the NetBird compose fields from the current settings files.
# init writes the management URL and DNS domain into compose-proxy.yml.
# run, compose, and restart call this so a later settings change, including
# a settings.local.json override, is what the next container start uses.
# Only the settings-derived fields change; caps, scripts, and build args stay
# as init wrote them.
refresh_netbird_compose_from_settings() {
	local compose_file proxy_compose management_url

	compose_file=$(find_compose_file 2>/dev/null) || return 0
	proxy_compose="${compose_file%/*}/sandcat/compose-proxy.yml"
	[[ -f "$proxy_compose" ]] || return 0
	# Projects without NetBird must not need yq here.
	grep -q 'Dockerfile.mitmproxy' "$proxy_compose" 2>/dev/null || return 0

	require yq || return 1
	# shellcheck source=composefile.bash
	source "$SCT_LIBDIR/composefile.bash"
	netbird_warn_ignored_local_settings
	management_url=$(netbird_read_setting netbird_management_url)

	# With no NB_MANAGEMENT_URL in compose, mitmproxy falls back to the
	# mounted user settings and would send the setup key to that server.
	if netbird_local_server_differs \
		&& [[ -z "$(netbird_enrollment_management_url_from "$management_url")" ]]; then
		echo "$management_url in .sandcat/settings.local.json is not reachable from inside the container." | error
		echo "  Set netbird_enrollment_management_url in the same file to an address the container can dial." | error
		return 1
	fi

	local before after out
	before=$(cat "$proxy_compose")
	# Warnings are shown only when the file changes. Otherwise every run,
	# compose, and restart would repeat what init already printed.
	if ! out=$(apply_netbird_settings_env "$proxy_compose" "$management_url" 2>&1); then
		[[ -z "$out" ]] || printf '%s\n' "$out" >&2
		return 1
	fi
	after=$(cat "$proxy_compose")
	if [[ "$after" != "$before" ]]; then
		echo "NetBird settings changed; updated $proxy_compose" | info
		[[ -z "$out" ]] || printf '%s\n' "$out" >&2
	fi
	return 0
}
