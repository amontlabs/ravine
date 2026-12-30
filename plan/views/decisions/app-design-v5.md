# App design across macOS, Linux and the browser

Replaces `mac-app-design-v4`.

## Visual parity and single approved deviation

Every screen, lens, dock, overlay, token, epistemic rail and optical baseline from `mac-app-design-v4` carries forward verbatim into `ui/` (verified against the 36 Blood visual baselines salvaged in Stage S1 plus new responsive, high-contrast and reduced-motion states).

The single intentional visual deviation is `08-secrets-dock`: same 360pt dock geometry, with the plaintext value input replaced by a "Type the value…" action that opens the native OS secret sheet (`confirm.sock`) on desktop or the separate Seal origin (`ui/seal/`, `seal.sock`) on the web.

## macOS ProMotion, JIT and fail-closed egress risk (R5)

- **120 Hz ProMotion:** requested when supported; if the preference is absent, the 60 Hz frame budget applies and the app still opens.
- **No `allow-jit`:** `com.apple.security.cs.allow-jit` is forbidden on the `Ravine` binary (`signing-common.sh`).
- **Owner-accepted OS-update risk:** macOS WebView egress hardening relies on private WebKit selectors and fails closed if any readback fails. A macOS update renaming a control stops `Ravine.app` from opening its WebView until a patched build ships; the native error screen names the macOS version and missing control, and the `ravine` CLI keeps working.
