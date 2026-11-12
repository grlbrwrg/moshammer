# Licence texts that are not in a checkout

Inputs of `Scripts/make-notices.sh` for code that ships in the app without its licence file:

| File | For | Source | SHA-256 |
|---|---|---|---|
| `BoringSSL-LICENSE` | BoringSSL, vendored by swift-crypto as `Sources/CCryptoBoringSSL` (revision in its `hash.txt`) without the licence file | `https://raw.githubusercontent.com/google/boringssl/0226f30467f540a3f62ef48d453f93927da199b6/LICENSE` | `827c8d8fc207c2392794eef9e00fe246f9f61fdcc132556c275be3dd8c3cd97f` |
| `BoringSSL-fiat-LICENSE` | fiat-crypto, inside BoringSSL (`third_party/fiat`) | same repository and revision, `third_party/fiat/LICENSE` | `9eacbcb81be660840c714a560a9d65ba07913db98dd4baf969f78dd499fdd60f` |

`Scripts/make-notices.sh` fails when swift-crypto's `hash.txt` names another BoringSSL
revision: fetch the two files again from that revision and update this table and the script.
