<p align="center">
  <img src="docs/assets/banner.svg" alt="VPN Keeper — your VPN, ready when you are" width="920">
</p>

<p align="center">
  <a href="https://github.com/adamauthor/vpn-keeper/actions/workflows/ci.yml"><img alt="CI" src="https://github.com/adamauthor/vpn-keeper/actions/workflows/ci.yml/badge.svg?branch=main&amp;event=push"></a>
  <img alt="macOS 13+" src="https://img.shields.io/badge/macOS-13%2B-182C38?logo=apple&logoColor=white">
  <img alt="Swift 6" src="https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white">
  <a href="LICENSE"><img alt="MIT license" src="https://img.shields.io/badge/license-MIT-14B8A6"></a>
</p>

<p align="center">
  A native menu bar companion for <strong>Cisco Secure Client / AnyConnect</strong>.<br>
  Control Cisco from Telegram, enter a fresh OTP, or opt into automatic TOTP reconnection.
</p>

<p align="center"><strong>English</strong> · <a href="docs/README.ru.md">Русский</a> · <a href="https://github.com/adamauthor/vpn-keeper/releases">Releases</a> · <a href="docs/SECURITY-ARCHITECTURE.md">How secrets are handled</a></p>

## What it does

| | |
|---|---|
| **Reconnects automatically** | Checks Cisco every 5 seconds; network failures get three additional attempts, after 30, 60, and 120 seconds. |
| **Starts at login** | Uses the native macOS login-item service, after you sign in and unlock your Keychain. |
| **Generates OTP locally** | Reads a TOTP setup QR or a Google Authenticator export using Apple Vision and CryptoKit. |
| **Keeps secrets in Keychain** | Stores the VPN password and one selected TOTP account on this Mac, without iCloud synchronization. |
| **Handles your login order** | OTP → password, password → OTP, password + OTP, or OTP only. |
| **Helps prevent layout mistakes** | Selects an enabled English keyboard layout when you focus the password field. |

Cisco establishes the VPN tunnel. VPN Keeper controls the installed, signature-checked Cisco CLI. It is an independent community project, not affiliated with Cisco or Google.

## Before you use it

> [!WARNING]
> **VPN Keeper stores your VPN password and your TOTP seed on the same Mac.**
> Two-factor authentication is meant to keep the second factor on a separate device. With both stored here, anyone who can use your unlocked Mac, or malware running under your account, can sign in to your VPN without your phone. In practice this turns two-factor sign-in into a single factor: access to this Mac.

**Check your organization's policy first.** Many companies prohibit exporting authenticator secrets or automating one-time codes, and may treat it as bypassing a security control. Use VPN Keeper only where your security team allows it. If you are unsure, ask them before you set it up.

To reduce the risk:

- Use a strong login password and turn on FileVault.
- Lock your Mac whenever you step away, and set it to lock automatically after a short idle time.
- Keep the authenticator app on your phone as well, so you can still sign in if this Mac is lost.
- If this Mac is lost or compromised, reset your VPN password and re-enroll your OTP device with your IT team right away.

VPN Keeper is provided as-is under the MIT license, without warranty. You are responsible for using it in line with your organization's rules.

## Get started

Requires **macOS 13+** and an installed Cisco Secure Client / AnyConnect with its VPN CLI. The application currently uses a Russian interface; this guide maps the main controls below.

