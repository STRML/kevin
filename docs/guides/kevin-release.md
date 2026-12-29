# Release Kevin to internal TestFlight testers

This is the command list for one internal TestFlight build, using the `asc` CLI and `xcodebuild`. One-time setup steps 3 to 7 have been run, except adding a tester. Build 0.1.18 (43) was archived and exported with `xcodebuild` and uploaded with `asc builds upload`, each by hand. `make kevin-testflight` has not been run end to end. Setup steps 2 to 4 create resources in the Apple account, so run them yourself.

Heeler's tag-and-CI flow in [releasing.md](releasing.md) is not used here. `make testflight` and its siblings now stop and point to this page.

```
 once per account                     per build
┌─────────────────────────┐          ┌───────────────────────────────┐
│ 1 asc auth               │          │ 5 next build number            │
│ 2 bundle IDs + capabs    │   ───▶   │ 6 make archive → export        │
│ 3 app record             │          │ 7 make kevin-upload (asc)      │
│ 4 internal group+testers │          │ 8 check processing and testers │
└─────────────────────────┘          └───────────────────────────────┘
```

## Values

| Item | Value |
| --- | --- |
| Team | `<TEAM_ID>` |
| App bundle ID | `com.samuelreed.kevin` |
| Extension bundle IDs | `com.samuelreed.kevin.NotificationService`, `com.samuelreed.kevin.Widgets` |
| Watch bundle IDs | `com.samuelreed.kevin.watchkitapp`, `com.samuelreed.kevin.watchkitapp.widgets` |
| App group | `group.com.samuelreed.kevin.shared` |
| Watch app group | `group.com.samuelreed.kevin.watch.shared` |
| CI profile secrets (manual signing) | `PROFILE_APP_BASE64`, `PROFILE_NOTIFICATION_SERVICE_BASE64`, `PROFILE_WIDGETS_BASE64`, `PROFILE_WATCH_APP_BASE64`, `PROFILE_WATCH_WIDGETS_BASE64` |
| Home-screen name | Kevin |
| Record name | Kevin Console (app ID `<APP_ID>`). Plain "Kevin" was not used; the home-screen name stays Kevin. |
| Exported file | `build/export/Kevin.ipa` |

## Before you start

- Install `asc` (`brew install asc`) and Xcode 27.
- Create an App Store Connect API key with the **Admin** role in Users and Access, Integrations. A lower role cannot create distribution profiles through cloud signing. Save the `.p8` file outside the repository and run `chmod 600` on it.
- Add your Apple account in Xcode, Settings, Accounts. Without it, `xcodebuild` signing stops with "No Accounts".
- Optional: `asc telemetry disable`.
- Nothing else needs publishing first. `AppIdentity.repositorySlug` is nil and `AppIdentity.offersHerdrPlugin` is false, so no screen links to Heeler's repository and the app never installs the Herdr plugin. The Host Helper ships inside the app.

## One-time setup

1. Sign in to `asc`. The `--network` flag checks the key against Apple.

   ```sh
   asc auth login --name kevin --key-id KEY_ID --issuer-id ISSUER_ID --private-key /path/to/AuthKey_KEY_ID.p8 --network
   ```

2. Check the key before anything else.

   ```sh
   asc auth status --validate
   ```

3. Register the five bundle IDs (three iOS, two watchOS).

   ```sh
   asc bundle-ids create --identifier com.samuelreed.kevin --name "Kevin" --platform IOS
   asc bundle-ids create --identifier com.samuelreed.kevin.NotificationService --name "Kevin Notification Service" --platform IOS
   asc bundle-ids create --identifier com.samuelreed.kevin.Widgets --name "Kevin Widgets" --platform IOS
   asc bundle-ids create --identifier com.samuelreed.kevin.watchkitapp --name "Kevin Watch" --platform UNIVERSAL
   asc bundle-ids create --identifier com.samuelreed.kevin.watchkitapp.widgets --name "Kevin Watch Widgets" --platform UNIVERSAL
   ```

   Note: in the Apple Developer portal, register the two Watch bundle IDs with watchOS App ID support if `asc` requires adjusting their platform capabilities.

4. Enable push on the iOS app and app groups on all five. Use the ID each `create` printed for `BUNDLE_ID`.

   ```sh
   asc bundle-ids capabilities add --bundle APP_BUNDLE_ID --capability PUSH_NOTIFICATIONS --if-exists skip
   asc bundle-ids capabilities add --bundle APP_BUNDLE_ID --capability APP_GROUPS --if-exists skip
   asc bundle-ids capabilities add --bundle NOTIFICATION_SERVICE_BUNDLE_ID --capability APP_GROUPS --if-exists skip
   asc bundle-ids capabilities add --bundle WIDGETS_BUNDLE_ID --capability APP_GROUPS --if-exists skip
   asc bundle-ids capabilities add --bundle WATCH_APP_BUNDLE_ID --capability APP_GROUPS --if-exists skip
   asc bundle-ids capabilities add --bundle WATCH_WIDGETS_BUNDLE_ID --capability APP_GROUPS --if-exists skip
   ```

   `asc` has no command for the app group identifiers themselves. The first `make archive` with `-allowProvisioningUpdates` registers `group.com.samuelreed.kevin.shared` and `group.com.samuelreed.kevin.watch.shared`. If Xcode reports either missing, create it under Identifiers, App Groups in the developer portal and assign `group.com.samuelreed.kevin.shared` to the three iOS bundle IDs and `group.com.samuelreed.kevin.watch.shared` to the two Watch bundle IDs.

   For manual-signed CI releases (`.github/workflows/release.yml` and `scripts/release-signing.py`), store base64-encoded App Store provisioning profiles for the two Watch targets as `PROFILE_WATCH_APP_BASE64` and `PROFILE_WATCH_WIDGETS_BASE64` alongside the three iOS profile secrets. For Ad Hoc builds (`scripts/adhoc.py`), Watch profiles carry Apple Watch UDIDs and are validated separately from the iPhone/iPad `ProvisionedDevices` intersection.

