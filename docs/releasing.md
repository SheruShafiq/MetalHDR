# Making a release

1. Set the version in `native/screen/Info.plist` (and increase `CFBundleVersion`).
2. Add the version to `CHANGELOG.md` and write `docs/releases/v<version>.md`.
3. Run `native/screen/release.sh`. It builds, tests, signs and packages `dist/MetalHDR-<version>.dmg`.
4. On GitHub, create a release tagged `v<version>`, paste the release notes, and attach the `.dmg` and `.dmg.sha256`.

## Notarizing

Without notarization, everyone who downloads MetalHDR has to click **Open Anyway** in System Settings. Notarizing needs an Apple Developer Program membership.

1. Create a **Developer ID Application** certificate and install it in your keychain.
2. Store your notary credentials once. The command asks for them:

   ```bash
   xcrun notarytool store-credentials metalhdr
   ```

3. Release with both set:

   ```bash
   DEVELOPER_ID="Developer ID Application: Your Name (TEAMID)" NOTARY_PROFILE=metalhdr native/screen/release.sh
   ```

## Signing without a Developer ID

`native/signing.sh setup` creates a self-signed certificate on your Mac. macOS ties the Screen Recording permission to it, so make every release with the same certificate, or users have to allow MetalHDR again. Never publish the certificate's keychain. Switching to a Developer ID later also means allowing it once more.