1. [Download a release](https://github.com/adamauthor/vpn-keeper/releases), or [build from source](#build-from-source). Choose the archive for your Mac: `arm64` for Apple Silicon, `x86_64` for Intel.
2. Move **VPN Keeper.app** to **Applications** and open it.
3. Enter the VPN address, exact group name, username, and regular VPN password.
4. For optional automatic TOTP mode, [get a TOTP QR image](#get-a-totp-qr-image) and choose it with **«Выбрать QR…»**. For a Google Authenticator export, select the one account for your VPN.
5. Select the authentication order. The default is **Password = OTP; Second Password = regular password**.
6. Click **«Подключить»** to save and connect with a fresh manual OTP, or enable reconnection in QR/TOTP mode. In the Keychain prompt, choose **Always Allow** for VPN Keeper.
7. Enable **«Запускать VPN Keeper после входа в macOS»** for launch at login. Approve the login item in System Settings if macOS requests it.

Close the window and leave the shield in the menu bar. **«Выключить авто»** pauses reconnection while preserving the current tunnel; **«Отключить VPN»** pauses reconnection and disconnects Cisco.

Release builds use **ad-hoc code signing**. They are not Apple Developer ID signed or notarized. Keep macOS protections enabled; see [building and signing](docs/BUILDING.md) if your deployment requires Developer ID distribution.

## Telegram and manual OTP

Manual OTP is the default, including on upgrade; your saved profile, password and TOTP seed are retained. Save the VPN profile first. In settings, enable Telegram, enter your allowed numeric user ID and bot token, then click **«Сохранить Telegram»**. The token is stored in a separate local Keychain item. Start a private conversation with the bot using `/start`; the Mac uses outgoing long polling, without a public server.

The bot maintains one status message with **«Подключить»** / **«Отключить»** buttons. Only the configured user in a private chat can operate it. Cisco state is checked every five seconds while the Mac is awake, unlocked and online; the last successful check is displayed in UTC. An old timestamp means the state is stale. Cisco reports global tunnel state, so the status does not identify the connected server. Keep the status message; if you delete it, re-enter and save the bot token to create a replacement.

If the first status request times out, Keeper retains the creation attempt across restarts and does not automatically send another status. If the message arrived, press one of its buttons to recover its ID and resume updates. If no message arrived, re-enter and save the bot token to explicitly start a new attempt. Settings show when this recovery is needed. Explicit API rejections, such as a chat that has not been started yet, can be retried automatically.

In manual mode, send a current 6- or 8-digit Authenticator code directly to the private bot chat to start connecting. The **«Подключить»** button still requests a code; replies to that request are valid for two minutes. The bot removes its prompt after a code is sent, the request is cancelled, or the two minutes expire. The bot calls `deleteMessage` before validating the code, including malformed messages. If deletion fails, sign-in stops: delete the message yourself and send a new code. Telegram transports the code; deletion cannot guarantee removal from notifications or Telegram infrastructure. The code is never saved for reconnection. You can also enter a current code in the secure field on the Mac. Every new connection requires a new code.

Select **QR / TOTP** and save to opt into automatic reconnection. Switching modes preserves the saved seed; **«Удалить сохранённый TOTP-секрет…»** explicitly removes only that seed, retaining the profile and password. Storing the permanent seed and password on one Mac lets access to that Mac replace the phone factor. **«Отключить»** cancels pending sign-in, disconnects Cisco and disables automatic reconnection. Reconnection means a new sign-in after a drop; it does not extend the server's session lifetime.

## Get a TOTP QR image

The QR contains the secret that generates your codes. Read [Before you use it](#before-you-use-it) before you export it.

VPN Keeper needs the QR containing your **TOTP setup secret**, not a screenshot of the changing 6- or 8-digit code. It accepts standard `otpauth://totp/` QR codes and Google Authenticator `otpauth-migration://` export QR codes. A backup file, recovery code, push-approval QR, or sign-in QR is not interchangeable with these formats.

### Google Authenticator

1. On your phone, open Google Authenticator and its menu.
2. Choose **Transfer accounts → Export accounts**. Some versions call these **Transfer codes → Export codes**.
3. Unlock the phone when asked, select **only your VPN account**, and continue with **Next**.
4. Capture the displayed QR as an image using the steps below, then select it in VPN Keeper with **«Выбрать QR…»**.
5. In the import dialog, select the VPN account and confirm.

An export QR is supported directly; you do not need to recover the original enrollment QR. If the export has several pages, use the image containing your VPN account. Keep the account on your phone. [Google's transfer instructions](https://support.google.com/accounts/answer/1066447?hl=en).

### Other authenticator apps

Menu names vary by platform and version. These are ways to obtain the setup data; VPN Keeper does **not** import other apps' backup files directly.

| App | How to obtain a usable QR |
|---|---|
| **Ente Auth** | Long-press the VPN entry on mobile, or right-click it on desktop, and choose **QR**. Capture that QR. The separate **Share** action creates a temporary viewing link, which VPN Keeper cannot import. [Ente guide](https://ente.com/help/auth/features/#scan-qr). |
| **Aegis (Android)** | Select the VPN entry and use its QR transfer action. Alternatively, **Settings → Import & Export → Export for Google Authenticator** displays compatible export QR codes. For several pages, choose the one containing your VPN account. [Official project](https://github.com/beemdevelopment/Aegis). |
| **Microsoft Authenticator** | Obtain the original TOTP QR from the VPN/service's security settings, as described below. If Microsoft offers **I want to use a different authenticator app**, choose that option to request standard TOTP setup. A Microsoft Authenticator cloud backup or push-registration QR cannot be imported. [Microsoft setup guide](https://support.microsoft.com/en-us/authenticator/how-to-add-your-accounts-to-microsoft-authenticator). |
| **Authy** | Authy does not offer token export. Obtain a setup QR from the original service, or ask your VPN administrator about re-enrollment. [Authy export policy](https://help.twilio.com/articles/19753420684059-Export-or-Import-Tokens-in-the-Authy-app). |
| **2FAS Auth** | An entry's edit screen can reveal its secret key, but a screenshot of that text and a `.2fas` backup are not TOTP QR images. Use the original service's setup QR. [2FAS secret-key guide](https://2fas.com/support/2fa-knowledge/what-is-the-secret-key-and-where-is-it-in-the-2fas-app/). |
| **Bitwarden Authenticator** | **Settings → Export** produces JSON/CSV containing setup URIs, not QR images. Use the original setup QR. If you already have a complete `otpauth://totp/` URI, a trusted tool working entirely offline can encode it as a QR; VPN Keeper cannot import the text file itself. [Bitwarden export guide](https://bitwarden.com/help/authenticator-import-export/). |

### Obtain the original setup QR from a service

Sign in to the VPN's MFA portal or the account's security settings using your current method. Look for **Two-factor authentication / Authenticator app / Add authenticator**. If the service allows another authenticator, display its TOTP setup QR and import that image.

For a managed VPN, ask the administrator if no self-service option exists. Re-enrollment may replace the secret and invalidate the old phone entry: complete the provider's setup, update your phone and VPN Keeper, and verify access before removing the old method. Keep a working sign-in or recovery method available throughout. Do not disable 2FA just to obtain an export.

### Save the image and import it

- On the Mac, capture the setup QR with **Shift–Command–4**. For a phone export, take a screenshot where supported; if screen capture is blocked, photograph the displayed QR with another trusted device.
- Transfer the image privately to your Mac, for example with AirDrop or USB. Keep the complete square and its surrounding border sharp and unobstructed. PNG or JPEG is a convenient choice; HEIC, TIFF, and BMP are also accepted, up to **20 MB and 40 megapixels**.
- In VPN Keeper, click **«Выбрать QR…»**, choose one image, select the VPN account if prompted, and save. This imports the account; it does not activate or re-enroll 2FA at the provider.

**Treat the QR like a password: it contains a reusable secret.** Do not upload it to GitHub, chat, or online QR converters. After verifying the VPN connection, remove temporary image/export copies, including copies in Photos or cloud sync, and keep the working account in your authenticator.

## Does Keychain ask on every restart?

**No.** Choose **Always Allow** for this installed build. Ordinary app restarts reuse that authorization. Choosing **Allow Once** only permits a single access. A locally rebuilt or re-signed application may need authorization again, and a locked Keychain must still be unlocked. [Apple explains the access options](https://support.apple.com/guide/keychain-access/if-youre-asked-for-access-to-your-keychain-kyca1243/mac).

If authorization is needed after an update, open VPN Keeper and click **«Сохранить»**. Leave the password field empty to retain the saved password, and choose **Always Allow** in the system dialog. Background connection attempts do not display Keychain prompts.

Keep the application in a permanent location. If you move it, disable and re-enable its login item so macOS remembers the new path.

## Local by design

- No analytics, account registration, QR conversion service, or app backend.
- QR images are decoded on-device and are not copied into the application.
- Importing an export saves **only the account you select**.
- Credentials go to Cisco through **stdin**, never shell interpolation, command arguments, or temporary files.
- Cisco's code signature is checked before it can receive credentials.
- Raw Cisco output, passwords, seeds, and OTP values are not written to the app's diagnostic log.
- Authentication failures, certificate errors, and unknown prompts stop automatic retries.

Storing the password and TOTP on the same unlocked Mac places both factors on that device. See the [security model and boundaries](docs/SECURITY-ARCHITECTURE.md) before deployment.

## Compatibility and boundaries

| Supported | Requires manual handling |
|---|---|
| Cisco Secure Client and legacy AnyConnect CLI paths | SAML/SSO and browser-based sign-in |
| Group / Username / Password / Second Password prompts | Push approvals and hardware tokens |
| TOTP SHA1, SHA256, SHA512; 6 or 8 digits; 10–120 second setup-QR periods | HOTP counter-based tokens |
| Google Authenticator exports, versions 1 and 2 | Unsupported or custom authentication prompts |
| One chosen account from multi-account or split exports | Connecting before macOS login or FileVault unlock |
| Graceful release of Cisco GUI connection control when the tunnel is disconnected | Certificate trust decisions and unread mandatory banners |

Google Authenticator migration exports do not include a custom period; imported TOTP accounts use 30 seconds. Each export page is read separately; select the page containing the account you need.

Cisco reports **global tunnel state**. An existing connection to another VPN is treated as connected; VPN Keeper does not verify or switch its server. Disconnect affects the current Cisco tunnel. This application is **not a kill switch**.

## Build from source

Install Xcode Command Line Tools with Swift 6+ and a suitable macOS SDK, then:

```bash
git clone https://github.com/adamauthor/vpn-keeper.git
cd vpn-keeper
bash Scripts/test.sh
bash Scripts/build.sh
```

The app is created at `dist/VPN Keeper.app`. There are **no third-party runtime dependencies**. [Build, signing, and release details →](docs/BUILDING.md)

Tests use synthetic data and RFC test vectors. They do not connect to a real VPN or access your Keychain. Coverage includes all 18 RFC 6238 vectors, actual QR recognition, bounded export decoding, prompt order, split credential echoes, retries, and process cancellation.

## Local diagnostics

```bash
"/Applications/VPN Keeper.app/Contents/MacOS/VPNKeeper" --setup-status
"/Applications/VPN Keeper.app/Contents/MacOS/VPNKeeper" --runtime-status
```

The first command reports missing setup fields and automatic/login settings. The second reports a safe snapshot of app state and connection stages, without opening Keychain. Check `updatedAt`: snapshots stop updating when the app exits.

[All local commands and troubleshooting →](docs/TROUBLESHOOTING.md)

## Contribute

See [CONTRIBUTING.md](CONTRIBUTING.md), [open an issue](https://github.com/adamauthor/vpn-keeper/issues/new/choose), or send a focused pull request. **Never attach a real QR export, password, OTP seed, or unredacted diagnostic bundle.** Report security issues privately using [SECURITY.md](SECURITY.md).

[MIT licensed](LICENSE). Cisco, AnyConnect, and Google Authenticator names belong to their respective owners.
