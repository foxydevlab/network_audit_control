# `network_audit_control` (v3.0.0)

**Interactive process network auditing, traffic control, and domain sinkhole suite for Linux (`netguard.sh`) with a portable Windows 11 port (`NetGuard.bat`).**

---
<img width="1129" height="547" alt="network_audit_control_20261225_232611" src="https://github.com/user-attachments/assets/3f4808ce-e371-496b-bd37-94252b2c15e0" />

## Overview

`network_audit_control` provides menu-driven terminal utilities for inspecting active network connections, temporarily isolating or pausing processes, managing persistent offline app groups, and blocking unwanted domains via `hosts` files—with automatic session rollback and backup safeguards.

* **`netguard.sh` (Manjaro / Arch Linux):** Tested and verified on Manjaro Linux. Uses native Linux kernel namespaces (`unshare`), `nftables`, `ss`, `systemctl`, and `/etc/hosts` with automatic `trap` cleanup on exit.
* **`NetGuard.bat` (Windows 11 Portable Edition):** Self-contained Windows Batch + PowerShell port targeting Windows 11 builds. *(Note: Included as an initial Windows port and has not yet been tested on a live Windows machine.)*

---

## Project Structure

```text
network_audit_control/
├── netguard.sh       # Linux network audit & control TUI (Manjaro / Arch)
├── NetGuard.bat      # Windows 11 portable Batch + PowerShell edition (untested)
├── LICENSE           # MIT License
├── VERSION           # Current version (3.0.0)
├── CHANGELOG.md      # Release history
└── README.md         # Project documentation
```

---

## Linux Edition (`netguard.sh`)

### Key Features
* **Live Socket Auditing:** Opens real-time socket monitors in separate Konsole tabs (`ss -tunap`) filtered by process or connection state.
* **Background Timer & Service Control:** Lists and temporarily pauses non-essential systemd user/system timers with one-key restoration.
* **Isolated Offline Execution (`unshare`):** Launches applications inside an isolated network namespace (`unshare -r -n`) so they run completely offline without touching system-wide rules.
* **Session Process Freeze & Dual-Stack `nftables` Blocks:** Suspends active process PIDs (`SIGSTOP`/`SIGCONT`) or applies temporary IPv4/IPv6 `nftables` drop rules that automatically clear when the session exits.
* **Persistent `no-net` Group & KDE Launcher Generator:** Assigns selected desktop applications to a dedicated `no-net` Linux group blocked by `nftables`, and generates `.desktop` wrappers for KDE Plasma.
* **Atomic `/etc/hosts` Sinkhole:** Blocks or unblocks domains safely with timestamped backups and automatic state restoration via `trap cleanup EXIT INT TERM`.

### Requirements (Linux)
* **OS:** Manjaro / Arch Linux (or compatible systemd + `nftables` Linux distribution)
* **Core Utilities:** `bash`, `ss` (`iproute2`), `nft` (`nftables`), `unshare` (`util-linux`), `systemctl`, `sudo`
* **Optional:** `konsole` (for spawning live watch tabs)

### Usage (Linux)
```bash
chmod +x netguard.sh
./netguard.sh
```

---

## Windows 11 Edition (`NetGuard.bat`)

### Key Features
* **Self-Contained Batch + PowerShell Architecture:** Requires no third-party installers or external Python/Node runtimes.
* **Live IPv4/IPv6 Connection Auditing:** Inspects active TCP/UDP endpoints mapped to owning process names and PIDs.
* **Win32 Process Suspend / Resume:** Temporarily freezes or resumes target processes via native Windows API calls (`NtSuspendProcess` / `NtResumeProcess`).
* **Domain Shielding (`hosts` + Null-Route):** Manages domain blocks via `netguard_targets.txt` and Windows `hosts` entries with automatic backups.

### Requirements (Windows)
* **OS:** Windows 10 / Windows 11 with PowerShell 5.1+
* **Privileges:** Administrator elevation (required for `hosts` modification and firewall/route rules)

### Usage (Windows)
1. Right-click `NetGuard.bat` and select **Run as administrator**.
2. Follow the interactive numbered menu prompts.

---

## Disclaimer & License

* **Use at Your Own Risk:** Network firewall rules, process suspension, and `hosts` modifications affect system connectivity. Always review active rules before applying persistent changes.
* **License:** Released under the [MIT License](LICENSE) — `Copyright (c) 2026 foxydevlab`.
