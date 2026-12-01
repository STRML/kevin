<div align="center">

<img src="docs/brand/kevin-dog.svg" width="120" alt="Kevin, a cartoon dog in a red collar" />

# Kevin

**An iPhone and iPad console for the coding agents running on your own Mac.**

[![License: Apache 2.0](https://img.shields.io/badge/License-Apache_2.0-6F42C1?style=flat-square)](LICENSE)
[![Swift](https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white&style=flat-square)](https://www.swift.org)
[![iOS](https://img.shields.io/badge/iOS-18%2B-000000?logo=apple&logoColor=white&style=flat-square)](https://developer.apple.com/ios/)

</div>

---

Kevin is a modified fork of [Heeler](https://github.com/ZingerLittleBee/Heeler), an open-source iOS console for coding agents, released under the Apache License 2.0. Kevin is not affiliated with Heeler or its author, [Herdr](https://herdr.dev), or [cmux](https://cmux.com). See [NOTICE](NOTICE).

Agents keep running on your Mac. Kevin reaches the Mac over SSH, lists the agents, mirrors a terminal, shows structured chat, and sends a push when an agent is blocked, failed, or done. No Kevin server sits in the path: the app has no accounts, no analytics, and no default relay. See [PRIVACY.md](PRIVACY.md).

## How Kevin differs from Heeler

- **Identity:** the name Kevin, an original dog icon, and its own bundle IDs, app group, and `kevin://` URL scheme, so it installs beside Heeler.
- **Host Helper:** its directory is `kevin/host-helper` and its LaunchAgent is `com.samuelreed.kevin.host-helper`, so it runs beside the stock Heeler Helper on one Mac.
- **No default contact with the original developer's servers:** the push relay default and the hosted documentation links are removed. Pushes go from your Mac straight to APNs with your own key.
- **cmux backend:** in development. See the [design](docs/superpowers/specs/2026-12-01-cmux-backend-design.md).

Everything else is Heeler's work.

## Map

| Where | What |
| --- | --- |
| `Sources/Heeler` | The app. → [docs/agents/navigation.md](docs/agents/navigation.md) |
| `Sources/HeelerNotificationCore` | Shared with the extensions, including `AppIdentity`, the one place bundle-ID names derive from |
| `plugin/helper` | The Host Helper the app installs on a Mac |
| `docs/guides` | Setup and usage guides inherited from Heeler |
| `docs/guides/kevin-release.md` | Internal TestFlight release with `asc` |
| `docs/brand` | Source drawing of the icon |

## Installation

Kevin ships through TestFlight to internal testers. To build it yourself:

```sh
make help               # list tasks
make build-ci-app-only  # compile the app and its two extensions
make install            # Debug build onto a connected iPhone
```

Building needs Xcode 27 and [XcodeGen](https://github.com/yonaskolb/XcodeGen). To build with your own Apple account, change the team and bundle IDs in `project.yml` and the names in `AppIdentity`.

## License

Apache License 2.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE). The app lists bundled third-party software under Settings, About, Acknowledgements.
