# Security

Moshammer is an SSH and Mosh client that holds private keys. Reports of security problems
are very welcome.

## Reporting a vulnerability

Use GitHub's private vulnerability reporting: the **Security** tab of this repository,
then **Report a vulnerability**. Please do not open a public issue for it.

Helpful in a report: the app version, the iOS version, whether SSH or Mosh was in use, and
steps that show the problem. Never include private keys, passwords or session keys.

There is one maintainer and no guaranteed response time; reports are answered as soon as
possible, and you are credited in the fix if you wish.

## Scope

In scope: the app and everything under `Sources/`, the patch in `Vendor/swift-nio-ssh`,
and the config file handling. The keys under `docker/test-keys/` are public test keys for
the local test server and are not a finding.

## What the app promises

- Private keys, passphrases, passwords, session keys and terminal content are never logged.
- No analytics and no network calls other than the user's own SSH and Mosh connections.
- Host keys are trusted on first use; a changed host key stops the connection.
- OSC 52 clipboard *read* requests are never honoured.

The last audit against these rules is in [`docs/security-audit.md`](docs/security-audit.md).
