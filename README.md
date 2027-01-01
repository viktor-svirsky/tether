<p align="center">
  <img src="Sources/Assets.xcassets/AppIcon.appiconset/icon-1024.png" width="120" alt="Tether icon">
</p>

<h1 align="center">Tether</h1>

<p align="center"><b>Use your iPhone's data on any device, as the iPhone's own traffic instead of hotspot traffic.</b></p>

<p align="center">
  <a href="https://github.com/viktor-svirsky/tether/releases/latest"><img src="https://img.shields.io/github/v/release/viktor-svirsky/tether?label=Latest%20release" alt="Latest release"></a>
  <a href="https://github.com/viktor-svirsky/tether/releases"><img src="https://img.shields.io/github/downloads/viktor-svirsky/tether/Tether.ipa?displayAssetName=false&label=IPA%20downloads" alt="Downloads"></a>
  <img src="https://img.shields.io/badge/iOS-26%2B-blue" alt="iOS 26+">
  <a href="LICENSE"><img src="https://img.shields.io/github/license/viktor-svirsky/tether" alt="License: MIT"></a>
  <a href="https://github.com/viktor-svirsky/tether/stargazers"><img src="https://img.shields.io/github/stars/viktor-svirsky/tether?style=social" alt="GitHub stars"></a>
</p>

<p align="center">
  <a href="#install"><b>Install</b></a> · <a href="#how-it-works"><b>How it works</b></a> · <a href="#faq"><b>FAQ</b></a> · <a href="docs/GUIDE.md"><b>Guide</b></a> · <a href="https://viktor-svirsky.github.io/tether/"><b>Website</b></a> · <a href="https://discord.gg/c9DVf9bjSE"><b>Discord</b></a>
</p>

Lots of plans give the iPhone plenty of data, then cap, slow down or block Personal Hotspot. Tether makes every connection again on the iPhone itself, so your laptop's traffic counts as the phone's own. Windows, Mac, Linux, Android, iPad or a travel router: if it runs WireGuard, it works. A TV or a console with a proxy setting can use Tether's proxy instead, for its browser and most apps. It speaks HTTP and SOCKS5 on one port. Games, calls and apps that skip the proxy still count as hotspot data.

![How Tether works: a laptop runs out of hotspot data, then connects to Tether over WireGuard and its traffic counts as the iPhone's own. Devices on a Wi-Fi the iPhone joined connect the same way, with the same Endpoint.](docs/tether.gif)

| <img src="docs/sharing.png" width="240" alt="Tether sharing with an iPad and a Windows PC"> | <img src="docs/add-device.png" width="240" alt="Tether's Add a device sheet with a QR code"> | <img src="docs/settings.png" width="240" alt="Tether's Settings sheet: when to stop sharing, the data count reset day and the VPN rule"> |
| :---: | :---: | :---: |
| **Sharing with an iPad and a PC** | **Add a device, with its QR code** | **Settings** |

## Features

| **Phone traffic, not hotspot traffic**<br>Your device's WireGuard client hands its traffic to Tether, and Tether makes each connection again from the iPhone. Calls, games, streaming and SSH all work. | **Any WireGuard device**<br>Windows, Mac, Linux, Android, iPad, iPhone or a travel router. A router joins as one device, and every device behind it shares through it. |
| :--- | :--- |
| **A proxy for the rest**<br>A TV, a console or a work laptop that can't install WireGuard can use Tether's HTTP proxy for its browser and most apps. | **One key per device**<br>Remove a device and only that one is locked out. Pause it for 30 minutes, an hour, until tomorrow or until you resume it, or have it pause itself on a schedule. |
| **Data per device, with limits**<br>See what each device used each day, this month and last month, and export it as a CSV file. Set a monthly limit for a device, or one for everything together: Tether tells you at 90%, and at the limit pauses the device, or lets nothing through. The month can start on your plan's billing day. | **Widgets, Live Activity and Control Center**<br>See sharing and connected devices on the Home Screen, the Lock Screen and in the Dynamic Island, and start or stop Tether from a widget or Control Center. |
| **Shortcuts and Siri**<br>Six actions: Start and Stop Tether, Is Tether Sharing?, List, Pause and Resume a device. One "Hotspot" shortcut can turn on the hotspot and Tether together. | **Your VPN covers your devices**<br>If the iPhone runs a VPN, shared traffic goes through it too. Only share through a VPN keeps your devices out while the VPN is down. |

## How it works

```
laptop, tablet, phone  ──hotspot──▶  Tether on iPhone  ──cellular──▶  internet
or router (WireGuard)
```

Your device still joins the hotspot, but its WireGuard client hands the traffic to Tether, and Tether sends it out from the iPhone. Calls, games, streaming and SSH all work. There's no account, and nothing goes to the cloud but the anonymous stats a release build sends (see Privacy).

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
3. Give it the config. An iPad or iPhone scans the QR code. An Android phone or tablet has its own code, under Android. A laptop opens the address Add a device shows, usually `http://172.20.10.1`, and downloads the file.
4. Turn the tunnel on. The device shows up in Tether as Connected.

The code works while Add a device is open and for 10 minutes after. No WireGuard app on the device, but a proxy setting? Pick No, use the proxy in Add a device, and set the server and port it shows as the device's proxy. Travel routers, IPv6-only carriers and per-device settings are in the [guide](docs/GUIDE.md#connect-a-device).

A game console, TV or streaming stick can't run WireGuard. A travel router with WireGuard covers it, and every device behind the router. A Windows laptop can too: turn its tunnel on, then share it in Network Connections (the WireGuard tunnel's adapter > Properties > Sharing, tick Allow other network users to connect) with the console's Ethernet port, or with Mobile hotspot while it's on. If the console gets no internet, edit the tunnel in WireGuard and untick Block untunneled traffic. The console's traffic goes through the laptop, so the laptop has to stay on.

