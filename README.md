# TetherBar: Android USB Tethering for Mac

Use your Android phone's USB tethering on an Apple Silicon Mac. No kernel extension, no third-party dependencies, nothing to install on the phone.

macOS has no RNDIS driver, so a tethered Android phone never shows up as a network. [HoRNDIS](https://github.com/jwise/HoRNDIS) used to solve this with a kernel extension, which Apple Silicon Macs only load with system security lowered. TetherBar speaks RNDIS from user space instead and hands the traffic to a `utun` interface.

<img src="docs/screenshot.png" alt="TetherBar menu showing a connected phone" width="486">

- **No kext, no system extension, SIP stays on.**
- **No dependencies.** Plain Swift on Apple's own frameworks (IOUSBHost, SystemConfiguration). No libusb, no Homebrew.
- **Nothing on the phone.** Just turn on USB tethering.
- **Menu bar app** with Connect and Disconnect, plus a command line tool.
- **No background service.** It runs only while connected, opens no ports and talks to nothing but your phone.
- **Works with Wi-Fi off.** The tunnel is published as a real network service, so the system sees it as its primary connection.

## Tested

| Phone | Mac | Result |
|---|---|---|
| Galaxy S22, One UI 8.0 | Apple Silicon, macOS 26 | Works |

That is the only combination tested so far. It should work with other phones that tether over RNDIS, which is most Android phones. If you try another one, please open an issue with the result either way.

## Install

You need the Xcode Command Line Tools (`xcode-select --install`).

```
git clone https://github.com/sootudio/android-usb-tethering-mac.git
cd android-usb-tethering-mac
make install
```

This builds from source and installs two things:

- the menu bar app, to `~/Applications/TetherBar.app`
- the helper that does the actual work, to `/Library/PrivilegedHelperTools/tetherbar`, owned by root (this step asks for your password)

To remove both: `make uninstall`.

## Use

1. Plug in the phone and turn on USB tethering (on Samsung: Settings > Connections > Mobile Hotspot and Tethering > USB tethering).
2. Open TetherBar, click its menu bar icon and choose **Connect**. macOS asks for your password.
3. Choose **Disconnect** when you are done. Quitting the app disconnects too.

If Wi-Fi is connected to another network it keeps priority. Turn Wi-Fi off to send traffic through the phone.

From the terminal:

```
sudo /Library/PrivilegedHelperTools/tetherbar
```

Press Ctrl+C to stop.

To check that your phone is supported without changing any network settings (no root needed):

```
make probe
```

## How it works

```
Android phone                         Mac
RNDIS gadget  <--- USB --->  IOUSBHost (control + bulk)
                               RNDIS handshake and framing
                               Ethernet, ARP, DHCP client
                               utun  --->  macOS network stack
```

- The helper claims the phone's RNDIS interfaces, runs the RNDIS handshake and gets an address from the phone over DHCP.
- It creates a `utun` interface and publishes it as a network service through SCDynamicStore. macOS then assigns the default route and DNS by its normal service ranking.
- It never deletes or replaces existing routes. Everything it publishes is temporary and is removed by the system when the helper exits, even if it crashes.

## Security

The helper runs as root, so a few things are deliberate:

- It is installed to a root-owned location, and the app refuses to launch it unless it is owned by root and not writable by anyone else. Running a copy from `build/` with sudo skips that protection.
- The address, mask and gateway handed out by the phone are checked before use: private range only, /16 to /30, gateway on the same subnet. If the subnet overlaps a network you are already on, it refuses to connect.
- The log is written to `/var/run`, not to a user-writable path.
- While connected, the phone decides your DNS and default route, the same trust you give a Wi-Fi router.
- Any USB device that presents itself as RNDIS can be connected to. Do not press Connect with a device you do not trust plugged in.

This code has not had an independent security audit. Reports are welcome.

## Limitations

- IPv4 only.
- Unplugging the cable ends the session. Plug in and connect again.
- You build it yourself. There is no signed, notarized download.

## Layout

| File | What it does |
|---|---|
| `Sources/Usb.swift` | Finds the RNDIS interfaces, control requests, bulk I/O |
| `Sources/Rndis.swift` | RNDIS handshake and packet framing |
| `Sources/Shim.swift` | Ethernet framing, ARP replies, DHCP client, lease validation |
| `Sources/Tunnel.swift` | `utun` setup, network service publishing |
| `Sources/main.swift` | Options, I/O threads, shutdown |
| `App/main.swift` | Menu bar app |
| `tools/make-icon.swift` | Draws the app icon |

## Credits

The design draws on two earlier user-space RNDIS projects, both MIT licensed. The code here is written from scratch.

- [DroidTether](https://github.com/HelloPrincePal/DroidTether)
- MUTA (macos-usb-tether-android) by Jost Schulte

## License

MIT
