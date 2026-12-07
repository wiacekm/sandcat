#!/usr/bin/env bats

setup() {
	load test_helper
}

@test "compose-proxy.yml does not mount l7_revoke_rpc" {
	run grep -F "l7_revoke_rpc" "$SCT_TEMPLATEDIR/devcontainer/sandcat/compose-proxy.yml"
	assert_failure
}

@test "compose-proxy.yml does not mention CAPABILITY_L7_RECORD" {
	run grep -F "CAPABILITY_L7_RECORD" "$SCT_TEMPLATEDIR/devcontainer/sandcat/compose-proxy.yml"
	assert_failure
}

# NetBird writes a random mitmweb password onto the mitmproxy-config volume.
# init without --netbird restores --set web_password=mitmproxy and does not
# touch the volume, so the stock entrypoint has to delete the leftover file
# or sandcat proxy prints a password the UI no longer uses.
@test "stock entrypoint deletes a leftover NetBird web_password" {
	run grep -F "rm -f /home/mitmproxy/.mitmproxy/dns.conf /home/mitmproxy/.mitmproxy/web_password" \
		"$SCT_TEMPLATEDIR/devcontainer/sandcat/compose-proxy.yml"
	assert_success
}

@test "composefile.bash has no enable_capability function" {
	run grep -E '^enable_capability\(\)' "$SCT_LIBDIR/composefile.bash"
	assert_failure
}
