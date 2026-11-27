# VPN Router for macOS

**Русская версия: [README.ru.md](README.ru.md)**

A macOS menu bar utility for VPN split tunneling: specific sites, IP addresses, or whole subnets go through a chosen VPN, while everything else goes either straight to the internet or through a different VPN/proxy client (e.g. Happ). It also supports an inversion mode, where all traffic goes through a VPN by default and only selected addresses bypass it — handy when travelling somewhere that almost nothing works without a VPN.

The app is written in Swift/SwiftUI as a native macOS agent (no Dock icon, menu bar only) and works on top of macOS's own VPN connections — it doesn't implement any VPN protocol itself, it just adds/removes entries in the routing table (`route`) for the hosts and subnets you specify.

## Features

- Automatically detects connected VPNs: classic profiles from System Settings (L2TP, older-style IKEv2 via `scutil`), new simplified IKEv2 profiles (via `ipsec0`), and third-party TUN clients such as Happ/Xray (via `lsof` on the process name).
- For every site, IP, or subnet (`192.168.10.0/24`) you can pick which VPN it should go through — everything else is unaffected.
- A separate setting for "where the rest of the traffic goes by default": straight to the internet, through a specific VPN, or through a second VPN client — so you can use two different VPN connections for different purposes at the same time.
- Inversion mode for travel: all traffic goes through a VPN by default, and exceptions go straight through.
- Automatically reapplies saved routes whenever the network changes (Wi-Fi/Ethernet, VPN connect/disconnect).
- Automatic MTU discovery for a VPN interface (binary search using `ping -D`), so sites don't hang because of packet fragmentation.
- Works without repeated password prompts: privileged `route` commands run through a scoped `sudo NOPASSWD` rule that you set up once yourself (see below).

## Download

Prebuilt, ready-to-run builds are published on the [Releases page](../../releases) — just download `VpnRouterMac.app.zip`, unzip it, and move `VpnRouterMac.app` to `/Applications` (or run it from anywhere).

The app isn't signed or notarized by Apple, so Gatekeeper will refuse to open it the first time with "cannot be opened because it is from an unidentified developer." To run it anyway, either right-click (Control-click) the app and choose **Open**, or clear the quarantine flag once from Terminal:

```bash
xattr -cr /path/to/VpnRouterMac.app
```

If you'd rather not run a downloaded binary, build it yourself from source below — it's a small, readable Swift project.

## Requirements

- macOS 12 (Monterey) or later.
- Xcode Command Line Tools: `xcode-select --install`.
- One or more VPN connections already configured in System Settings (or a third-party TUN client such as Happ).

## Building

```bash
git clone <this repository's URL>
cd VpnRouterMac
./build.sh          # builds the binary at .build/release/VpnRouterMac
./package_app.sh     # packages VpnRouterMac.app next to it
open VpnRouterMac.app
```

Drag `VpnRouterMac.app` into `/Applications` if you want to run it like a regular app.

## One-time setup: let the app change routes without a password prompt

Without this step the app still works, but every route change pops up the system administrator password dialog. To avoid that, allow `/sbin/route` — **and only that command** — to run without a password; the rest of `sudo` is untouched:

```bash
echo "$(whoami) ALL=(root) NOPASSWD: /sbin/route" | sudo tee /etc/sudoers.d/vpnroutermac
sudo chmod 440 /etc/sudoers.d/vpnroutermac
```

MTU changes will still prompt for a password when you click "Apply"/"Auto-detect" — that's expected, since `ifconfig` isn't covered by this rule.

## Usage

1. Open the app's icon in the menu bar.
2. Under "Default traffic" ("Остальной трафик:"), choose where all traffic should go by default: "Direct (no VPN)" or one of the detected VPNs.
3. In the input field, type a site, IP address, or subnet (`192.168.10.0/24`), pick the VPN for it under "For the sites below" ("Для сайтов ниже:"), and click "Save" ("Сохранить").
4. The "Configured routes" list is saved between launches and reapplied automatically whenever the network changes.
5. Double-click a row in the list to edit it.

## How it works

- Finding VPNs: `scutil --nc list` + `scutil --nc status <name>` (classic profiles), `ifconfig ipsec0` (new IKEv2 profiles from the simplified System Settings VPN screen, which `scutil`/`networksetup` don't show), and `lsof -p <pid>` on a third-party TUN client's process (Happ and similar) — for those, the interface is found directly, since such clients don't register with any macOS VPN service at all.
- Routes: `route add -host <ip> <gateway-or-interface>` for single addresses, and `route add -net <network>/<mask> <gateway-or-interface>` for subnets.
- If a VPN hijacks the default route entirely (full-tunnel), the app restores the regular gateway in the background whenever "direct" is the chosen default — so traffic doesn't silently all end up going through the VPN.
- Privileged commands are first attempted silently (`sudo -n`); only explicit user actions (saving a route, applying MTU) fall back to the system password dialog when needed — automatic background checks never pop one up.

## Known limitations

- The code has a hardcoded string `"Faktorium"` — that's the author's personal IKEv2 connection name; if you have a "new-style" IKEv2 profile (from the simplified VPN screen in System Settings), rename that string in `VpnCore.swift` (`detectSystemIkev2()`) to match your own connection, or just leave it — the name doesn't affect routing, it's only a label in the UI.
- Detection of a third-party TUN client (Happ and similar) looks for a process with "happ" in its name and its open `utun` interface via `lsof`; for a different client, change the search string in `detectGenericTunnels()`.
- The app doesn't create or configure VPN connections themselves — it only manages routing on top of ones that are already working.
- Administrator privileges are required to change the routing table (a macOS restriction, not the app's).

## License

MIT — do whatever you want with the code, see [LICENSE](LICENSE).
