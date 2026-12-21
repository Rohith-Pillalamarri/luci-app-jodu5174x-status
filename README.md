# OpenWRT Luci-app-AOD311NK-status 5G ODU

A LuCI dashboard for the **Nokia 5G32-A (AOD311NK)** 5G ODU, derived from
[`anishthevictorious/luci-app-jodu5174x-status`](https://github.com/anishthevictorious/luci-app-jodu5174x-status).

It talks to the ODU over its own HTTPS WebUI/CGI API and presents the 5G radio,
SIM, data-connection and system state in the router's LuCI interface.

## Features

- **ODU WebUI only:** no telnet, SSH, or extra service needs to be enabled on the ODU.
- **5G radio and connection state:** RSRP, RSRQ, SINR, band, bandwidth, cell
  information, CA state and live TX/RX counters.
- **SIM and device information:** model, firmware, IMEI/IMSI, network mode and uptime.
- **Ethernet link awareness:** reports the router interface facing the ODU and its
  speed/duplex, so a rebooting ODU can be distinguished from a disconnected one.
- **Light and dark themes:** follows the LuCI theme/OS colour scheme.
- **Enable/disable toggle and settings panel:** ODU host, username and password are
  stored in `/etc/config/AOD311NK`.
- **Read-only reboot action:** the reboot button is intentionally disabled until the
  5G32-A reboot endpoint is validated.

## Menu location

**Cellular Status → ODU 5G Dashboard**

## Configuration

All settings are stored in `/etc/config/AOD311NK` and are editable from the
dashboard's settings panel:

| Option     | Description                     | Default        |
| ---------- | ------------------------------- | -------------- |
| `host`     | ODU IP address                  | `Local IP eg 192.168.1.1` |
| `username` | ODU WebUI login username        | `admin`        |
| `password` | ODU WebUI login password        |           |
| `enabled`  | Enable dashboard data polling   | `1`            |

On first use, set the ODU host, username and password in the settings panel.
The password is stored in UCI; keep `/etc/config/AOD311NK` mode `0600`.

## Implementation notes

- `root/usr/libexec/AOD311NK-data.uc` (ucode) is the live data backend. It logs in
  to the ODU WebUI, caches the session under `/tmp/AOD311NK`, and maps the ODU
  responses to the shape consumed by `status.js`.
- `root/usr/libexec/AOD311NK-data.sh` is the live wrapper that sets
  `AOD311NK_LIVE=1` and invokes the ucode backend.
- `root/usr/libexec/AOD311NK/curl` is a bundled aarch64 musl `curl` binary used
  because the target router does not ship one. Replace it with a curl build for
  your target architecture if needed.
- `root/usr/libexec/AOD311NK-save.sh` writes UCI changes through rpcd's
  file-exec permission; `AOD311NK-reboot.sh` is a safe no-op stub.

## Building

Clone into an OpenWrt buildroot and build:

```sh
git clone -b aod311nk https://github.com/Rohith-Pillalamarri/luci-app-jodu5174x-status.git package/luci-app-AOD311NK-status
make menuconfig   # enable LuCI -> Applications -> luci-app-AOD311NK-status
make package/luci-app-AOD311NK-status/compile V=s
```

## Licence

MIT — see [LICENSE](LICENSE). The upstream project is by
`anishthevictorious`; this fork contains the AOD311NK (Nokia 5G32-A) port.
