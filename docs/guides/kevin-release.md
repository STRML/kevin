# Release Kevin to internal TestFlight testers

This is the command list for one internal TestFlight build, using the `asc` CLI and `xcodebuild`. Nothing in it has been run. Steps 2 to 4 create resources in the Apple account, so run them yourself.

Heeler's tag-and-CI flow in [releasing.md](releasing.md) is not used here. `make testflight` and its siblings now stop and point to this page.

```
 once per account                     per build
┌─────────────────────────┐          ┌───────────────────────────────┐
│ 1 asc auth               │          │ 5 next build number            │
│ 2 bundle IDs + capabs    │   ───▶   │ 6 make archive → export        │
│ 3 app record (name Kevin)│          │ 7 make kevin-upload (asc)      │
│ 4 internal group+testers │          │ 8 check processing and testers │
└─────────────────────────┘          └───────────────────────────────┘
```

## Values

| Item | Value |
| --- | --- |
| Team | `HYBSCYDCMB` |
| App bundle ID | `com.samuelreed.kevin` |
| Extension bundle IDs | `com.samuelreed.kevin.NotificationService`, `com.samuelreed.kevin.Widgets` |
| App group | `group.com.samuelreed.kevin.shared` |
| Home-screen name | Kevin |
| Record name | Kevin. If App Store Connect says the name is taken, use a longer one such as "Kevin Console". The home-screen name stays Kevin. |
| Exported file | `build/export/Heeler.ipa` (the target and product keep Heeler's internal name) |

## Before you start

- Install `asc` (`brew install asc`) and Xcode 27.
- Create an App Store Connect API key with the **Admin** role in Users and Access, Integrations. A lower role cannot create distribution profiles through cloud signing. Save the `.p8` file outside the repository and run `chmod 600` on it.
- Optional: `asc telemetry disable`.
- Before you cut a build, set `AppIdentity.repositorySlug` to the fork's own GitHub repository and publish its plugin branch with `make plugin`. Until then the setup guide and the plugin install actions point at Heeler's repository, whose plugin branch carries Heeler's defaults.

## One-time setup

1. Sign in to `asc`. The `--network` flag checks the key against Apple.

   ```sh
   asc auth login --name kevin --key-id KEY_ID --issuer-id ISSUER_ID --private-key /path/to/AuthKey_KEY_ID.p8 --network
   ```

2. Check the key before anything else.

   ```sh
   asc auth status --validate
   ```

3. Register the three bundle IDs.

   ```sh
   asc bundle-ids create --identifier com.samuelreed.kevin --name "Kevin" --platform IOS
   asc bundle-ids create --identifier com.samuelreed.kevin.NotificationService --name "Kevin Notification Service" --platform IOS
   asc bundle-ids create --identifier com.samuelreed.kevin.Widgets --name "Kevin Widgets" --platform IOS
   ```

4. Enable push on the app and app groups on all three. Use the ID each `create` printed for `BUNDLE_ID`.

   ```sh
   asc bundle-ids capabilities add --bundle APP_BUNDLE_ID --capability PUSH_NOTIFICATIONS --if-exists skip
   asc bundle-ids capabilities add --bundle APP_BUNDLE_ID --capability APP_GROUPS --if-exists skip
   asc bundle-ids capabilities add --bundle NOTIFICATION_SERVICE_BUNDLE_ID --capability APP_GROUPS --if-exists skip
   asc bundle-ids capabilities add --bundle WIDGETS_BUNDLE_ID --capability APP_GROUPS --if-exists skip
   ```

   `asc` has no command for the app group identifier itself. The first `make archive` with `-allowProvisioningUpdates` registers `group.com.samuelreed.kevin.shared`. If Xcode reports it missing, create it under Identifiers, App Groups in the developer portal and assign it to the three bundle IDs there.

5. Create the app record. The API cannot do this, so use the web session command or App Store Connect. The SKU is free text.

   ```sh
   asc web apps create --name "Kevin" --bundle-id com.samuelreed.kevin --sku KEVIN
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

1. Get the next build number.

   ```sh
   asc builds next-build-number --app ASC_APP_ID --version 0.1.18 --platform IOS
   ```

2. Archive, export and upload. `ASC_KEY_ID`, `ASC_ISSUER_ID` and `ASC_PRIVATE_KEY_PATH` (all three, a leading `~/` is expanded) let `xcodebuild` sign with the API key. `make kevin-testflight` checks `ASC_APP_ID` first and then runs the three steps one after another. `BUILD` is the number from step 1.

   ```sh
   export ASC_KEY_ID=KEY_ID ASC_ISSUER_ID=ISSUER_ID ASC_PRIVATE_KEY_PATH=/path/to/AuthKey_KEY_ID.p8
   make kevin-testflight BUILD=N ASC_APP_ID=ASC_APP_ID
   ```

   The target runs these three, which you can also run one at a time:

   ```sh
   make archive BUILD=N
   make kevin-export
   make kevin-upload ASC_APP_ID=ASC_APP_ID
   ```

   `make kevin-upload` runs `asc publish testflight --app ASC_APP_ID --ipa build/export/Heeler.ipa --group "Internal Testers" --wait`. Internal groups need no Beta App Review.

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
| Too many certificates | Revoke old "Created via API" development certificates with `asc certificates revoke --id ID --confirm` |

## Push notifications in a TestFlight build

The app's entitlement says `aps-environment: development`, and export re-signs it as `production`. TestFlight builds get production device tokens. The Mac that sends the push needs an APNs key made in the developer portal (Keys, Apple Push Notifications service) and set up in the Host Helper. The key never goes in this repository.
