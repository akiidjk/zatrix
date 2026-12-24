# Security

This project is pre-release. No version has received a security audit. Use synthetic data for testing.

Report vulnerabilities via [GitHub private reporting](https://github.com/akiidjk/zatrix/security/advisories/new) when enabled. If unavailable, request a private contact from the maintainer without disclosing details publicly. Include affected revision, impact and a minimal sanitized reproduction.

Coordinate disclosure with the maintainer. Prepare a private fix and regression test, review it independently, then publish an advisory and upgrade guidance.

Never record credentials, tokens, keys, message bodies, full payloads or unnecessary identifiers in diagnostics. Test redaction. No analytics, automatic crash uploads or silent plaintext credential fallback. Treat server content, media and local files as untrusted. Bound memory, time and input sizes. Never downgrade an encrypted send to plaintext. Desktop notifications leave the app: the notification server may show them on a locked screen and store them. They carry no room, sender or text unless the user chooses more, and full content also covers decrypted messages.

A new recovery key is shown once and stored nowhere by Zatrix. It leaves the app only if the user copies it, which puts it on the system clipboard, or saves it to a new file that only its owner can read where the platform allows. It is hidden from screen readers, which can copy or save it instead. An exported room key file can decrypt messages; it is protected only by its passphrase.

Saved sessions and crypto store passphrases are protected by the OS for the current user, not against other programs that run as that user. This applies to DPAPI on Windows in particular. See [architecture](ARCHITECTURE.md#read-only-workspace-and-session-restoration).
