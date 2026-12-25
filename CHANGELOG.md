# Changelog

All notable changes to `network_audit_control` are documented in this file.

## [3.0.0] - 2026-12-25

### Added
- **Linux Network Audit & Control Suite (`netguard.sh`):** Interactive TUI for Manjaro/Arch Linux featuring live socket auditing in Konsole tabs, background timer pausing, isolated offline namespaces (`unshare -r -n`), session PID freeze/kill and dual-stack `nftables` IP blocks, persistent `no-net` group rules with KDE `.desktop` launcher generation, `/etc/hosts` sinkhole management, and crash-safe `trap` cleanup.
- **Windows 11 Portable Edition (`NetGuard.bat`):** Self-contained Batch + PowerShell utility for stripped/custom Windows 11 builds featuring targeted service/task discovery, dynamic `netguard_targets.txt` domain shielding, live IPv4/IPv6 socket auditing, Win32 process suspend/resume (`NtSuspendProcess`/`NtResumeProcess`), TCP/IP null-route blocking, and `hosts` file management.
- **Open-Source Packaging:** Added `LICENSE` (MIT), `VERSION`, `.gitignore`, and `README.md`.
