# Security policy

**English** · [简体中文](SECURITY.zh-Hans.md) · [日本語](SECURITY.ja.md)  |  [Project home](README.md)

Please [report vulnerabilities privately](https://github.com/charsdavy/tentacle/security/advisories/new). Include the affected version or commit, platform, connection method, impact and a minimal example with synthetic data. Security fixes target the current main branch.

Pairing a device can grant it shell access as the Mac user. Approve only devices you recognize. If a device is lost, revoke its authorization on the host. Generating a new invitation does not revoke existing authorizations.

Keep pairing codes, QR images, keys, tokens, host state, device details, transcripts, terminal output and unredacted build logs out of public reports. Revoke any exposed credentials before reporting an incident. Use a separate test account for development when the Mac already runs a production host.
