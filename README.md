# proxmox-update-containers

Check, update and restart the LXC containers on a Proxmox VE host, from one guided script.

It lists which running containers have updates, asks which to update, takes a snapshot or backup of each one first where possible, and then offers to restart the ones that need it. Nothing changes until you answer Y.

## Usage

Run it as root in a terminal on the Proxmox host:

```sh
bash update-containers.sh          # guides you through
bash update-containers.sh --help   # full explanation
```

If a container runs your DNS server, put its ID in `UPDATE_LAST` near the top of the script so that it's updated last.

## Supported containers

Debian, Ubuntu, Devuan, TurnKey (apt), Alpine (apk), Fedora, Rocky, AlmaLinux, CentOS Stream (dnf/yum), Arch (pacman) and openSUSE (zypper). Others are skipped.

## Good to know

- It updates OS packages only. Apps installed by scripts, pip or Docker need their own update method.
- Stopped containers are never updated or started.
- Snapshots and backups don't include bind-mounted host folders.
- The summary at the end shows how to roll back.

## License

[GPL-3.0](LICENSE). No warranty. Not affiliated with Proxmox.
