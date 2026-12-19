#!/usr/bin/env bash
# End to end: boot a stock Ubuntu cloud image in QEMU, provision it with the
# real CLI, and use it the way a person would. Needs nix, python3, and KVM or
# Apple's hypervisor; a foreign GUEST_ARCH runs emulated and takes much longer.
#
#   tests/e2e.sh     # GUEST_ARCH=aarch64|x86_64  MEMORY_MIB=4096  KEEP=1 (VM files)
set -euo pipefail

repo_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
host_arch="$(uname -m | sed 's/arm64/aarch64/')"
guest_arch="${GUEST_ARCH:-$host_arch}"
memory_mib="${MEMORY_MIB:-4096}"
cache_dir="${XDG_CACHE_HOME:-$HOME/.cache}/herdhost-e2e"
work_dir="$(mktemp -d "${TMPDIR:-/tmp}/herdhost-e2e.XXXXXX")"
checkout="$work_dir/checkout"
ssh_dir="$work_dir/ssh"
failures=0
vm_pid=""

cleanup() {
  [ -z "$vm_pid" ] || kill "$vm_pid" 2>/dev/null || true
  if [ -n "${KEEP:-}" ] || [ "$failures" -ne 0 ]; then
    echo "files kept in $work_dir (console.log has the VM's serial output)"
  else
    rm -rf "$work_dir"
  fi
}
trap cleanup EXIT

check() {
  local description="$1" output
  shift
  if output="$("$@" 2>&1)"; then
    printf 'ok    %s\n' "$description"
  else
    printf 'FAIL  %s\n%s\n' "$description" "$(sed 's/^/      /' <<<"$output" | tail -n 25)"
    failures=$((failures + 1))
  fi
}
refuses() { ! "$@"; }
on_host() { ssh -o BatchMode=yes e2e "$@"; }
as_admin() { ssh -o BatchMode=yes admin@e2e "$@"; }

# --- VM ----------------------------------------------------------------------

case "$guest_arch" in
  aarch64) image=noble-server-cloudimg-arm64.img machine=virt ;;
  x86_64) image=noble-server-cloudimg-amd64.img machine=q35 ;;
  *) echo "unsupported GUEST_ARCH: $guest_arch" >&2; exit 64 ;;
esac
image_url=https://cloud-images.ubuntu.com/noble/current
mkdir -p "$cache_dir" "$ssh_dir" "$work_dir/seed" "$work_dir/bin"
if [ ! -f "$cache_dir/$image" ]; then
  curl -fL --progress-bar -o "$cache_dir/$image.partial" "$image_url/$image"
  expected="$(curl -fsSL "$image_url/SHA256SUMS" | awk -v image="*$image" '$2 == image { print $1 }')"
  python3 - "$cache_dir/$image.partial" "$expected" <<'PYTHON'
import hashlib, sys
with open(sys.argv[1], "rb") as image:
    actual = hashlib.file_digest(image, "sha256").hexdigest()
sys.exit(0 if actual == sys.argv[2] else f"checksum mismatch: {actual}")
PYTHON
  mv "$cache_dir/$image.partial" "$cache_dir/$image"
fi

qemu="$(nix --extra-experimental-features 'nix-command flakes' build --no-link --print-out-paths nixpkgs#qemu)"
"$qemu/bin/qemu-img" create -q -f qcow2 -F qcow2 -b "$cache_dir/$image" "$work_dir/disk.qcow2" 40G

ssh-keygen -q -t ed25519 -N "" -f "$ssh_dir/key"
cat >"$work_dir/seed/user-data" <<CLOUD_CONFIG
#cloud-config
ssh_authorized_keys:
  - $(cat "$ssh_dir/key.pub")
CLOUD_CONFIG
echo "instance-id: e2e" >"$work_dir/seed/meta-data"

port="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
accelerator=tcg cpu=max
if [ "$guest_arch" = "$host_arch" ]; then
  cpu=host
  [ "$(uname)" = Darwin ] && accelerator=hvf || accelerator=kvm
