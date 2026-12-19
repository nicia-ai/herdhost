# Runs on the target over SSH, before provisioning. Prints KEY=VALUE facts
# about the machine and the disk its root filesystem is on.
set -eu

# /dev/root and friends are not real device nodes, so resolve by number.
root_device=/dev/$(basename "$(readlink -f "/sys/dev/block/$(findmnt -nro MAJ:MIN /)")")
[ -b "$root_device" ] || root_device=$(findmnt -nvro SOURCE /)
disk_name=$(lsblk -lnso NAME,TYPE "$root_device" | awk '$2 == "disk" { print $1; exit }')
disk=/dev/$disk_name

# Kernel names can change between the current system and NixOS; by-id cannot.
stable_disk=$disk
for link in /dev/disk/by-id/*; do
  case "$(basename "$link")" in
    nvme-* | scsi-* | virtio-* | ata-* | wwn-*) ;;
    *) continue ;;
  esac
  [ "$(readlink -f "$link")" = "$disk" ] || continue
  if [ "$stable_disk" = "$disk" ] || [ "${#link}" -lt "${#stable_disk}" ]; then
    stable_disk=$link
  fi
done

echo "architecture=$(uname -m)"
echo "memory_mib=$(awk '/^MemTotal:/ { print int($2 / 1024) }' /proc/meminfo)"
echo "virtualization=$(systemd-detect-virt 2>/dev/null || true)"
echo "disk=$stable_disk"
echo "disk_gib=$(($(lsblk -bdno SIZE "$disk") / 1073741824))"
# Keys with options (such as EC2's disabled root login) and the temporary key
# of an interrupted nixos-anywhere run are not the user's own.
awk '$1 ~ /^(ssh-|ecdsa-|sk-)/ && $3 != "nixos-anywhere" { print "authorized_key=" $1 " " $2 }' \
  "$HOME/.ssh/authorized_keys"
