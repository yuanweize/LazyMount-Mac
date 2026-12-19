# Security and privacy

Report suspected vulnerabilities through [private GitHub reporting](https://github.com/yuanweize/LazyMount-Mac/security/advisories/new). If unavailable, request a private contact channel without posting exploit details. Include the build, architecture, mode, affected component and a minimal synthetic example. Remove credentials, tokens, private hosts, paths, usernames, UUIDs and identifying metadata. Never attach Keychain exports, Rclone configuration, raw sessions or production journals.

## Trust boundaries

- Public 4.0.0, 4.1.0 and 4.1.1 packages are ad hoc signed without Developer ID or notarization. A checksum verifies file consistency. It cannot authenticate the publisher. Use source you trust and keep macOS security controls enabled.
- The per-user local socket trusts processes running as the same user. Protect the login session. Keep private state owner-only and never share the directory across accounts.
- The background worker uses Keychain access without interactive prompts. Preserve the app and worker identity across upgrades. The Rclone control endpoint uses authenticated loopback. Keep the remote configuration and cache private.
- A successful read, a completed sync and durable remote persistence are separate checks. Use independent backups. Do not force detach, clear a dirty cache or launch simultaneous writers to recover.
- The 4.x Swift implementation is the current development line. Historical installers and runtimes are retired. Version 4.1 can check GitHub for updates. Keep your original signing identity and verify transfer queues before installation. Follow [releases](https://github.com/yuanweize/LazyMount-Mac/releases) for updates.

See [runtime architecture](docs/engineering/native-runtime.md) and [dependency notices](THIRD_PARTY.md).
