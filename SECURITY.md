# Security policy

Uzzy runs the official Claude Code, Codex and Antigravity CLIs and reads Cursor's session on your Mac, so a bug that leaks a token, reads a CLI's credentials, writes a credential, leaves a CLI process running or sends data anywhere other than the providers' own endpoints is a security issue.

## Reporting a vulnerability

Report it privately through GitHub: open the repository's **Security** tab and choose **Report a vulnerability** ([private vulnerability reporting](https://docs.github.com/code-security/security-advisories/guidance-on-reporting-and-writing-information-about-vulnerabilities/privately-reporting-a-security-vulnerability)). Do not open a public issue.

Include what you observed, how to reproduce it and the Uzzy version you run (or the commit, if you built it yourself). Never include real tokens, emails, account IDs or unredacted provider responses; replace them with placeholders.

This is a personal project maintained on a best-effort basis: expect an acknowledgement within a few days, not a guaranteed fix time.

## Supported versions

Only the latest release is supported; fixes ship in a new release.
