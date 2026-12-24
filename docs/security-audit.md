# Security audit

[← Back to the README](../README.md)

`unraid/security-audit.sh` runs weekly (Monday 09:20, after the health report). It is
read-only apart from its own state on the flash drive.

**Hard rules** alert every run while broken: sshd allowing passwords, an SMB share open to
guests, NFS on with a public export, Unraid Connect remote access on, Vaultwarden signups or
`/admin` enabled, a secret file in `user.scripts` that isn't mode 600, a read-write
`docker.sock` mount, an NPM certificate close to expiry.

**Drift**: the attack surface is written as one fact per line (listening ports, authorized
keys, accounts, containers and their images, privileged / host-network / socket containers,
NPM hosts and access lists, share exports, webGUI SSL) and compared with an accepted
baseline. Anything added or removed is a warning until it has been looked at and accepted.
A new port is often just a new container; the point is that nothing changes unseen.

```bash
bash security-audit.sh --print     # preview: no notification, no state saved
bash security-audit.sh --accept    # after reviewing drift: current state becomes the baseline
```

The first run records the baseline. Overrides go in
`/boot/config/plugins/user.scripts/security-audit.conf`.

Once a month, `/monthly-review` (a Claude Code command, kept private) runs both
reports and the checks a cron job can't judge: monitoring health, patch levels and pinned
images, exposure review, credential age, backup restore tests (quarterly) and the open
backlog. It is read-only and ends in a list of proposed actions.
