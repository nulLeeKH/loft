# LOFT

**Local & Offsite File Tether.** A macOS menubar utility for mounting a personal NAS seamlessly across local and offsite networks. At home it mounts the NAS over SMB; away from home it switches to WebDAV over HTTPS or FTP over TLS, so the same files stay one click away.

## Features

- **Several disks at once.** Each disk has its own status, Connect / Safely Disconnect, mode and **Edit Disk…** in the menu bar. **Manage Disks…**, **Accounts…** and **Settings…** open the matching settings tab.
- **Connect choices that stick.** Connect and Disconnect are remembered across relaunches. A disk's **Keep connected** switch lets you save it without mounting it yet.
- **SMB, WebDAV and FTP routes.** A disk can have any number of routes in any mix: SMB, WebDAV (HTTPS or HTTP) and FTP (FTPS with explicit or implicit TLS, or plain FTP).
- **Event-driven, sequential route hopping.** Auto mode tries routes one at a time in your order, never in parallel, so a NAS that rate-limits logins is never flooded. It re-evaluates only when something happens: the network or local IP address changes (or the Mac wakes), the current connection drops, or you press Connect / Reconnect. While connected it probes only the routes ranked above the current one, and while a disk is busy with transfers or unsent changes it waits until the disk is idle before moving. There is no periodic polling. A disk can also be pinned to one route.
- **Test a route before saving.** The **Test** button on each route tries it in a private throwaway config, without touching the connected disk.
- **One shared Folder per disk.** Every route of a disk opens the same folder on the NAS, or the whole server when it is left empty.
- **Account pool.** Add an account once and use it on any disk or route. Passwords live only in the macOS keychain, and each disk's rclone config is encrypted.
- **Adjustable timing.** The **General** tab sets Launch at Login, retry delays and how long to wait after a network change or wake.
- **In-app updates.** LOFT checks the latest GitHub release once a day, verifies the download's SHA-256 and the app's signature, and can notify only, download and ask, or install automatically once every disk is idle.
- **Safe by default.** LOFT never forces an unmount and never deletes the cache. A disk with open files or unsent changes stays connected until it is idle.

## Screenshots

<p align="center">
  <img src="assets/screenshots/menubar.png" width="640" alt="LOFT menu bar menu with two disks, each showing its status, Connect or Safely Disconnect, mode and Edit Disk">
</p>

<table>
  <tr>
    <td align="center" valign="top" width="33%">
      <img src="assets/screenshots/settings-disks.png" alt="Disks tab listing each disk with its status, routes, Connect or Disconnect, Edit and Delete"><br>
      <sub><b>Disks</b></sub>
    </td>
    <td align="center" valign="top" width="33%">
      <img src="assets/screenshots/settings-accounts.png" alt="Accounts tab listing saved accounts shared across disks"><br>
      <sub><b>Accounts</b></sub>
    </td>
    <td align="center" valign="top" width="33%">
      <img src="assets/screenshots/settings-general.png" alt="General tab with Launch at Login, retry delays, settle delays after a network change or wake, and update settings"><br>
      <sub><b>General</b></sub>
    </td>
  </tr>
</table>

## Install

Open `LOFT-0.1.4.dmg` and drag LOFT to Applications. The app is ad-hoc signed, not notarized, so Gatekeeper blocks the first launch. On macOS 15 or later, right-click → Open no longer gets past it: try to open LOFT once, then choose **Open Anyway** in System Settings › Privacy & Security. Alternatively, run `xattr -dr com.apple.quarantine /Applications/LOFT.app`.

## Development

Requires macOS 15 or later and Swift 6.

```sh
swift build
swift test
swift run LOFT     # menubar app
```

## Packaging

```sh
tools/package/fetch_rclone.sh  # vendor/rclone: official rclone v1.76.0, verified against SHA256SUMS
tools/package/build_app.sh     # dist/LOFT.app, ad-hoc signed for local use
tools/package/build_dmg.sh     # dist/LOFT-<version>.dmg
tools/package/build_update.sh  # dist/LOFT-<version>.tar.gz and dist/loft-update.json with its SHA-256
```

LOFT runs on its own: no macFUSE, no separate driver and no system extension. It mounts with `rclone nfsmount`, which serves the NAS on a loopback-only NFS server that the built-in macOS NFS client mounts. The official `rclone` binary is bundled unmodified in `Contents/Helpers/rclone`; drag LOFT.app to Applications and it is ready. See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

Built by [BURGESS1977™](https://studio.nulleekh.com)
