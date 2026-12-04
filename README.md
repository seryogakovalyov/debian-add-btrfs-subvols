# Add Btrfs subvolumes to Debian

Migrate three directories on an existing Debian Btrfs installation to separate
subvolumes. This lets root snapshots exclude the mounted home, cache, and log
data after the original directories have been cleaned up.

| Directory | New subvolume |
| --- | --- |
| `/home` | `@home` |
| `/var/cache` | `@cache` |
| `/var/log` | `@log` |

The script copies data with `rsync`, backs up `/etc/fstab`, and checks the
replacement with `findmnt --verify` before installing it. The new mounts normally
take effect at the next boot. The originals stay in the root subvolume until
you explicitly run cleanup.

This is an experimental system migration utility. Try it in a disposable Debian
VM and make an external backup before using it on a system you rely on.

## Requirements

- A Debian installation with root mounted from a Btrfs subvolume below the
  filesystem top level, such as `@rootfs`.
- For a fresh migration, all three source directories must be ordinary
  directories in the root subvolume. Separate mounts, nested mounts,
  and nested subvolumes in the source trees require a different migration.
- Root access, `btrfs-progs`, `rsync`, and enough free space to keep both
  copies of the data during migration.
- Console access for the GRUB procedure and for recovery.

## Migrate from a minimal boot

1. Boot normally, install the dependencies, and copy the script somewhere
   accessible from the root filesystem. From a checkout of this repository:

   ```sh
   sudo apt install btrfs-progs rsync
   sudo install -m 0700 debian-add-btrfs-subvols.sh /root/debian-add-btrfs-subvols.sh
   ```

2. Reboot. In GRUB, press **e**, append `rw init=/bin/bash` to the line starting
   with `linux`, and boot the edited entry with **Ctrl+X**.
3. Run the migration and review the plan before confirming. Record the
   exact `/etc/fstab.bak.*` path printed by the script.

   ```sh
   bash /root/debian-add-btrfs-subvols.sh
   ```

4. After the script completes successfully, run `sync` and then `reboot -f`
   from the minimal shell. Boot the regular GRUB entry.
5. Verify that all three mountpoints use the expected subvolumes on the root
   filesystem. Inspect your files and check that your applications and services
   work before removing the originals.

   ```sh
   findmnt -t btrfs -o TARGET,SOURCE,FSROOT,UUID
   ```

## Roll back or clean up

**Roll back before cleanup.** Restoring the saved `fstab` and rebooting makes
the original directories visible again. Preserve any new or changed data from
the new subvolumes separately before switching back. If the system cannot boot
normally, use the same GRUB minimal-boot procedure to restore the file.

Run the following in a root shell, replacing the timestamp with the one printed
by your migration:

```sh
cp -a -- /etc/fstab.bak.YYYYMMDD-HHMMSS /etc/fstab
sync
```

Then reboot. The new subvolumes remain on disk.

**Clean up after verification.** This permanently deletes the original
directory contents. The script checks the mounted subvolume and filesystem
UUID, so verify the copied data yourself before confirming. After cleanup,
restoring `fstab` alone will expose the emptied directories. Recover the data
from your backup or copy it back from the new subvolumes.

```sh
sudo bash /root/debian-add-btrfs-subvols.sh --clean-old
```

## Optional modes

- `--snapshot` creates a read-only snapshot of the root subvolume before the
  migration. The snapshot lives on the same filesystem and can keep old data
  allocated after cleanup.
- `--online` permits migration while systemd is running. The script attempts to
  stop journald and rsyslog during the copy. Other processes can still modify
  files, and writes after the final copy stay in the original directories.
  Prefer the minimal-boot procedure for a consistent copy.
- `--resume` reuses existing destination subvolumes and allows replacement of
  existing `fstab` entries for the target paths. Use it only after verifying
  that the destinations belong to the interrupted migration. Synchronization
  can delete destination files that are absent from the source.
- `--nofail` allows boot to continue if one of the new mounts fails. Services
  may then write into the underlying directory in the root subvolume. Check
  all three mounts after boot.
- `--compress=OPTS` adds a compression mount option to the generated entries.
  Btrfs applies compression mount options filesystem-wide, generally based on
  the first mounted subvolume. Check the options used for the root mount if you
  intend to enable compression.
- `--yes` skips prompts, including the deletion prompts in cleanup mode.

## License

[MIT](LICENSE)
