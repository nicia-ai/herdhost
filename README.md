# herdhost

Turn a fresh cloud machine into a NixOS box running the latest coding harnesses
(Claude Code, Codex, OpenCode, Antigravity), then work on it from your laptop
with [`herdr --remote`](https://herdr.dev).

## Quick start

You need [Nix](https://nixos.org/download) and [herdr](https://herdr.dev) on
your laptop (Linux or Apple silicon), and a **fresh** Ubuntu or Debian machine
you can SSH into with a key: x86_64 or arm64, with at least 4 GB RAM and 20 GB
disk (40 GB recommended).
**Provisioning erases that machine.**

```sh
git clone https://github.com/nicia-ai/herdhost && cd herdhost
```

**EC2** (raise the root volume from the 8 GB default; allow inbound port 22)

```sh
./herdhost provision mybox ubuntu@<public-ip> -i ~/.ssh/mykey.pem
```

**OVH** and other VPSes or dedicated servers

```sh
./herdhost provision mybox ubuntu@<ip>      # or debian@, or root@
```

It asks before erasing anything, takes about 10 minutes, and adds `mybox` to
your SSH config.

## Log in to your harnesses

```sh
ssh mybox
```

| Harness     | Subscription                | or API key in `~/.config/herdhost/keys.env` |
| ----------- | --------------------------- | ------------------------------------------- |
| Claude Code | `claude`, then `/login`     | `ANTHROPIC_API_KEY`                         |
| Codex       | `codex login --device-auth` | `OPENAI_API_KEY` [1]                        |
| OpenCode    | `opencode`, then `/connect` | `OPENROUTER_API_KEY`, or any provider's     |
| Antigravity | `agy login --no-browser`    | `GEMINI_API_KEY` [2]                        |

[1] Then, in a new shell: `printenv OPENAI_API_KEY | codex login --with-api-key`\
[2] Also set `"modelProvider": "gemini"` in `~/.gemini/antigravity-cli/settings.json`

Use whichever you have; keys load in every new shell. For GitHub, run
`gh auth login` and set `git config --global user.name` and `user.email`.

## Code

```sh
herdr --remote mybox
```

On first launch, accept herdr's offer to install its agent integrations.
Sessions keep running on the host when you disconnect.

## Maintain

```sh
./herdhost update mybox    # latest harnesses, tools and OS patches
./herdhost deploy mybox    # apply your edits to hosts/mybox.nix
```

`hosts/mybox.nix` is an ordinary NixOS module, so add
[packages](https://search.nixos.org/packages) and
[options](https://search.nixos.org/options) there. Commit it, along with
`flake.lock`, to your own copy of this repository. If an update misbehaves,
`ssh admin@mybox sudo nixos-rebuild switch --rollback` undoes it.

## What you get

- **Two accounts.** `agent` runs the harnesses and has no sudo. `admin` has
  sudo: `ssh admin@mybox`.
- **Key-only SSH.** To close the public port, run
  `ssh admin@mybox sudo tailscale up`, set `herdhost.publicSsh = false;`, point
  `HostName` in `~/.ssh/herdhost/mybox.conf` at the Tailscale address, and
  deploy.
- **Guard rails.** Every harness refuses the commands in
  `herdhost.deniedCommands` (publishing packages, `terraform apply`, ...), and
  Claude Code starts sandboxed. These reduce accidents; they are not a security
  boundary.
- **Tools.** Rust, Node, Python with uv, C compiler, rootless Docker
  (Podman), direnv, tmux, gh.

Harnesses come from [llm-agents.nix](https://github.com/numtide/llm-agents.nix)
and its binary cache, which the host is configured to trust.

## Test

```sh
nix flake check --no-build --all-systems   # evaluates both architectures
tests/e2e.sh                               # provisions a real Ubuntu VM in QEMU
```

## License

[Apache 2.0](LICENSE)