fi
firmware=()
if [ "$guest_arch" = aarch64 ]; then
  truncate -s 64M "$work_dir/efi-vars.fd"
  firmware=(
    -drive "if=pflash,format=raw,readonly=on,file=$qemu/share/qemu/edk2-aarch64-code.fd"
    -drive "if=pflash,format=raw,file=$work_dir/efi-vars.fd"
  )
fi
"$qemu/bin/qemu-system-$guest_arch" \
  -machine "$machine" -accel "$accelerator" -cpu "$cpu" -smp 6 -m "$memory_mib" \
  ${firmware[@]+"${firmware[@]}"} \
  -drive "if=none,id=root,format=qcow2,file=$work_dir/disk.qcow2,discard=unmap" \
  -device virtio-blk-pci,drive=root,serial=herdhost-root \
  -blockdev "driver=vvfat,node-name=seed,dir=$work_dir/seed,label=CIDATA,read-only=on" \
  -device virtio-blk-pci,drive=seed \
  -nic "user,model=virtio-net-pci,hostfwd=tcp:127.0.0.1:$port-:22" \
  -display none -monitor none -serial "file:$work_dir/console.log" &
vm_pid=$!

# Everything below uses a private SSH config, never the one in ~/.ssh.
cat >"$ssh_dir/config" <<SSH_CONFIG
Host 127.0.0.1
  Port $port
Host *
  UserKnownHostsFile $ssh_dir/known_hosts
SSH_CONFIG
printf '#!/bin/sh\nexec %s -F %s "$@"\n' "$(command -v ssh)" "$ssh_dir/config" >"$work_dir/bin/ssh"
chmod +x "$work_dir/bin/ssh"
export PATH="$work_dir/bin:$PATH" HERDHOST_SSH_CONFIG="$ssh_dir/config"

echo "waiting for Ubuntu ($guest_arch, $accelerator) on port $port"
until ssh -i "$ssh_dir/key" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=5 \
  ubuntu@127.0.0.1 'cloud-init status --wait >/dev/null; grep PRETTY /etc/os-release' 2>/dev/null; do
  kill -0 "$vm_pid" || { failures=1; exit 1; }
  sleep 2
done

# --- provision ---------------------------------------------------------------

mkdir "$checkout"
(cd "$repo_dir" && tar --exclude .git --exclude 'hosts/*.nix' -cf - .) | tar -xf - -C "$checkout"
failures=1 # until provisioning succeeds, keep the evidence
"$checkout/herdhost" provision e2e ubuntu@127.0.0.1 -i "$ssh_dir/key" --yes
failures=0
echo
cat "$checkout/hosts/e2e.nix"
echo

check "ssh e2e logs in as agent" on_host '[ "$(whoami)" = agent ]'
check "agent has no sudo" on_host '! sudo -n true'
check "admin has sudo" as_admin 'sudo -n true'
check "root login is refused" refuses ssh -o BatchMode=yes root@e2e true
check "no failed units" on_host 'systemctl list-units --failed --no-legend | tee /dev/stderr | { ! grep -q .; }'
for harness in claude codex opencode agy herdr; do
  check "$harness runs over non-interactive SSH" on_host "$harness --version"
done

check "keys.env reaches new interactive shells" on_host '
  echo "OPENAI_API_KEY=e2e-key" >>~/.config/herdhost/keys.env
  [ "$(bash -ic "printenv OPENAI_API_KEY" 2>/dev/null)" = e2e-key ]'
check "admin cannot read the keys without sudo" as_admin '! cat /home/agent/.config/herdhost/keys.env'
check "codex refuses a denied command" on_host '
  codex execpolicy check --rules /etc/codex/rules/herdhost.rules -- npm publish | grep -q forbidden'
check "opencode loads the denied commands" on_host '
  cd && opencode debug config | jq -e "[.[].info.permissions[]? | select(.resource == \"npm publish*\").effect] == [\"deny\"]"'
check "claude policy lists the denied commands" on_host '
  jq -e ".permissions.deny | index(\"Bash(npm publish:*)\")" /etc/claude-code/managed-settings.json'
