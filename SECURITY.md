# Security

Please report a security problem privately: open the repo's Security tab and press "Report a vulnerability". Don't open a public issue for it.

Tether runs a WireGuard server on your iPhone. The reports that matter most are a way to reach that server or the traffic through it without the keys, a way to read the keys off the phone, and a release `Tether.ipa` that doesn't match its source.

While Tether is on screen and Add a device is open, or closed less than 10 minutes ago, its page on the hotspot (`http://172.20.10.1`, or the iPhone's IPv6 address on an IPv6-only hotspot) hands the next device's config to anyone on the hotspot. A way to get a config at any other time, from anywhere but the hotspot, or a code that still connects after that window, is a security problem.

Share over Wi-Fi, confirmed each time, runs the WireGuard server on the iPhone's address on a Wi-Fi network it has joined, with no proxy and no config page. Other people on that network can see the iPhone, and only devices with your keys get through. With Only share through a VPN it's best-effort there: if the VPN drops, your devices' traffic may go out unprotected. The sockets your devices' UDP and pings leave from aren't bound to one interface, so they take packets from the Wi-Fi too. What comes from an address on that network is dropped, but someone there who forges a public source address, one a device is talking to, isn't detected. iOS doesn't give Tether the network's name, so it tells networks apart by their addresses and by the iPhone's IPv6 link-local address, which iOS makes from that name. Sharing can go on through a switch that iOS reports no loss for, to a network with the same name and addresses, or one set up to pass for it: stop sharing before you leave. A way to get through from that network without the keys, to reach anything on it through the tunnel, or to keep Tether listening there after sharing ended is a security problem.

Fixes go into the latest release only.
