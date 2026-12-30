# Working on islo.

Bug reports and ideas are welcome in [Issues](https://github.com/OzdmrYsn/islo/issues), in Turkish or English. For a larger change, open an issue first so we can agree on the approach.

## Run from source

1. Open `islo.xcodeproj` in Xcode.
2. Select your own Team under the islo target's **Signing & Capabilities** settings.
3. Run the app and start a track in Music or Spotify.

islo. needs macOS 13 or later and runs on Apple Silicon and Intel.

## Where things are

| File | What it holds |
| --- | --- |
| `AppDelegate.swift`, `WindowController.swift` | The transparent panel, its position, Spaces and full screen |
| `DynamicNotchView.swift` | The notch's shape and animation, and every tab |
| `MediaManager.swift` | Music, Spotify and YouTube Music, playback and volume |
| `AgentFeatures.swift` | Claude Code and Codex sessions and their permission requests |
| `LiveFeatures.swift` | Calendar, battery, audio outputs, camera and microphone use, lyrics, weather, the global shortcut |
| `DashboardFeatures.swift` | Volume and brightness keys, clipboard, notifications, File Shelf, timer |
| `AppSettings.swift`, `SettingsView.swift` | Settings and their window |
| `OnboardingView.swift` | The first-run guide |
| `UpdateManager.swift` | Sparkle updates |

All of them are in `islo/`. The website is in `docs/`.

## Releases (maintainer)

islo. updates through Sparkle 2 with an EdDSA-signed appcast. The private key stays in the maintainer's Keychain and must never be committed.

1. Increase `CFBundleShortVersionString` and `CFBundleVersion`.
2. Run `scripts/create-release.sh`.
3. Upload `dist/islo-VERSION.zip` and `dist/islo.dmg` to a GitHub Release tagged `vVERSION`.
4. Commit and publish the regenerated `appcast.xml` once the ZIP is available.

### Code signing

`scripts/create-release.sh` signs the app and the Sparkle parts inside it through `scripts/sign-app.sh`, with the self-signed **islo Code Signing** certificate from the maintainer's login Keychain. Set `ISLO_SIGNING_IDENTITY` to use another one. Every release carries the same certificate, so macOS keeps permissions such as Accessibility across updates. If the certificate is missing, the release script stops. Running `sign-app.sh` on its own falls back to an ad-hoc signature with a warning, and permissions then reset with every build.

Keep a password-protected `.p12` backup of the certificate outside the repository. A release signed with a different one makes everybody grant their permissions again.

The certificate is not an Apple Developer ID, so macOS still shows its first-launch warning.
