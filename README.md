# hermes-setup

A personal-assistant setup built on [Hermes Agent](https://github.com/NousResearch/hermes-agent):
Hermes receives your instructions, runs on a model provider you choose
(OpenCode Go by default), remembers you in plain Markdown files you own, and
dispatches implementation work to freebuff/opencode executing agents running
visibly in [herdr](https://github.com/herdrdev/herdr) panes.

## What is in here

- `herdr-mcp/herdr_mcp_server.py` — a stdlib-only MCP server exposing
  `dispatch_task`, `agent_status`, `agent_prompt`, `agent_collect`, and
  `agent_close`. It starts an executing agent in a new visible herdr tab,
  verifies prompt submission through herdr's agent events, collects terminal
  output plus git evidence, closes finished panes, and audit-logs every call.
- `skills/freebuff-herdr/SKILL.md` — the Hermes skill teaching the dispatch
  workflow: small chunks, one git worktree per issue, full-sentence
  specifications, verified submission, model switching when freebuff runs
  out of hours, diff review before merging, closing finished sessions.
- `memory/sync.sh` — automatic memory synchronization: commit dirty changes,
  pull, push, under a lock, with logging.
- `memory/post-receive` — a git hook for the bare memory repository that
  SSH-notifies every subscriber after a push so each one pulls immediately.
- `flake.nix` — Nix flake with a wrapped `hermes` package plus NixOS and
  Home Manager modules that install the wrapper and the memory-sync
  service/timer.
- `install.sh` — idempotent Termux installer/updater.

## Memory design

Memory is plain Markdown (`MEMORY.md`, `USER.md`, topic files) in one git
repository, synchronized between machines. The canonical bare remote lives
on the always-running phone (`~/git/hermes-memory.git`); working copies
(`~/hermes-memory`) live on the phone and on NixOS. The phone's Hermes is
the single writer. Every push notifies subscribers to pull; every machine
also pulls on boot/start and periodically, so an offline machine catches up
automatically. Credentials never belong in the memory repository.

## NixOS

Run Hermes directly:

```sh
nix run github:MBanucu/hermes-setup
```

Or add the flake to your system/Home Manager configuration:

```nix
{
  inputs.hermes-setup.url = "github:MBanucu/hermes-setup";

  # NixOS module (sync service for one user, linger enabled):
  imports = [ inputs.hermes-setup.nixosModules.default ];
  services.hermes-setup = {
    enable = true;
    user = "michi";
  };

  # Or the Home Manager module:
  imports = [ inputs.hermes-setup.homeManagerModules.default ];
  services.hermes-setup.enable = true;
}
```

Then clone the memory repository from the phone once
(`git clone ssh://…/git/hermes-memory.git ~/hermes-memory`), put your
OpenCode Go key in `~/hermes-trial/home/.env` as `OPENCODE_GO_API_KEY`
(mode 600), and run `hermes`.

Updating is `nix flake update hermes-setup` plus a rebuild; the wrapper
refreshes the MCP server and skill copies on every start.

## Termux (Android phone)

```sh
git clone https://github.com/MBanucu/hermes-setup
cd hermes-setup
./install.sh            # install
./install.sh --update   # update Hermes package and this setup
hermes-trial            # chat with your assistant
```

The installer adds the official signed Hermes Termux APT repository
(canary channel, fingerprint-verified), creates the isolated trial home,
copies your OpenCode Go key from an existing opencode auth file when
present, creates the bare memory repository with the subscriber
notification hook, installs the every-minute sync service and the
Termux:Boot script, and adds the `hermes-trial` command.

Add other machines as memory subscribers by listing them, one per line as
`<name> <ssh-target>`, in `~/git/hermes-memory.git/subscribers` on the
phone. Each subscriber needs an SSH target reachable from the phone and a
working copy at `~/hermes-memory` containing `sync.sh`.

## Tailnet web interface

The Hermes dashboard binds `127.0.0.1:9119` on the phone under a
termux-services service, and Tailscale Serve publishes it tailnet-only:

```sh
tailscale serve --bg --https=9119 http://127.0.0.1:9119
```

Set `dashboard.public_url` in the trial home's `config.yaml` to the exact
tailnet URL (for example `https://phone-router-phone.<tailnet>.ts.net:9119`)
or the dashboard's host-header defense rejects proxied requests with
`400 Invalid Host header`. Sign-in is a username and password set with
`hermes dashboard password`; the installer generates one and stores it mode
600 at `~/hermes-trial/dashboard-password.txt` for retrieval. Nothing is
exposed to the public internet: Funnel stays off for this port.

## Gotchas learned the hard way

- The Termux Hermes package may initially lack the `mcp` Python SDK; if
  `hermes mcp test herdr` fails with an ImportError, install MCP support
  into the Hermes venv and restart the gateway, because MCP tools only
  register for sessions started after the gateway knows the server.
- On Termux, `HERDR_BIN` must point at the real `~/bin/herdr` binary, not
  the npm shim, whose `#!/usr/bin/env sh` shebang fails under direct exec.
- Hermes' on-demand tool catalog needs `tool_search` with the exact tool
  name (`dispatch_task`) before MCP tools become callable in a session.
- On NixOS, `herdr agent prompt --wait` can return `agent_prompt_stalled`
  while the agent is already working; the MCP server falls back to polling
  agent status until the turn completes.
- Android can suspend Termux background processes; synchronization then
  pauses and catches up automatically on the next start.

## License

MIT
