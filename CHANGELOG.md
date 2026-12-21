# Changelog

Changes follow [Semantic Versioning](https://semver.org/).

## [1.4.1] - 2026-12-22

### Fixed
- System-wide UI freezes: a connected tunnel was checked with the Cisco CLI every 15 seconds. Every check starts a
  short-lived Cisco process that opens a WindowServer connection, and WindowServer froze the screen while discarding
  thousands of them. A connected tunnel is now checked every 2 minutes; a change of network interfaces, wake and
  unlock still trigger an immediate check, and connecting or disconnected states are still checked every 15 seconds.

## [1.4.0] - 2026-12-19

### Added
- Password change: when the gateway asks for a new password, VPN Keeper opens a window for it, passes it to Cisco and
  saves it to the Keychain only after the gateway accepts it. If the password is only about to expire, the change can
  be postponed.
- A refused login shows the gateway's own reason (also `serverReason` in `--runtime-status`, secrets and login
  removed), so an expired password is no longer reported as a generic login error.

## [1.3.0] - 2026-12-10

### Added
- In-app updates: VPN Keeper checks the latest GitHub release every 6 hours, downloads the archive for its
  architecture, verifies its Ed25519 signature and that the new app has the same code signer, then replaces itself
  and restarts when Cisco is idle. The Cisco tunnel stays up during the restart. Settings → Updates shows the status,
  a manual check and an option to turn automatic installation off.
- Right after an update VPN Keeper asks for Keychain access itself, while you are at the Mac, instead of failing at
  the next reconnect.

### Changed
- Releases are signed with the project's own long-lived "VPN Keeper Release" certificate instead of ad-hoc
  signatures, and every archive ships with a `.sig` update signature.

## [1.2.2] - 2026-11-30

### Fixed
- Cisco Secure Client 5.1.21 login works again: the new `Password/OTP` and `VPN Password` prompts (without a colon)
  are recognised instead of waiting until the timeout.
- When the gateway makes Cisco update itself ("Upgrade in progress", "software update pending"), VPN Keeper waits
  and retries every minute instead of failing.

### Added
- `--runtime-status` reports `stalledAt`: the last Cisco prompt a login stopped at (secrets and login removed).

## [1.2.1] - 2026-11-27

### Fixed
- The desktop widget can be dragged anywhere and remembers its corner on the monitor it was placed on.
- Connecting or disconnecting a monitor no longer leaves the widget stranded in the middle of another screen: it
  returns to its monitor, or to the main screen while that monitor is away, and always stays fully visible.

## [1.2.0] - 2026-11-24

### Added
- Work schedule (default 09:00–18:00, Mon–Fri, editable): inside the window the VPN is kept up without stopping;
  outside it VPN Keeper reconnects only after a manual connect, the desktop widget, or a `--connect` request, and then
  keeps the connection for a configurable number of hours.
- Desktop widget: connection status and a Connect / Disconnect button above the wallpaper, on every Space.
- `--connect [--hold-minutes N]` and `--disconnect` local commands (the app is started in the background if needed);
  `--runtime-status` now reports `connected`, `keepConnected`, `autoActive`, `inWindow`, `mode`, `schedule`, `holdUntil`.

### Changed
- With a schedule, **Disconnect** pauses automatic reconnection only until the end of the current working window; the next window starts it again by itself.

### Fixed
- Schedule changes apply immediately (no separate Apply button), and a pause after **Disconnect** moves to the new end
  of the working window, so the widget no longer keeps showing the old time.
- A network failure or a gateway-ended session ("Max time exceeded") no longer switches automatic reconnection off for
  good: retries continue with 30 / 60 / 120 / 300 second pauses until the tunnel is back. Only login failures stop
  retries, and a stale block from an older version is cleared on launch.
- Cisco service errors and a busy Cisco GUI are retried instead of blocking automation.
- A Cisco operation that hangs for more than three minutes is cancelled and the state is re-read.

## [1.1.3] - 2026-10-22

### Added
- Automatic selection of an enabled English keyboard layout when the password field receives focus.
- Repeat layout selection when returning to the app with the password field active.
- A visible hint if macOS cannot select an English input source.
- Public project documentation, MIT license, contribution templates, and macOS CI.

## [1.1.2] - 2026-10-22

### Fixed
- Treat Cisco GUI connection ownership as a distinct error rather than a network failure.
- Request a normal GUI quit and retry once when the tunnel is disconnected and the GUI blocks CLI connection control.
- Remove echoed credentials before parsing Cisco output, including split reads.
- Prevent background legacy Keychain access from waiting for an interactive authorization dialog.

### Added
- Safe local runtime status with connection stages and failure categories.

## [1.1.1] - 2026-10-22

### Added
- Google Authenticator migration payload version 2 support.
- Standard editing shortcuts and a local QR import command.

## [1.1.0] - 2026-10-22

### Added
- Local Google Authenticator export decoding and explicit account selection.

## [1.0.0] - 2026-10-22

### Added
- macOS menu bar application, Cisco CLI integration, and configurable authentication order.
- Local TOTP, Keychain storage, launch at login, and bounded reconnection attempts.
