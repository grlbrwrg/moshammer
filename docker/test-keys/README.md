# ⚠️ PUBLIC TEST-ONLY KEYS — NEVER USE THEM ANYWHERE ELSE ⚠️

**Every private key in this directory is committed to the repository and must be
treated as publicly known.** They exist only so the throwaway test server in
`docker/` has stable credentials and stable host-key fingerprints.

- Do **not** add these public keys to any real `authorized_keys` file.
- Do **not** load these private keys into an agent, Keychain, or the app on a
  device you use for anything real.
- Do **not** reuse the host keys for any real sshd.
- Anyone who has seen this repo can log in to a server that trusts them.

| File | Purpose |
|---|---|
| `tester_ed25519`, `tester_ed25519.pub` | Client key for user `tester` (Ed25519), no passphrase |
| `tester_ecdsa_p256`, `tester_ecdsa_p256.pub` | Client key for user `tester` (ECDSA P-256, same curve as the Secure Enclave keys), no passphrase |
| `host/ssh_host_ed25519_key{,.pub}` | Test server host key (Ed25519) |
| `host/ssh_host_ecdsa_key{,.pub}` | Test server host key (ECDSA P-256) |

Fingerprints (stable across image rebuilds, for TOFU tests):

```
client tester_ed25519      SHA256:epUnDxIUMLiml8ajMjBPXZWhR2FgHw2JKez5lnj6NsQ
client tester_ecdsa_p256   SHA256:6IDtALOpomp8qhb3hKhiHVocwcWl+HNnQEQxP2rkIr0
host   ssh_host_ed25519    SHA256:dU4aJhLX5XGCG7h9mlPTgrj4k2QGfCIq747AytYSnFA
host   ssh_host_ecdsa      SHA256:VuyYj/zLzLzYc66G6Lz/+/8ofIVYcV3IglLU+C/55q0
```

Git does not preserve `0600` permissions, and `ssh` refuses world-readable keys.
Copy a key somewhere and `chmod 600` it before use (`docker/smoke.sh` does this
in a temp dir).
