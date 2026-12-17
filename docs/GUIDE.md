# Tether guide

The [README](../README.md) has the short version. This page has the details.

## Install

You need an iPhone with iOS 26 or later and a plan with Personal Hotspot. Tether isn't in the App Store, so you install it yourself: with a signing app like SideStore or AltStore (easiest), or by building it on a Mac.

### With SideStore or AltStore

SideStore and AltStore install apps on your iPhone signed with your own Apple ID. A free Apple ID is enough.

1. Install SideStore or AltStore with their own guide: [SideStore](https://docs.sidestore.io), [AltStore](https://faq.altstore.io). It needs a computer for the setup.
2. Turn on Developer Mode: Settings > Privacy & Security > Developer Mode. The iPhone restarts and asks you to confirm. Apps signed with your own Apple ID don't open without it.
3. Add Tether's source: on your iPhone, open [the add page](https://viktor-svirsky.github.io/tether/add/) and tap Add to SideStore or Add to AltStore. Or open Sources in SideStore or AltStore, tap + and paste this:

   ```
   https://github.com/viktor-svirsky/tether/releases/latest/download/source.json
   ```

4. Find Tether in Browse and install it. New releases show up there as updates, and an update keeps your devices.
5. Open Tether, then [connect a device](#connect-a-device).

A free Apple ID has limits: 3 sideloaded apps at a time (SideStore or AltStore counts as one), and each app has to be refreshed every 7 days. SideStore and AltStore do that refresh for you, see their docs for what they need. It also gets 10 App IDs per 7 days. Tether takes two, one for the app and one for its widgets, so an install can ask for one more than before, see [AltStore's App ID FAQ](https://faq.altstore.io/altstore-classic/app-ids). If your signer counts the widgets as one of the 3 apps and offers to leave app extensions out, Tether works without them, only with no widgets and no Live Activity.

You can also skip the source: download `Tether.ipa` from the [latest release](https://github.com/viktor-svirsky/tether/releases/latest) and open it in SideStore or AltStore.

Close Tether before you install an update in SideStore: swipe it away in the app switcher. While Tether runs in the background, the install can hang until Tether is closed.

### With Feather, a paid certificate, or another signer

Download `Tether.ipa` from the [latest release](https://github.com/viktor-svirsky/tether/releases/latest) and sign it the way you sign other apps. A paid Apple Developer account has no 3-app limit, and its builds last a year instead of 7 days.

### Check the download

Each [release](https://github.com/viktor-svirsky/tether/releases) has a `Tether.ipa` signed with no identity (an ad-hoc signature that only carries the widgets' app group, for your signer to keep), built by GitHub Actions from the release's commit. GitHub signs a record of that build, so with the [GitHub CLI](https://cli.github.com) this shows the file you downloaded is the one built here:

```sh
gh attestation verify Tether.ipa -R viktor-svirsky/tether --signer-workflow viktor-svirsky/tether/.github/workflows/release.yml
```

The release notes also list its SHA-256.

A signing app usually changes the bundle ID, so a Tether installed this way is a separate app from one you built with Xcode, with its own keys. Add your devices to it again.

### Build it yourself

You need a Mac with Xcode. A free Apple ID is enough.

1. Install [XcodeGen](https://github.com/yonaskolb/XcodeGen) and Go (`brew install xcodegen go`). `xcodegen generate` builds the WireGuard part with Go first, see `scripts/build-wireguard.sh`.
2. Open `project.yml` and set `DEVELOPMENT_TEAM` to your own team ID, and `APP_BUNDLE_ID` to something unique like `com.yourname.tether`. The widgets' app group follows it, as `group.com.yourname.tether`. You'll find your team ID in Xcode under Settings > Accounts.
3. Build and install:

   ```sh
   xcodegen generate
   xcodebuild build -project Tether.xcodeproj -scheme Tether \
     -destination "id=<your-iphone-udid>" -derivedDataPath .build-dd -allowProvisioningUpdates
   xcrun devicectl device install app --device <your-iphone-udid> \
     .build-dd/Build/Products/Debug-iphoneos/Tether.app
   ```

   `xcrun devicectl list devices` shows your iPhone's UDID.

   If Tether is already on the iPhone, build it with the same bundle ID, or a second Tether installs next to it with new keys and every device has to be added again. `xcrun devicectl device info apps --device <your-iphone-udid>` shows the installed one, and `APP_BUNDLE_ID=<that id>` at the end of the `xcodebuild` line uses it.
4. The first time, iOS won't open the app until you trust your developer certificate: Settings > General > VPN & Device Management > your Apple ID > Trust.
5. Open Tether. It waits for Personal Hotspot and starts by itself when the hotspot is on. You can leave it in the background.

## Connect a device

A device without the WireGuard app can use Tether's proxy instead, see [Without WireGuard: the proxy](#without-wireguard-the-proxy).

WireGuard works for an iPad, an iPhone, a Mac, a Windows or Linux laptop, an Android phone or a travel router. Everything goes through, calls and games too, and nothing changes on other Wi-Fi.

Tap Add a device on Tether's main screen. It asks whether you can install an app on the other device: Yes, install WireGuard shows four steps on a line that tick off by themselves: join the iPhone's hotspot on the device, install WireGuard on it, scan the code with WireGuard (or get the file into it), and turn it on in WireGuard. Pick Phone or tablet for a QR code, or Computer or router for the page's address and the file. The code works while Add a device is open and for 10 minutes after it closes or you leave Tether, so a photo of it or a file kept from earlier doesn't connect later. Add a device says so under the code and the file. Opening Add a device after that shows a new code. The first time a device connects with it, or downloads it from Tether's page, the device shows up in the Devices list by itself, as Device, Device 2 and so on, and the next device gets a new code. Once it connects, Add a device asks for its name, and Done saves it. Tether can't see the app, so step 2 ticks with step 3, and a scanned code only counts once its tunnel is on, so steps 2, 3 and 4 tick together then. Tap a device to see if it is connected, rename it, pause it, or remove it. Pause asks for how long: For 30 minutes, For 1 hour, Until tomorrow (6:00 the next morning) or Until I resume it. While it's paused, its tunnel stays on, nothing gets through, and its row says Paused, or Paused until the time it comes back. A pause for a set time ends by itself. A device paused until you resume it counts as not connected, so Stop sharing when idle can still stop Tether. One paused for a set time with its tunnel on counts as connected, since it comes back. Resume lets it back in at once, with nothing to set up again.

- **iPad or iPhone:** install the free [WireGuard](https://apps.apple.com/app/id1441195209) app, then + > Create from QR code and scan the code in Add a device. Edit the tunnel and turn On-Demand on for Wi-Fi, only for your iPhone's hotspot name, then join the hotspot. The tunnel turns itself on at the hotspot and off everywhere else.
- **Windows, Mac, Linux or Android:** join the hotspot, open Add a device in Tether on the iPhone, and open `http://172.20.10.1` in a browser. Type the `http://`, since some browsers try https first and fail. Download the config there and import it into WireGuard (Import Tunnel(s) from File on a Mac or Windows, `wg-quick up` on Linux). Each download gets a key of its own, so open the page on each device. The page hands out a config only while Tether is on screen and Add a device is open or closed less than 10 minutes ago, so Add a device keeps the screen on until the device connects. On a Mac, Share the file in Add a device with AirDrop works too, but like the code, the file only works for 10 minutes after Add a device closes. A download from the page is listed at once, so it keeps working. Add a device shows the page's address as a link, with a button that copies it.
- **Travel router** (a UniFi Travel Router, a GL.iNet): add a WireGuard client in the router's VPN settings from the shared file, connect the router to the iPhone by USB or the hotspot, and turn its VPN on. Some routers send their clients' traffic from the clients' own addresses instead of their tunnel address. Tether notices that by itself and lets the router's clients through, and its traffic covers every device behind it. On other networks, turn the router's VPN off.

  Two iPhone habits can cut a router off, both from iOS, not Tether. Turn off Auto-Join on the iPhone for the router's own Wi-Fi (Settings > Wi-Fi, the ⓘ next to it): when the iPhone joins it, the hotspot the router uses goes away. And iOS hides an idle hotspot from devices outside your iCloud, so after the hotspot drops, a router may not find it again: open Settings > Personal Hotspot on the iPhone for a minute while it reconnects.

On a carrier that gives the iPhone IPv6 only, T-Mobile in the US among them, a Mac, an iPhone or an iPad on the hotspot takes no IPv4, so it reaches Tether at the iPhone's IPv6 address instead, like `http://[2607:fb91::1]`. A Windows PC still takes IPv4 there, so Add a device shows `http://172.20.10.1` first and the IPv6 address under it, for a Mac or a computer that can't open the first one. The iPhone only gets its IPv6 address once a device is on the hotspot, so there the addresses show up after the device joins. The IPv6 address comes from the carrier for each cellular session, so it can change after a restart or airplane mode. Tether keeps using the same one while the iPhone has it, also after Tether is relaunched. So every config there finds the iPhone by its name on the hotspot, like `tether-2a9a.local`, instead of its address: the QR code, the file for a computer or router, and the page's download. Tether answers the name with whatever IPv6 address the iPhone has, so after a change you only turn the device's tunnel off and on again, and the code and the file show up before any device joins. A computer that takes IPv4 on the hotspot, like a Windows PC, gets `172.20.10.1` from the page instead, which never changes. The file and the page's download also carry the IPv6 address, as a comment, `# Where .local names don't work: Endpoint = ...`, for a device that can't look the name up, like a travel router: there, put that address in place of the name on the `Endpoint` line. When the iPhone's address changes, Tether can't tell, so put in the new one, which Add a device > Computer shows. A Linux laptop finds the name with Avahi, once `/etc/nsswitch.conf` has `mdns_minimal` or `mdns6_minimal` in place of the default `mdns4_minimal`, which looks up IPv4 only. A device whose config points at an old address can't connect, and its row in Devices says so: on its screen, tap Give it a new config and scan it, then delete the old tunnel in WireGuard on that device. It keeps its name, limit and use. A device on the name says so too when the name can't be used: once the carrier gives the iPhone IPv4 again, or while another device on the hotspot has the name. Its new config then has the address.

Each device has its own key. It works until you remove the device in Tether, which locks it out without touching the others. Pausing one locks it out the same way until you resume it, and keeps it in the list. Only the code for the next device stops working by itself.

### Without WireGuard: the proxy

A TV, a game console, a work laptop or any device that can't install apps can use Tether's HTTP proxy. In Add a device, pick No, use the proxy. Opening the steps turns nothing on: while the proxy is off, step 2 has Turn on the proxy, and while you paused it, Resume the proxy. Once on, it stays on. The steps show the server (`172.20.10.1`) and the port (`8118`), each with a copy button, and where each kind of device sets them: on an iPhone or iPad, Wi-Fi > ⓘ > Configure Proxy > Manual, on a Mac the Web and Secure Web proxies, on Windows, Settings > Network & internet > Proxy > Manual proxy setup, and on Android, a PlayStation, a Switch or a TV the proxy in the network settings. An Xbox has no proxy setting. Under the port is the proxy URL, `http://172.20.10.1/proxy.pac`, with a copy button: a device that takes an automatic proxy (Automatic proxy configuration on a Mac, Use setup script on Windows, Automatic on an iPhone or iPad, Proxy Auto-Config on Android) needs only that one field. Tether answers it while sharing, in the background too, whether Add a device is open or not. It holds no key, only where the proxy is. A Mac or a Windows PC keeps a server and port on other networks too, so turn the proxy off there when you leave the hotspot. Set to the URL, it goes direct on another network, but it follows whatever that network serves at the address: any iPhone's hotspot is `172.20.10.1` too, and a network can answer there, so remove the URL on networks you don't trust. On the hotspot, plain names (like `printer`), `.local` names, the iPhone's own addresses and the hotspot's (on an IPv6-only carrier, the iPhone's IPv6 network, the first 64 bits of its address) go direct, and so do private addresses (`10.x`, `192.168.x` and the like) while Settings > Your devices > Reach the iPhone's Wi-Fi and VPN networks is off. The URL names the proxy whether it's on or not: with the proxy turned off nothing answers on the port, so a browser goes direct and keeps its internet. How fast it falls back, and comes back, is up to the device: Chrome keeps going direct for up to 5 minutes after the proxy is on again, and some Windows apps don't fall back at all and lose their connection instead. So with the proxy off, a device set to the URL may use the hotspot directly. Paused, by you, by its data limit or by Only share through a VPN, the proxy refuses each request, and an iPhone, an iPad or a Mac's Safari set to the URL then goes direct and keeps using the hotspot, so a pause or a limit doesn't hold for a device set to the URL. The server and port never go direct: a device set to those has no connection while the proxy is off, paused or kept out. The file also says which private addresses go direct, by Reach the iPhone's Wi-Fi and VPN networks as it was when the device fetched it, and a device can keep it for hours: after changing that setting, turn the automatic proxy off and on again on the device. The last step says Working once a page goes through it for a new device. For its first 12 seconds the step learns which devices already use the proxy, so a TV already on it doesn't tick it, and neither does a device whose first page loads in those 12 seconds. A device that loaded nothing for 2 minutes counts as new again. On a carrier that gives the iPhone IPv6 only, a Mac, an iPhone or an iPad gets no IPv4 on the hotspot, so a second server shows for them, the iPhone's IPv6 address, and a second proxy URL on it.

Browsers and most apps use the proxy, and that traffic leaves from the iPhone like a WireGuard device's. Games, calls, pings and apps that ignore the system's proxy still go out as hotspot traffic, which the carrier can see and count. For those, use WireGuard on that device.

The same server and port also work as a SOCKS5 proxy, with no login, for an app that has a SOCKS5 setting of its own. SOCKS5 can carry UDP too, but only from apps that send it there themselves, like qBittorrent and other torrent clients. Browsers and the system's proxy settings (a Mac's SOCKS proxy included) send TCP only, so games and calls gain nothing. UDP through SOCKS5 works on the proxy's IPv4 address only, and to IPv4 addresses.

The proxy has one row under Devices, Proxy, for all the devices on it together, with how many connections are open and what they used this month. Its screen has the server and the port again, Pause (for a set time or until you resume it, like a device), its speed over the last 30 seconds while it lets its devices through, a data limit that works like a device's, and Turn off the proxy. Its data counts into the month like a device's. While it's paused, a plain http page on a device shows "Tether paused this proxy. Resume it in Tether on the iPhone.", and an https page shows the browser's own connection error. There's no password: any device on the hotspot can use it, and the hotspot's own password keeps others out. If the proxy can't listen, its screen says Not listening, and Tether tries again by itself. With Stop sharing when idle on, the proxy counts as in use while data goes through it, or while it is paused for a set time. A connection a device holds open with nothing going through doesn't count, so a device that sits idle for the set time lets Tether stop.

## Start it from Shortcuts

Once no device has been on the hotspot for 10 minutes, iOS suspends Tether, and it has to be opened again before the hotspot comes back. Shortcuts can do that for you. Tether adds five actions to the Shortcuts app, with nothing to set up:

- **Start Tether** wakes Tether in the background, the same as opening it, but it stays off the screen. It shares as soon as a device joins Personal Hotspot in the next 10 minutes. (iOS only makes the hotspot's network while a device is on it, so that's when Tether can see it.)
- **Is Tether Sharing?** says whether Tether is sharing, how many devices are connected, and whether the proxy is in use. It gives true or false, for an If.
- **List Tether Devices** gives every device in Tether's list, and whether it's connected or paused.
- **Pause Tether Device** pauses a device, for 30 minutes, for 1 hour, until tomorrow or until it's resumed, like Pause on its screen.
- **Resume Tether Device** lets a paused device connect again.

You can also say "Start Tether" to Siri, find it in Spotlight, or put it on the Action button.

iOS has no automation for "Personal Hotspot turned on", so let one shortcut turn on both:

1. In Shortcuts, make a new shortcut named **Hotspot** with two actions: **Set Personal Hotspot** set to On, then **Start Tether**.
2. Run it instead of turning on the hotspot in Settings: from the Action button, a widget, or Siri ("Hotspot").
3. To have it run by itself, add an automation in Shortcuts > Automation that runs Hotspot and is set to Run Immediately. For example, when your car's Bluetooth connects, when you arrive somewhere you share from, or at a time of day.

### Share only while charging

An iPhone left on a charger as a router, or in a car, can share only while it's plugged in:

1. In Tether, set Settings > When to stop > Stop sharing at low battery to When unplugged. Once the iPhone isn't charging, Tether stops sharing in the background and tells you in a notification.
2. In Shortcuts > Automation, tap +, choose Charger, then Is Connected and Run Immediately, and add **Start Tether**. Put **Set Personal Hotspot** set to On before it if the hotspot may be off by then.

Plugging in then starts sharing again, without opening Tether. Without the automation, open Tether to share again: once sharing stops, iOS suspends Tether, so it can't see the charger come back by itself. Start Tether from Shortcuts or an automation, with Tether in the background and the iPhone not charging, says so and doesn't share.

## Widgets and the Live Activity

Tether shows where it stands without being opened:

- **Home Screen widget**, small or medium: sharing, waiting or stopped, how many devices are connected (named on the medium one), Through a VPN while a VPN carries the iPhone's internet, and a Start or Stop button.
- **Lock Screen widgets**, rectangular and circular.
- **Control Center button**: Tether on or off. It can also go on the Lock Screen or the Action button.
- **Live Activity** on the Lock Screen and in the Dynamic Island while Tether shares or waits for a device on the hotspot: the connected devices, and VPN while a VPN carries the iPhone's internet. It ends when Tether stops.

Start does what Start Tether in Shortcuts does. Stop stops sharing until you open Tether or start it again, with nothing told in a notification. Both need the iPhone unlocked. While Tether is open, Stop does nothing: there, turning off Personal Hotspot is what stops it. To save the battery, the widgets and the Live Activity are redrawn only when something changes: sharing starts or stops, a device connects or leaves, or the VPN goes on or off. They show no speeds or data counts. If iOS closes Tether without a word, a widget notices the next time it's redrawn, within 15 minutes, and says Stopped. The Live Activity starts when Tether is on screen or a widget starts it, and once swiped away it stays away until Tether is stopped and started. It's renewed about three times an hour, and says Open Tether to check if Tether hasn't renewed it. With SideStore and AltStore the widgets read Tether through an app group in the IPA's signature. A signer that drops it leaves them saying No data.

## DNS

There's no account, and nothing goes to the cloud but the anonymous stats a release build sends (below). Traffic goes from your devices to your iPhone and out. Apart from those stats, Tether itself talks only to the DNS server you pick: your devices look names up through Tether at 10.7.0.1, and Tether asks Cloudflare's 1.1.1.1 unless you pick another. Settings > Your devices > DNS picks another, and it applies to every device at once: Cloudflare with malware blocking, Quad9, AdGuard (blocks ads), your own Control D profile, or a server of your own. Tether asks the second server only when the first doesn't answer, so a second one under Other is a backup, and when no server answers, your devices are told so instead of waiting. With Control D, Tether asks your profile over HTTPS, so you pick the country sites see in Control D's dashboard (Redirect, on a paid plan). A device added before Tether 1.9.1 keeps the server its config names until you add it again, or set its DNS to 10.7.0.1 in WireGuard. If you narrow a device's Allowed IPs in WireGuard, keep 10.7.0.1/32 in them, or it can't look names up. Redirect works for sites and apps that look a name up first.

## Good to know

- **It stops opening after 7 days** when signed with a free Apple ID. Tether says on its main screen when it has three days or less left, and in a notification once a day while it runs in the background. Refresh it in SideStore or AltStore, or build and install it again (step 3 of [Build it yourself](#build-it-yourself)), before then. A refresh in SideStore or AltStore installs a new profile and leaves Tether's own copy as it was, so Tether can't see the new date: its warning says it applies only if Tether wasn't refreshed since the day this copy was signed, and once Tether starts again after that date, it shows no date. Coming back to Tether while it's still running doesn't count: it has to start anew, as after you close it, iOS stops it or the iPhone restarts. A paid certificate lasts longer. Your devices and settings stay.
- **Keep it running.** Tether plays silent audio so iOS doesn't suspend it in the background. It mixes with other audio, so your music keeps playing, and it picks up again after a call, Siri, or an audio reset. It keeps sharing through a call too, though some carriers carry no data during one. With no device on the hotspot for 10 minutes it stops, to save battery, and iOS suspends Tether. Open it again, or run Start Tether, before you turn the hotspot back on, and after a restart. With the hotspot on and no device connected to Tether, it keeps running. To save battery then too, set Settings > When to stop > Stop sharing when idle to 10 minutes, 30 minutes or an hour (it's off at first). It counts only while Tether is in the background, not while it's open. Stop sharing at low battery, in the same place, stops it at 10%, 20% or 30% while the iPhone isn't charging, or When unplugged, as soon as it isn't charging (also off at first). It too stops only in the background: while Tether is open, its main screen says sharing stops when you leave. Open Tether to share again. Start Tether only works again once the iPhone is charging or above the level, so a Shortcuts automation for When Charger Is Connected can start it again (see [Share only while charging](#share-only-while-charging)).
- **Notifications** say when a device connects or disconnects, by its name, when sharing stops with a problem while devices were connected, when sharing stops while idle, at low battery or when unplugged, when a device nears or reaches its data limit, when iOS stops Tether in the background while it shares, and when Tether stops opening soon. Settings > Notifications has a switch for each. They come only while Tether is in the background, since the screen shows the same. Tether asks for permission on screen the first time something happens that it would tell, like a device connecting as you add it. Or tap Allow notifications in Settings first. A device counts as gone a few minutes after it leaves, and one device posts at most once in 5 minutes, so a laptop that sleeps for a moment stays quiet.
- **Anonymous stats.** Release builds send what MetricKit reports about Tether once a day: a crash, a hang, too much CPU or disk writing, a slow launch, and each day's count of how Tether stopped, with the app's version, the iOS version, the iPhone's model family (like iPhone17) and the day. Nothing about your devices, your traffic or your addresses, and nothing that ties a report to your iPhone. Each batch goes with a random code of its own, so a batch sent again after its answer was lost is kept once. Home says so once. Settings > Share anonymous stats turns them off, which deletes what's waiting too, and What's sent under it shows each row waiting and the exact data as it's sent. A build you make yourself has nowhere to send them, so nothing leaves the iPhone. What the server keeps, and for how long, is in [server/README.md](../server/README.md).
- **It only listens on the hotspot**, never on other Wi-Fi networks. WireGuard only lets in devices you added. The proxy has no password, so while it's on, any device on the hotspot can use it.
- **Local networks are a switch.** Settings > Your devices > Reach the iPhone's Wi-Fi and VPN networks decides whether your devices reach the iPhone's local networks: its Wi-Fi network's other devices, the private addresses behind a VPN on the iPhone, and a Tailscale network. Off, they reach only the internet, and turning it off closes what they have open there. It's off when you first install Tether, and on after an update from an earlier version, as before. Tether's own page opens either way. Never the iPhone itself: apps that listen on the iPhone stay closed to your devices. A public network that only a VPN on the iPhone reaches can't be told apart from the internet, so it stays open.
- **The main screen** shows whether Tether is sharing, Add a device, your devices with Connected, Not connected or Paused and what each used this month, and the download and upload speed, with a line of the last 30 seconds and its peak. Tether follows the iPhone's light or dark appearance. While Tether is on screen, a device on the hotspot that isn't using Tether shows under Devices as On your hotspot, not using Tether, with its address, or how many past two. Tap it to open Add a device. Tether checks every 10 seconds, and a device that left goes within 2.5 minutes. A device that ignores the check doesn't show. Tap a device for its screen: its status, when it last connected while it isn't or the address it connects from while it is, Pause, its download and upload speed with a line of the last 30 seconds and its peak while it's connected, and the data it used through Tether this month (down and up) and last month, kept across relaunches, and its link to this iPhone while it's connected. The counts start again each month on the day in Settings > Data > Data counts reset on, in the iPhone's time zone. It's the 1st at first, and you can pick the 1st to the 28th or the last day, to match your plan's billing day. With a day other than the 1st, the screens say since that day instead of this month. iOS Settings > Cellular counts a few percent more, since it adds the iPhone's own headers. A device can have a data limit per month (5, 10, 20, 50 GB or an amount you type): its screen shows a meter, Tether tells you at 90%, and at the limit it pauses the device until the counts start again. Resume it to let it go over until then. A travel router's limit covers every device behind it. The ⋯ button at the top of the main screen opens Settings: when to stop sharing (while idle, or at low battery or when unplugged), the day the data counts reset, Only share through a VPN, the DNS server Tether asks for your devices, whether they reach local networks, Notifications (a page with a switch for each), Start without opening Tether, Share the log, Diagnostics (the server's counters, for a bug report), Share anonymous stats and What's sent, the version, and when this build stops opening. To stop sharing, turn off Personal Hotspot.
- **The link to this iPhone** on a device's screen says whether the hotspot itself is slow for that device. When the screen opens, and when you tap Measure again, Tether pings the device 20 times through its tunnel, over the hotspot, never in the background. One ping means little, so read the 20 together: Ping is the middle reply, Jitter is how much it jumps from one ping to the next, and Lost is how many got no reply. A device that is downloading a lot can show loss from Tether's own queue. Some devices, like Windows with its firewall's defaults, don't answer pings. Then Tether shows the round trip of the device's own connections, if it has some open, with loss not measured, or No reply. No reply alone doesn't mean the link is down. Last handshake is when the device's WireGuard last renewed its session, every 2 minutes or so while it's connected.
- **The traffic leaves as your iPhone's.** If your iPhone runs a VPN, shared traffic goes through that VPN too.
- **Only share through a VPN is a switch.** Settings > VPN > Only share through a VPN is off at first. On, your devices and the proxy get through only while a VPN carries the iPhone's internet. When the VPN goes, they're kept out and what they have open closes, and they get through again by themselves once it's back. A VPN that carries only its own network, like Tailscale without an exit node, doesn't count, and neither does one that carries only IPv4 or only IPv6 while the iPhone has both (Settings and the main screen then say which it carries), or a DNS app's tunnel that carries only its own lookups. Devices kept out stay in the list as connected, and no notification says one connected until it gets through. While they're kept out, the main screen says so, with a link to Tether's Settings. It isn't a kill switch inside the VPN: Tether sees the VPN go and then pauses the devices, within seconds, and what they send in between leaves without it. A VPN set to leave some addresses out (split tunnelling) still counts, and what goes to those addresses leaves without it. Tether can't turn a VPN on: use its app, or Set VPN in Shortcuts.
- **Your carrier can still notice.** Tether hides where the traffic comes from, not what it is. A Mac's software updates or an iPad's apps still look like a Mac or an iPad to a carrier that looks closely. A VPN app on the iPhone that carries all its traffic hides that too. Tether opens its connections like any other app, so they go into the VPN, and the carrier sees them only as encrypted traffic to the VPN server. It still sees that the line uses a VPN, how much data goes through it and when. Many carrier contracts don't allow tethering workarounds, and a carrier can slow down or close a line that breaks them. Check yours. Using Tether is your call and your risk.
- **Back up your devices' keys.** Settings > Backup > Back up makes a file with the key every device connects with, your devices' names, limits and pauses, and your settings, locked with a passphrase of at least 12 characters. It doesn't hold the devices' own keys, the code for the next device, or this month's counts. Save it in Files, iCloud Drive or AirDrop it somewhere safe. Restore from a backup, on this iPhone or a new one, or after reinstalling Tether with another certificate, puts the keys back, so your devices connect again without being added. Tapping the file in Files or Mail, or AirDropping it to the iPhone, opens Tether on Restore with it, as if picked there. On a new iPhone, a device whose config has the old iPhone's IPv6 address needs a new config, as when the carrier changes the address (see [Connect a device](#connect-a-device)): its row says so. One on the iPhone's name follows, since the name comes with the keys. Keep the file private: anyone with it and its passphrase can pose as your Tether, and your devices would send their traffic through them. Tether can't recover a lost passphrase, and nobody else can, so pick a long one you don't use anywhere else. A restore replaces the devices on this iPhone: devices added after the backup was made stop connecting, and Restore names them first. A backup copied somewhere can't be taken back.
- **Not for the App Store.** Apple doesn't allow the silent-audio trick, so you sign and install Tether yourself.

## Troubleshooting

A device can't connect? Check Settings > Privacy & Security > Local Network: Tether has to be on there, or iOS blocks its replies to your devices. The first time you open Tether, it says what it needs this for. When iOS asks, tap Allow. When it's off, Tether's main screen and Add a device say so, with the way to turn it on. On a carrier that gives the iPhone IPv6 only (T-Mobile US, Metro and others on its network), a Mac reaches Tether only at the iPhone's IPv6 address, so it needs IPv6 on for the hotspot, and Add a device says so: if the Mac's address doesn't open, turn on IPv6 for the Mac's Wi-Fi. That's System Settings > Network > the hotspot > Details > TCP/IP > Configure IPv6 > Automatically. If you reinstalled Tether with another certificate, it made new keys: restore a backup from Settings > Backup, or add the device again with a new code. When a device keeps trying with a config that no longer works (its code expired before it first connected, you removed it, or Tether made new keys), the main screen says so, and so does the page at `http://172.20.10.1` on that device: delete its tunnel in WireGuard and add it again. The same page also says whether the device that opens it is connected to Tether. Right after its tunnel goes off, it can still say connected for up to a minute.

Something broken goes in a [bug report](https://github.com/viktor-svirsky/tether/issues/new?template=bug.yml). Attach the log to it: Settings > Share the log saves a text file of what Tether did lately, with your keys and full addresses left out.

## How it works inside

Carriers can tell when traffic comes from a device that's connected to your hotspot, and some plans block it or throttle it. Traffic that comes from the phone itself counts as phone traffic.

Tether is a small app that runs on your iPhone. Your laptop, tablet, phone or travel router still joins the hotspot, but instead of sending its traffic straight out, its WireGuard client hands it to Tether. Tether makes the connections itself, so they leave from the iPhone like its own traffic.

```
laptop, tablet, phone  ──hotspot──▶  Tether on iPhone  ──cellular──▶  internet
or router
(WireGuard client)
```

Inside, Tether runs a WireGuard server on UDP port 51820, on the hotspot address `172.20.10.1`, and also on the iPhone's IPv6 address on a carrier that gives the iPhone IPv6 only. Each device connects with its WireGuard client, and everything goes through, calls and games included. WireGuard's own code decrypts the traffic and a small TCP/IP stack inside Tether ([gVisor](https://gvisor.dev)) makes each connection again from the iPhone. UDP behaves like a full-cone NAT, so calls and games can connect directly. No VPN entitlement or network extension is needed on the iPhone.

With the proxy on, Tether also runs an HTTP proxy on TCP port 8118, on `172.20.10.1`, and on the iPhone's IPv6 address on a carrier that gives the iPhone IPv6 only. It takes CONNECT for https and plain http requests, and makes those connections from the iPhone too. The same port speaks SOCKS5 (RFC 1928, no login): CONNECT, and UDP ASSOCIATE on IPv4, whose datagrams leave through one iPhone socket per association, as a WireGuard device's do. UDP from apps that don't speak SOCKS5 themselves, and apps that ignore the proxy setting, don't go through it. The config page's listener on port 80 also serves the proxy auto-config file at `/proxy.pac`, with the proxy at the address the request came in on and `DIRECT` after it, on or off.

## Source files

```
Sources/WireGuardServer.swift  runs the WireGuard server; WireGuardSetup.swift has the keys and configs
WireGuard/                   the WireGuard server in Go: wireguard-go plus a gVisor TCP/IP stack
scripts/build-wireguard.sh   builds WireGuard/ into TetherWG.xcframework (xcodegen runs it)
scripts/build-ipa.sh         builds Tether.ipa, signed with no identity, only to carry the widgets' app group; make_source.py writes source.json for it
scripts/next-version.sh      picks the next release version from the last tag
scripts/which-release.sh     says whether main is at a release branch, which releases it by itself
scripts/release-notes.sh     lists the issues a release fixes, for its notes
Sources/HotspotSession.swift finds the hotspot, starts the server, samples traffic (tested on the Mac)
Sources/Model.swift          runs the session on timers and feeds the screens
Sources/MainView.swift       the main screen; AddDeviceSheet.swift has the steps and the QR code, DevicesView.swift the device screen, ProxyView.swift the proxy's
Sources/DeviceStatus.swift   what a device's row and screen say: Connected, Not connected or Paused (tested on the Mac)
Sources/MonthlyUsage.swift   each device's data this month and last, and when it last connected, kept across relaunches (tested on the Mac)
Sources/ConfigPage.swift     the page on the hotspot that hands out the next device's config, and the proxy's PAC; ConfigPageServer.swift serves it
Sources/Notices.swift        what to tell in a notification and when (tested on the Mac), and SettingsView.swift the Settings sheet
Sources/Backup.swift         the encrypted backup file of the devices' keys and the settings (tested on the Mac), and BackupView.swift its two sheets
Sources/Stats.swift          the anonymous stats' rows (tested on the Mac); StatsQueue.swift and StatsSender.swift keep and send them, StatsView.swift is the Stats screen
server/                      the stats server: the Supabase function that takes them and the database it writes to
Sources/DebugLog.swift       the log Settings shares, with the Go server's lines, and LogRedaction.swift what it leaves out (tested on the Mac)
Sources/KeepAlive.swift      silent audio to stay alive in the background
Sources/Shortcuts.swift      the Start Tether and Is Tether Sharing? actions for Shortcuts and Siri
Widgets/                     the widgets, the Control Center button and the Live Activity; Sources/WidgetState.swift (tested on the Mac) and TetherShared.swift are what they share with the app
Sources/DemoMode.swift       the UI tests' demo states, run through the real session (Debug builds only)
Sources/Fakes.swift          the stand-in server, page and sound the unit tests and demos share (Debug builds only)
Tests/                       unit tests, run on the Mac
UITests/                     UI tests for every screen, run on the iOS Simulator
scripts/screenshots.sh       makes the README's three screenshots, on an iPhone simulator
docs/index.html              the landing page at viktor-svirsky.github.io/tether, served by GitHub Pages from docs/
docs/add/index.html          the one-tap "Add to SideStore/AltStore" page, served by GitHub Pages from docs/
```

The file map at the top of Model.swift lists every source file.

## License

The WireGuard server is built from [wireguard-go](https://git.zx2c4.com/wireguard-go) (MIT), [gVisor](https://gvisor.dev) (Apache 2.0), [google/btree](https://github.com/google/btree) (Apache 2.0) and Go's `golang.org/x` packages (BSD). `WireGuard/go.mod` pins their versions, and Go downloads each one with its license. A built Tether app contains their code, so if you give a build to someone, include their licenses with it. `scripts/build-ipa.sh` collects them into `LICENSES.txt`, which each release has next to `Tether.ipa` and inside the app.