for harness in claude codex opencode; do
  check "herdr integration installs for $harness" on_host "herdr integration install $harness"
done
check "bubblewrap sandbox starts" on_host 'bwrap --ro-bind / / --dev /dev --proc /proc --unshare-net true'
check "git config --global is writable" on_host 'git config --global user.name e2e'
check "cargo builds through sccache" on_host '
  cd "$(mktemp -d)" && cargo init -q --name e2e && cargo run -q | grep "Hello, world!" &&
  sccache --show-stats | grep -E "Compile requests +[1-9]"'
check "npm prebuilt binaries run" on_host 'npx --yes esbuild --version'
check "uv runs a downloaded Python" on_host 'uv run --no-project --managed-python --python 3.13 python -V'
check "rootless containers run" on_host 'docker run --rm docker.io/library/alpine:3 true'

# --- herdr --remote, deploy, reboot ------------------------------------------

herdr_attaches() {
  # A real terminal client, with its own config so a running local herdr is
  # left alone, and plain `ssh` so it uses the private SSH config.
  mkdir -p "$work_dir/config/herdr"
  printf '[remote]\nmanage_ssh_config = false\n' >"$work_dir/config/herdr/config.toml"
  env -u HERDR_ENV -u HERDR_SOCKET_PATH -u HERDR_PANE_ID XDG_CONFIG_HOME="$work_dir/config" \
    python3 - "$work_dir/herdr.log" <<'PYTHON'
import fcntl, os, pty, select, signal, struct, sys, termios, time
pid, terminal = pty.fork()
if pid == 0:
    os.environ["TERM"] = "xterm-256color"
    os.execvp("herdr", ["herdr", "--remote", "e2e"])
fcntl.ioctl(terminal, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 120, 0, 0))
deadline, output = time.monotonic() + 120, b""
try:
    while time.monotonic() < deadline and b"herdr-e2e-42" not in output:
        if select.select([terminal], [], [], 1)[0]:
            output += os.read(terminal, 65536)
        else:
            # Idle: close any first-run dialog, clear the line, try the command.
            for keys in (b"\x1b", b"\x03", b"echo herdr-e2e-$((6*7))\r"):
                os.write(terminal, keys)
                time.sleep(0.3)
except OSError:
    pass
os.kill(pid, signal.SIGKILL)
with open(sys.argv[1], "wb") as log:
    log.write(output)
sys.exit(0 if b"herdr-e2e-42" in output else f"no remote shell; last output: {output[-1500:]!r}")
PYTHON
}
if command -v herdr >/dev/null; then
  check "herdr --remote e2e opens a shell" herdr_attaches
  check "the herdr server survives the disconnect" on_host 'herdr status server | tee /dev/stderr | grep -qx "status: running"'
else
  echo "skip  herdr --remote e2e (herdr is not installed here)"
fi

sed -i.bak '$d' "$checkout/hosts/e2e.nix"
printf '  environment.etc."e2e-deployed".text = "yes";\n}\n' >>"$checkout/hosts/e2e.nix"
check "deploy applies a config change" "$checkout/herdhost" deploy e2e
check "the change is live" on_host 'grep -q yes /etc/e2e-deployed'

boot_id="$(on_host cat /proc/sys/kernel/random/boot_id)"
as_admin 'sudo systemctl reboot' || true
rebooted() {
  local deadline=$((SECONDS + 600)) current
  while [ "$SECONDS" -lt "$deadline" ]; do
    current="$(on_host cat /proc/sys/kernel/random/boot_id 2>/dev/null || true)"
    [ -z "$current" ] || [ "$current" = "$boot_id" ] || return 0
    sleep 2
  done
  return 1
}
check "comes back after a reboot" rebooted
check "the deployed change survived the reboot" on_host 'grep -q yes /etc/e2e-deployed'
check "keys.env kept the user's edit" on_host 'grep -q e2e-key ~/.config/herdhost/keys.env'

echo
if [ "$failures" -ne 0 ]; then
  echo "$failures check(s) failed"
  exit 1
fi
echo "all checks passed"
