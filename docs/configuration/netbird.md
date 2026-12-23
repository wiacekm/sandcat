# NetBird mesh

With `--netbird`, the mitmproxy container joins a [NetBird](https://netbird.io)
mesh as a peer, so the agent can reach services on that mesh. Mesh traffic goes
through mitmproxy like all other traffic: [network rules](network-rules.md) and
[secret substitution](secrets.md) apply to it.

Sandcat connects to a management server but does not create one. Use NetBird
Cloud, a server you already have, or the
[local lab example](https://github.com/VirtusLab/sandcat/tree/master/docs/examples/netbird-server).

## Setup

1. In the NetBird dashboard (<https://app.netbird.io> for cloud), create a
   **Setup Key** and an **API Key** (personal access token).

2. Initialize the project.

   ```bash
   # NetBird Cloud
   sandcat init --agent claude --ide vscode --netbird \
     --netbird-management-url cloud --name myproject

   # Self-hosted server
   sandcat init --agent claude --ide vscode --netbird \
     --netbird-management-url https://netbird.example.com --name myproject
   ```

3. Add the keys to your user settings with `sandcat edit user-settings`:

   ```json
   "netbird_enrollment_key": "<setup key>",
   "netbird_api_token": "<API key>"
   ```

4. If your self-hosted server does not use the `netbird.selfhosted` zone, set
   `netbird_dns_domain` in the same file.

5. Start the sandbox with `sandcat run`. While it is running, check the
   connection from another terminal in the project directory:

   ```bash
   sandcat compose exec mitmproxy netbird status
   ```

The peer appears in the dashboard as `<project>-proxy`. NetBird's own access
policies decide which peers it can reach. The
[proxy-peer example](https://github.com/VirtusLab/sandcat/tree/master/docs/examples/proxy-peer)
shows a complete setup with a test service.

## Settings

| Key | Purpose | Read from |
|-----|---------|-----------|
| `netbird_enrollment_key` | Setup key that enrolls mitmproxy | User |
| `netbird_api_token` | Sets the peer's DNS label. Without it, enrollment still works, but the peer's DNS name can include an IP suffix | User |
| `netbird_management_url` | Management server. Empty or `cloud` means NetBird Cloud | User, local |
| `netbird_enrollment_management_url` | Address mitmproxy uses to reach the server. Needed when the management URL is `localhost` | User, local |
| `netbird_dns_domain` | DNS zone of the mesh. Defaults to `netbird.selfhosted`; cloud always uses `netbird.cloud` | User, local |

"User" is `~/.config/sandcat/settings.json`. "Local" is the project's
`.sandcat/settings.local.json`, which takes precedence.

Sandcat ignores these keys in the committed `.sandcat/settings.json`. It reads
them from `settings.local.json` only when git reports that file as untracked.
If the file is tracked, is a symlink, or the project is not a git work tree,
sandcat prints a warning and uses your user settings. Otherwise a project could
send your credentials to another server.

If you got the project as an archive, check `.sandcat/settings.local.json`
before you run `git init`. After that, git reports a file from the archive as
untracked, the same as one you created.

The two credentials can be literals or `op://` / `pass://` references. The
environment variables `NB_SETUP_KEY` and `NB_API_TOKEN` override them.

## Overriding settings for one project

Put the keys in `.sandcat/settings.local.json`. You do not need to run
`sandcat init` again.

Change only the DNS zone:

```json
{
  "netbird_dns_domain": "mesh.example.com"
}
```

Use another server:

```json
{
  "netbird_management_url": "https://netbird.example.com",
  "netbird_dns_domain": "mesh.example.com"
}
```

Use NetBird Cloud when your user settings point at a self-hosted server:

```json
{
  "netbird_management_url": "cloud"
}
```

When the local file selects a different server, the enrollment URL and DNS zone
from user settings are ignored, because they belong to the other server. Set
them in the local file if the new server needs them.

The credentials still come from user settings, and a setup key works only on the
server that issued it. For a project on another server, pass that server's keys
through `NB_SETUP_KEY` and `NB_API_TOKEN`.

## Applying changes

`sandcat run`, `sandcat restart`, and `sandcat compose` read these settings each
time and update the generated compose file. `--build` is not required.

- Sandbox running: `sandcat restart`
- Sandbox stopped: `sandcat run`, or reopen the project in the IDE

## Running `init` again

| Command | Effect on saved NetBird settings |
|---------|----------------------------------|
| `--netbird` without a URL | Keeps the saved server, enrollment URL, and DNS zone |
| `--netbird-management-url <same URL>` | Keeps them |
| `--netbird-management-url <other URL>` | Saves the new server and clears the old enrollment URL and DNS zone |
| `--netbird-management-url cloud` | Switches to cloud and clears them |

If no server is saved and you gave no URL, `init` uses cloud. When it also
prompts for other options, it asks for the server first, with cloud as the
default.

These settings are shared by all your projects. To change one project only, use
`settings.local.json`.

## Server on localhost

`localhost` inside the mitmproxy container is the container itself, so a server
on your own machine needs a second address:

```json
"netbird_management_url": "http://localhost:33073",
"netbird_enrollment_management_url": "http://<docker-host-ip>:33073"
```

If `settings.local.json` selects a `localhost` server without an enrollment URL,
`sandcat run` and `sandcat restart` stop with an error. Starting from the IDE
only logs a warning and keeps the previous NetBird settings.
