# Mac App Store

Everything needed to put KVM Console on the Mac App Store.

| File | What it is |
| --- | --- |
| [listing.md](listing.md) | Name, subtitle, description, keywords, categories, screenshot plan |
| [review-notes.md](review-notes.md) | Text for App Review Information > Notes |
| [privacy-labels.md](privacy-labels.md) | App Privacy answers, privacy manifest, export compliance |
| [../docs/privacy.md](../docs/privacy.md) | Privacy policy (needs a public URL) |
| [../docs/support.md](../docs/support.md) | Support page (needs a public URL) |
| [../KVMConsole/PrivacyInfo.xcprivacy](../KVMConsole/PrivacyInfo.xcprivacy) | Privacy manifest, bundled into the app |
| [../scripts/ci/appstore.sh](../scripts/ci/appstore.sh) | CI: archive, sign and upload for the App Store |
| [../scripts/appstore-screenshots.swift](../scripts/appstore-screenshots.swift) | Turns window captures into 2880×1800 store screenshots with captions |

## Sandbox review

The app already runs in the App Sandbox (every build since the entitlements were added), so the Mac App Store's main technical requirement is met. What each entitlement is for, and what was checked:

| Entitlement | Used for | Notes |
| --- | --- | --- |
| `app-sandbox` | Required by the Mac App Store | |
| `network.client` | PiKVM/NanoKVM HTTP, WebSocket and WebRTC, Tailscale API, Bonjour browsing | Bonjour also needs `NSBonjourServices` and `NSLocalNetworkUsageDescription`; both are in Info.plist. |
| `network.server` | WebRTC's UDP ports, and the MCP server's `NWListener` on 127.0.0.1 | The MCP listener is bound to loopback (`MCPHTTPServer.swift`). |
| `device.camera`, `device.audio-input` | Openterface video and audio (a UVC camera and USB microphone), camera and microphone passthrough to a PiKVM | Usage strings are in Info.plist. |
| `device.serial` | Openterface CH9329 keyboard/mouse controller (`/dev/cu.*`) | `OpenterfaceScanner` only reads the IORegistry to match ports to devices; that needs no USB entitlement, so `device.usb` is deliberately not requested. |
| `files.user-selected.read-only` | ISO and disk images chosen with the file importer | `DeviceSession.startUpload` calls `startAccessingSecurityScopedResource()`. |
| Keychain | Device passwords, Tailscale and MCP tokens | A sandboxed app reaches its own Keychain items with no extra entitlement. |

Other checks:

- **Custom CA (step-ca) trust:** `CertificatePinning.swift` uses `SecTrustEvaluateWithError`, which asks `trustd`. Roots set to Always Trust in Keychain Access work the same inside the sandbox.
- **No temporary-exception entitlements, no helper tools, no `Process` launches, no self-updater, no login item.** The Python file in KVMKit's resources is sent to a PiKVM and runs there, never on the Mac.
- **Storage:** devices are saved under Application Support, which the sandbox maps into the app's container.
- **Privacy manifest:** added (`PrivacyInfo.xcprivacy`, UserDefaults reason CA92.1). Required for uploads since May 2024.
- **Icon:** the asset catalog has the 1024×1024 image App Store Connect needs.

Things to expect when you test the App Store build:

- **Keychain prompt once.** An App Store build is signed by Apple, not with your Developer ID or development certificate. Keychain items saved by another build ask "KVM Console wants to use your confidential information" the first time each is read; choose **Always Allow**. Device settings carry over because all builds share the same container.
- **Local network prompt** appears again for a newly signed build on some macOS versions.

## Release paths

| Path | Signing | Where it goes |
| --- | --- | --- |
| Tag `v*` (CI, `build` job) | Developer ID + notarized | GitHub Release `.dmg`/`.zip` |
| Tag `v*` (CI, `app-store` job) | Apple Distribution (cloud signing) | Uploaded to App Store Connect, appears in TestFlight |
| Manual run of "Release build" | both | App Store `.pkg` kept as a workflow artifact; tick **Upload to App Store Connect** to upload it too |
| `scripts/release.sh --app-store` | your Xcode account | Uploaded to App Store Connect |

The `app-store` job is skipped (with a note in the run summary) until its secrets exist, so nothing changes for current releases. Every upload needs a build number higher than the last for that version; CI uses the workflow run number, the same one the Developer ID build of that run gets.

## Screenshots

1. Rename devices to demo names such as "Web Server" or "NAS".
2. For each shot, press `Shift-Command-4`, then `Space`, then click the KVM Console window. The seven shots and their captions are listed in [listing.md](listing.md). Skip any you can't take, and delete the matching line from [screenshot-captions.txt](screenshot-captions.txt) so the captions stay in order.
3. Name the captures `1.png`, `2.png` and so on. Then run this from the repo folder:
```shell
swift scripts/appstore-screenshots.swift --captions AppStore/screenshot-captions.txt ~/Desktop/shots/*.png
```
4. Drag the files from AppStore/screenshots/ into the Distribution tab, under Previews and Screenshots.
