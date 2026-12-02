---
status: accepted
---

# Settings is a tab, and Hosts open from a row at its top

Settings is always a tab and a sidebar item. Hosts is no tab: a Hosts row opens
it from the top of Settings.

ADR 0065 moved Settings under the Hosts tab when both GitHub and Usage were on,
so the tab bar stayed at five. That made one screen's place depend on two
switches, and it left the sidebar's footer buttons as the only way to Hosts or
Settings on an iPad. With the keyboard up, neither the tab bar nor a list's
footer is in reach. This decision supersedes the Settings-under-Hosts part of
ADR 0065.

## Decision

- **One list of tabs.** `ConsoleTabVisibility` names which tabs are on
  offer and `ConsoleTab.shown(_:)` derives the order. The tab bar, the iPad
  sidebar's menu and the compact list's tab menu all read it, so a tab added to
  `ConsoleTab` and to `isShown` appears in each with no further edit.
- **Settings is top level.** It stays in the tab bar whatever GitHub and Usage
  are set to. Its first row is Hosts, with the Host updates badge that Hosts
  carried. On iPad, where Settings is a sheet, the sidebar menu's Settings item
  opens that sheet.
- **Hosts opens as a sheet over Settings.** The list is the screen iPad already
  presented as a sheet, so the tab bar item, the sidebar footer buttons and the
  Host detail's return-to-origin button go with the tab. A request for Hosts, a
  Host's issue or a remembered Hosts selection selects Settings and opens the
  sheet (`ConsoleTab.destination(of:visibility:fallback:)`).
- **Saved selections.** Only a list is ever the list the Console reopens on.
  `ConsoleTab.restored(from:)` skips a saved name that is not a list and, when
  the newest saved name is Hosts, opens Settings with Hosts open.
- **Reachable with the keyboard up.** The navigation bar of the Agents,
  Terminals, GitHub, Usage and Swarms screens carries a menu of every tab on a
  compact width, and the Agent, Chat, shell and missing-Agent headers carry it
  while a keyboard is up. The Console puts the tabs in the environment
  (`\.consoleTabs`), so each screen draws the same menu from the one list.
  Where a keyboard moves the tabs to the top, Settings carries it too.

## Consequences

- Hosts is one step deeper than a tab was, and a modal over Settings rather
  than a page pushed in it. On an iPad, where Settings is a sheet too, the
  row closes Settings and opens Hosts, and closing Hosts shows Settings again.
  Pushing the list in Settings' own stack needs its `path` lifted out of
  `HostListView`, and was left for a change that can be built and run.
