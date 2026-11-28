# ZapApp

## iOS release rules

- Before every TestFlight / App Store upload, bump the version. App Store Connect rejects a build whose
  `MARKETING_VERSION` (CFBundleShortVersionString) is not higher than the last approved version
  (errors 90062 / 90186 "Invalid Pre-Release Train").
- Edit `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` (build number) for the main app target's
  Debug and Release configs in `ios/ZapApp/ZapApp.xcodeproj/project.pbxproj`.
  `Info.plist` reads them via `$(MARKETING_VERSION)` / `$(CURRENT_PROJECT_VERSION)`.
- Always increment the build number on every upload, even when the version is unchanged.
- Current: version 2.1, build 3.