5. Create the app record. The API cannot do this, so use the web session command or App Store Connect. The SKU is free text.

   ```sh
   asc web apps create --name "Kevin Console" --bundle-id com.samuelreed.kevin --sku KEVIN
   ```

6. Look up the numeric app ID and keep it as `ASC_APP_ID`.

   ```sh
   asc apps list --bundle-id com.samuelreed.kevin
   ```

7. Create the internal group. Internal testers must already be users on the team, so add them in Users and Access first, or with `asc users invite`.

   ```sh
   asc testflight groups create --app ASC_APP_ID --name "Internal Testers" --internal --access-all-builds
   asc testflight testers add --app ASC_APP_ID --email TESTER_EMAIL --group "Internal Testers"
   ```

## Each build

0. Check that `MARKETING_VERSION` in `project.yml` is strictly higher than the latest approved/released App Store version. Once Apple approves a version (for example `1.0.1` reaching `READY_FOR_DISTRIBUTION`), that pre-release train is closed permanently for **all** new uploads — including internal TestFlight builds. `asc builds next-build-number` does not warn you; Apple accepts the upload and later rejects it by email with `ITMS-90186` and `ITMS-90062`.

   ```sh
   make kevin-check-version-train ASC_APP_ID=ASC_APP_ID
   ```

   If the check fails, bump `MARKETING_VERSION` across all targets in `project.yml`, regenerate `Heeler.xcodeproj`, and commit before archiving.

1. Get the next build number for the open version.

   ```sh
   asc builds next-build-number --app ASC_APP_ID --version X.Y.Z --platform IOS
   ```

2. Archive, export and upload. `ASC_KEY_ID`, `ASC_ISSUER_ID` and `ASC_PRIVATE_KEY_PATH` (all three, a leading `~/` is expanded) let `xcodebuild` sign with the API key. Both `make kevin-testflight` and `make kevin-appstore` run `kevin-check-version-train` before archiving and re-check the exported IPA before uploading. `BUILD` is the number from step 1.

   - **Internal TestFlight** (`Release` configuration, keeps Background Location keepalive):

     ```sh
     export ASC_KEY_ID=KEY_ID ASC_ISSUER_ID=ISSUER_ID ASC_PRIVATE_KEY_PATH=/path/to/AuthKey_KEY_ID.p8
     make kevin-testflight BUILD=N ASC_APP_ID=ASC_APP_ID
     ```

   - **App Store submission build** (`AppStore` configuration, strips `CoreLocation` and `UIBackgroundModes=location`, verified by `scripts/verify-appstore-ipa.sh`):

     ```sh
     make kevin-appstore VERSION=X.Y.Z BUILD=N ASC_APP_ID=ASC_APP_ID
     ```

   The TestFlight target runs these steps, which you can also run one at a time:

   ```sh
   make kevin-check-version-train ASC_APP_ID=ASC_APP_ID
   make archive BUILD=N
   make kevin-export
   make kevin-upload ASC_APP_ID=ASC_APP_ID
   ```

   `make kevin-upload` verifies the IPA's `CFBundleShortVersionString` against closed trains, then runs `asc publish testflight --app ASC_APP_ID --ipa build/export/Kevin.ipa --group "Internal Testers" --wait`. Internal groups need no Beta App Review. To upload without adding a group, run `asc builds upload --app ASC_APP_ID --ipa build/export/Kevin.ipa --wait` instead.

3. Confirm Apple finished processing. A build can take 20 to 30 minutes to appear.

   ```sh
   asc builds list --app ASC_APP_ID --build-number N
   ```

## If something fails

| Symptom | Check |
| --- | --- |
| `No profiles for 'com.samuelreed.kevin' were found` | The API key is not Admin, or step 4 of the setup was skipped |
| `Error Downloading App Information` on upload | The app record does not exist yet |
| Build is valid but testers see nothing | The group has no access to all builds, or the tester is not a team user |
| `MISSING_EXPORT_COMPLIANCE` | `INFOPLIST_KEY_ITSAppUsesNonExemptEncryption` in `project.yml` must be `NO` |
| Upload hangs on `context deadline exceeded` | `asc system-status --service "App Store Connect"`, then retry once |
| `exportArchive Copy failed`; `IDEDistributionPipeline.log` says `rsync: on remote machine: --extended-attributes: unknown option` | Homebrew's rsync 3.5.2 is first on `PATH`. `make kevin-export` puts `/usr/bin` first. If you run `xcodebuild -exportArchive` yourself, prefix it with `PATH=/usr/bin:$PATH` |
| `ITMS-90186` / `ITMS-90062` (Invalid Pre-Release Train / `CFBundleShortVersionString` must be higher) | The `MARKETING_VERSION` train is already approved/released on App Store Connect. Run `make kevin-check-version-train ASC_APP_ID=...`, bump `MARKETING_VERSION` across all targets in `project.yml`, regenerate `Heeler.xcodeproj`, and archive with a fresh build number |
| `No Accounts` while signing | Add your Apple account in Xcode, Settings, Accounts |
| Too many certificates | Revoke old "Created via API" development certificates with `asc certificates revoke --id ID --confirm` |

## Push notifications in a TestFlight build

The app's entitlement says `aps-environment: development`, and export re-signs it as `production`. TestFlight builds get production device tokens. The Mac that sends the push needs an APNs key made in the developer portal (Keys, Apple Push Notifications service) and set up in the Host Helper. The key never goes in this repository.
