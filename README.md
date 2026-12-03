# Tether

[![CI](https://github.com/viktor-svirsky/tether/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/viktor-svirsky/tether/actions/workflows/ci.yml)
[![Coverage](https://codecov.io/gh/viktor-svirsky/tether/graph/badge.svg)](https://codecov.io/gh/viktor-svirsky/tether)
[![CodeRabbit reviews](https://img.shields.io/coderabbit/prs/github/viktor-svirsky/tether?label=CodeRabbit%20reviews)](https://coderabbit.ai)
[![Latest release](https://img.shields.io/github/v/release/viktor-svirsky/tether)](https://github.com/viktor-svirsky/tether/releases/latest)
[![Downloads](https://img.shields.io/github/downloads/viktor-svirsky/tether/Tether.ipa?displayAssetName=false&label=IPA%20downloads)](https://github.com/viktor-svirsky/tether/releases)
[![Add to SideStore or AltStore](https://img.shields.io/badge/SideStore%20%7C%20AltStore-add%20source-0069b8)](https://viktor-svirsky.github.io/tether/add/)
![iOS 26+](https://img.shields.io/badge/iOS-26%2B-blue)
[![License: MIT](https://img.shields.io/github/license/viktor-svirsky/tether)](LICENSE)
[![OpenSSF Scorecard](https://api.scorecard.dev/projects/github.com/viktor-svirsky/tether/badge)](https://scorecard.dev/viewer/?uri=github.com/viktor-svirsky/tether)
[![Website](https://img.shields.io/badge/website-viktor--svirsky.github.io%2Ftether-0069b8)](https://viktor-svirsky.github.io/tether/)
[![Discord](https://img.shields.io/badge/Discord-join%20the%20chat-5865F2?logo=discord&logoColor=white)](https://discord.gg/c9DVf9bjSE)

<img src="Sources/Assets.xcassets/AppIcon.appiconset/icon-1024.png" width="96" alt="Tether icon">

**Use your iPhone's data on any device, as the iPhone's own traffic instead of hotspot traffic.**

Lots of plans give the iPhone plenty of data, then cap, slow down or block Personal Hotspot. Tether makes every connection again on the iPhone itself, so your laptop's traffic counts as the phone's own. Windows, Mac, Linux, Android, iPad or a travel router: if it runs WireGuard, it works. A TV or a console with a proxy setting can use Tether's proxy instead, for its browser and most apps. It speaks HTTP and SOCKS5 on one port. Games, calls and apps that skip the proxy still count as hotspot data.

![How Tether works: a laptop runs out of hotspot data, then connects to Tether over WireGuard and its traffic counts as the iPhone's own.](docs/tether.gif)

<img src="docs/sharing.png" width="260" alt="Tether sharing with an iPad and a Windows PC"> <img src="docs/add-device.png" width="260" alt="Tether's Add a device sheet with a QR code"> <img src="docs/notifications.png" width="260" alt="Tether's Settings sheet: when to stop sharing, the data count reset day and the VPN rule">

## How it works

```
laptop, tablet, phone  ──hotspot──▶  Tether on iPhone  ──cellular──▶  internet
or router (WireGuard)
```

Your device still joins the hotspot, but its WireGuard client hands the traffic to Tether, and Tether sends it out from the iPhone. Calls, games, streaming and SSH all work. There's no account and nothing in the cloud.

<a name="install-tether-on-your-iphone"></a>

## Install

You need an iPhone with iOS 26 or later. Tether isn't in the App Store, so you install it with SideStore or AltStore. A free Apple ID works.

1. Set up [SideStore](https://docs.sidestore.io) or [AltStore](https://faq.altstore.io). It needs a computer once.
2. Turn on Settings > Privacy & Security > Developer Mode.
3. On the iPhone, open [the add page](https://viktor-svirsky.github.io/tether/add/) and tap Add to SideStore or Add to AltStore (Feather works there too), or add this source by hand:
   ```
   https://github.com/viktor-svirsky/tether/releases/latest/download/source.json
   ```
4. Install Tether from Browse.

With a free Apple ID, apps stop opening after 7 days unless SideStore or AltStore refreshes them. Tether warns you 3 days before. Close Tether before you update it in SideStore, or the install can hang.

Other ways to install (Feather, a paid certificate, building it on a Mac) are in the [guide](docs/GUIDE.md#install).

## Connect a device

1. Turn on Personal Hotspot, open Tether and tap **Add a device**.
2. On the other device, install the free WireGuard app and join the hotspot.
3. Give it the config. An iPad or phone scans the QR code. A laptop opens the address Add a device shows, usually `http://172.20.10.1`, and downloads the file.
4. Turn the tunnel on. The device shows up in Tether as Connected.

The code works while Add a device is open and for 10 minutes after. No WireGuard app on the device, but a proxy setting? Pick No, use the proxy in Add a device, and set the server and port it shows as the device's proxy. Travel routers, IPv6-only carriers and per-device settings are in the [guide](docs/GUIDE.md#connect-a-device).

A game console, TV or streaming stick can't run WireGuard. A travel router with WireGuard covers it, and every device behind the router. A Windows laptop can too: turn its tunnel on, then share it in Network Connections (the WireGuard tunnel's adapter > Properties > Sharing, tick Allow other network users to connect) with the console's Ethernet port, or with Mobile hotspot while it's on. If the console gets no internet, edit the tunnel in WireGuard and untick Block untunneled traffic. The console's traffic goes through the laptop, so the laptop has to stay on.

## Good to know

- **Keep Tether running.** It plays silent audio so iOS doesn't suspend it. After 10 minutes with no device on the hotspot it stops to save battery, so open it again (or run the Start Tether shortcut) before you turn the hotspot back on. Settings > When to stop can also stop it while no device is connected, or at low battery.
- **A device can't connect?** Check that Tether is allowed in Settings > Privacy & Security > Local Network. More fixes are in the [guide](docs/GUIDE.md#troubleshooting).
- **Your carrier can still notice.** Tether hides where traffic comes from, not what it is. A VPN on the iPhone that carries all its traffic hides what it is too, but not that you use a VPN or how much data. See the [guide](docs/GUIDE.md#good-to-know). Check your contract. Using Tether is your call and your risk.
- **Questions** go in the [Discord](https://discord.gg/c9DVf9bjSE) or in [Discussions](https://github.com/viktor-svirsky/tether/discussions). Bugs go in a [bug report](https://github.com/viktor-svirsky/tether/issues/new?template=bug.yml), with the log from Settings > Share the log.

The [guide](docs/GUIDE.md) has everything else: DNS, data limits, notifications, Shortcuts and how Tether works inside.

## For developers

Run `swift test` (after `scripts/build-wireguard.sh` or `xcodegen generate`, since the tests link the WireGuard server) and `go -C WireGuard test ./...`. Both run on a Mac, no device needed. The file map is at the top of `Sources/Model.swift`, [TESTING.md](TESTING.md) covers the UI tests, and [RELEASING.md](RELEASING.md) covers releases.

## License

MIT, see [LICENSE](LICENSE). The WireGuard server is built from wireguard-go, gVisor and other open source code. Each release has their licenses in `LICENSES.txt`, see the [guide](docs/GUIDE.md#license).