## Share over Wi-Fi

No hotspot needed: Tether can also share on a Wi-Fi network the iPhone has joined, like a travel router with no internet of its own.

1. Connect the iPhone to that Wi-Fi, with Personal Hotspot off, open Tether and tap **Share over Wi-Fi**. It asks first, every time.
2. Join the same Wi-Fi on the other device, and add it as usual. Install WireGuard first, since this Wi-Fi may have no internet. A computer gets the config as a file, there's no web page here.
3. A device added on the hotspot needs its WireGuard Endpoint changed once, to the iPhone's name, like `tether-2a9a.local:51820`, which then does for the hotspot too. A device that can't look `.local` names up takes the iPhone's address on that Wi-Fi instead. Its screen in Tether shows both. On an iPad or iPhone with On-Demand set to the hotspot's name only, add this Wi-Fi's name to it.

Your devices use the iPhone's cellular data. If the Wi-Fi has its own internet, they use that instead, unless you turn on **Use cellular data**. There's no proxy, and your devices can't reach anything else on that Wi-Fi. Sharing stops when the iPhone leaves the network or its address changes. Some public Wi-Fi keeps devices apart: use the hotspot there.

Other people on that Wi-Fi can see the iPhone, though only devices with your WireGuard codes get through, so share on a network you trust. With Only share through a VPN, it's best-effort here: if the VPN drops, your devices' traffic may go out unprotected. More in the [guide](docs/GUIDE.md#share-over-wi-fi).

Working? A ⭐ on GitHub helps other people with capped hotspots find Tether.

## Does it work with my carrier?

These are the plans people have confirmed in the open. If yours isn't here, nobody has told us yet.

| Carrier | Devices connect and load pages | Hotspot counter |
| --- | --- | --- |
| T-Mobile (US) | [Yes](https://github.com/viktor-svirsky/tether/issues/58#issuecomment-6566557990) | Nobody has said |
| US Mobile, on T-Mobile's network | Yes, [two](https://github.com/viktor-svirsky/tether/issues/36#issuecomment-6549394986) [people](https://github.com/viktor-svirsky/tether/issues/65#issuecomment-6904958200) | [0.2 GB after moving over 1 GB](https://github.com/viktor-svirsky/tether/issues/36#issuecomment-6549394986) |

The counter is one person's, after one day, and it can lag. To check yours, look at your plan's hotspot counter, move a few hundred MB through Tether, and look again the next day. Then tell us the carrier, the plan and what the counter said, in [Discussions](https://github.com/viktor-svirsky/tether/discussions) or on [Discord](https://discord.gg/c9DVf9bjSE).

## How Tether compares

| | Phone | Works with | What goes through |
| --- | --- | --- | --- |
| **Tether** | iPhone | Anything with WireGuard: Windows, Mac, Linux, Android, iPad, travel routers. A proxy for the rest | Everything over WireGuard. Web and most apps over the proxy |
| [Nothering](https://github.com/devxoul/nothering) | iPhone | A Mac, with its own app there | TCP, UDP and DNS. Also over a USB cable |
| [Hoply](https://github.com/darrenarauz21/HoplyProxy) | iPhone or Android | Windows, Mac and Linux, with its own app there or the proxy set by hand. From Android, another Android too | TCP only. Also over a USB cable |
| [PdaNet+](https://pdanet.co/) | Android | Computers and tablets | See its site |
| Changing the TTL on a travel router | Any | What's behind the router | Everything, but it still uses the phone's hotspot connection, and [people disagree](https://forum.gl-inet.com/t/ttl-mangeling-basically-dead/64088) on whether carriers still fall for it |

Checked on January 1, 2027, from each project's own pages.

## Good to know

- **Keep Tether running.** It plays silent audio so iOS doesn't suspend it. After 10 minutes with no device on the hotspot it stops to save battery, so open it again (or run the Start Tether shortcut) before you turn the hotspot back on. Settings > When to stop can also stop it while no device is connected, or at low battery.
- **A device can't connect?** Check that Tether is allowed in Settings > Privacy & Security > Local Network. On the device, `http://172.20.10.1` has **Check the connection**, which shows which step fails. More fixes are in the [guide](docs/GUIDE.md#troubleshooting).
- **Your carrier can still notice.** Tether hides where traffic comes from, not what it is. A VPN on the iPhone that carries all its traffic hides what it is too, but not that you use a VPN or how much data. See the [guide](docs/GUIDE.md#good-to-know). Check your contract. Using Tether is your call and your risk.
- **Questions** go in the [Discord](https://discord.gg/c9DVf9bjSE) or in [Discussions](https://github.com/viktor-svirsky/tether/discussions). Bugs go in a [bug report](https://github.com/viktor-svirsky/tether/issues/new?template=bug.yml), with the log from Settings > Share the log.

The [guide](docs/GUIDE.md) has everything else: DNS, data limits, notifications, Shortcuts and how Tether works inside.

## FAQ

**Is it free?**
Yes. Free and open source under the MIT license.

**Does each device need an app?**
A device needs a WireGuard client, which is free for almost everything. A device that can't install one can use the proxy, for its browser and most apps.

**Does it need a jailbreak or a VPN entitlement?**
No. Tether is a normal app with a WireGuard server inside it, and it never changes the iPhone's VPN settings.

**Why does it play silent audio?**
That keeps iOS from suspending it while you share. It mixes with your music, and it stops after 10 minutes with no device on the hotspot.

**Why isn't it in the App Store?**
Apple doesn't allow the silent audio trick, so you install it with SideStore or AltStore.

## Privacy

- Tether listens on the hotspot. It listens on another Wi-Fi network only while you [share over it](#share-over-wi-fi), and only for WireGuard there. WireGuard only lets in devices you added. The proxy has no password, so while it's on, any device on the hotspot can use it.
- There's no account and no tracking. Release builds connect to Tether's stats server on Supabase about once a day and send anonymous stats, to make it more stable: crashes and how often iOS stopped it; a summary of each sharing session, with counts and ranges such as how long it ran, how much data it carried in all and how many connections failed; and, for each day Tether runs, even without sharing, one row with how many devices are set up and how near the build is to expiring. Each has the app's version, the iOS major version, the iPhone's model family and the day. Never what your traffic holds or where it goes, what any one device used, your devices' names, your addresses or anything that ties a row to your iPhone. They're on until you turn off Settings > Share anonymous stats, and What's sent under it shows what's waiting. A build you make yourself records and sends none. The server's code is in [server/](server/README.md).
- Otherwise Tether itself talks only to the DNS server you pick (Cloudflare's 1.1.1.1 unless you change it). The one exception is when a device runs [Check the connection](docs/GUIDE.md#check-the-connection): Tether then connects to Cloudflare's 1.1.1.1 (or 1.0.0.1) and looks up `www.cloudflare.com`, and the page on that device loads a test page from Cloudflare.
- The log you can share leaves out your keys and full addresses.

## For developers

[![CI](https://github.com/viktor-svirsky/tether/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/viktor-svirsky/tether/actions/workflows/ci.yml)
[![Coverage](https://codecov.io/gh/viktor-svirsky/tether/graph/badge.svg)](https://codecov.io/gh/viktor-svirsky/tether)
[![OpenSSF Scorecard](https://api.scorecard.dev/projects/github.com/viktor-svirsky/tether/badge)](https://scorecard.dev/viewer/?uri=github.com/viktor-svirsky/tether)

Run `swift test` (after `scripts/build-wireguard.sh` or `xcodegen generate`, since the tests link the WireGuard server) and `go -C WireGuard test ./...`. Both run on a Mac, no device needed. The file map is at the top of `Sources/Model.swift`, [TESTING.md](TESTING.md) covers the UI tests, and [RELEASING.md](RELEASING.md) covers releases.

## License

MIT, see [LICENSE](LICENSE). The WireGuard server is built from wireguard-go, gVisor and other open source code. Each release has their licenses in `LICENSES.txt`, see the [guide](docs/GUIDE.md#license).
