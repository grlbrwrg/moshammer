# 0003 — Signing, key gating, scrolling and workflow choices

Date: 2026-11-10

Decisions taken with the maintainer before M0:
- **Signing:** free, throwaway Apple ID for xtool (password login); 7-day re-install accepted until M10.
- **Device:** iPhone on iOS 27; deployment target iOS 26; SDK from Xcode 27.1.
- **Key gating:** app-level Face ID lock only (on open and after a background timeout). Keys are device-unlock protected in the Keychain; Secure Enclave keys stay non-exportable but carry no per-use biometric ACL.
- **Scrolling:** each profile is fixed to one mode (`wheel`, `keys` or `scrollback`); no automatic switching.
- **Repo and CI:** private GitHub repo `grlbrwrg/moshammer`; Linux job on every push; macOS job manual-trigger only.
- **Autonomy:** the supervisor runs to each 📱 gate, pushing to `main` with CI green.
- **Package layout:** one SwiftPM package; app sources guarded by `#if canImport(UIKit)`; `product:` set in `xtool.yml`.
