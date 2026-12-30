# Quitting the app

Replaces `quitting-the-mac-app`.

Keeps the exact idle-guarded quit behavior for desktop hosts on macOS and Linux, and specifies clean idle shutdown for `ravine web open` (30 s after the last tab closes) plus confirmed remote session sign-out (`approvals.web_signout`) for browser sessions.
