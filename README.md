# p2p-port-forward

A lightweight Unraid User Script that keeps a NAT-PMP port forward open for a torrent client (such as qBittorrent) running behind Unraid's built-in WireGuard VPN. Tested with ProtonVPN and `linuxserver/qbittorrent`. No Gluetun or custom VPN containers required, and nothing gets installed in your container.

Maintained by [sombreserotonin](https://github.com/sombreserotonin), with thanks to [the-ephus](https://github.com/the-ephus) for the original guide and script. Issues and pull requests are welcome.

---

## Features

- Requests a forwarded port from your VPN over NAT-PMP every 45 seconds, and tries again after 5 seconds if that fails
- Sets qBittorrent's listening port to the forwarded port, and adds the firewall rules that send incoming traffic to it, whenever the port changes
- Can run a command of your choice to set the port in [another torrent client](#another-torrent-client), such as Transmission
- Installs nothing in the container, so it works with any Docker image
- Shows an Unraid notification when the port has been down for 10 minutes, and another when it works again
- Waits for Docker and the container if they aren't running, instead of giving up
- Only one copy runs at a time, so an array restart can't start a duplicate
- Timeouts on every Docker call, so a stuck request can't stall the loop
- Checks both the TCP and the UDP mapping
- Logs only what changes, keeps its log in RAM and clears it once it passes 5 MB

---

## Requirements

- **ProtonVPN paid plan** (or another VPN that supports NAT-PMP port forwarding)
- **qBittorrent** in any Docker image, such as `linuxserver/qbittorrent`, or [another torrent client](#another-torrent-client) that has a command to set its port
- **User Scripts** plugin
- **Unraid 7.4 or later**. See [Tested versions](#tested-versions) for the releases it has been tested on.

---

## Setup

### Step 1: Get a WireGuard config from ProtonVPN

1. Log in to your ProtonVPN account on the web.
2. Go to **Downloads** > **WireGuard configuration**.
3. Choose a **P2P-enabled server** and turn **NAT-PMP** on. Leave **Moderate NAT** off, because [Proton's guide](https://protonvpn.com/support/port-forwarding-manual-setup/) says the two can't be used together.
4. Download the `.conf` file.

### Step 2: Import it into Unraid

1. Go to **Settings** > **VPN Manager** and click **Import Tunnel**.
2. Upload the `.conf` file.
3. Switch to **Advanced** view and rename the tunnel's **Local name** and the **Peer name**. They only accept letters, digits, spaces, `-` and `_`, and the import fills them from the comment lines in Proton's file (for example `FI#59`), so **Apply** stays greyed out until both are renamed.
4. Note the **Local tunnel network pool** (for example `10.2.0.0`), but don't change it. The same address with `1` as its last number (`10.2.0.1`) is `WGTUNNEL` in the script.
5. Click **Apply**, set the tunnel to **Active** and turn on **Autostart**.

### Step 3: Put the torrent container on the tunnel

1. In the **Docker** tab, edit your torrent container.
2. Set **Network Type** to `Custom: wg0` (or your tunnel's name). Keep the torrent port mapped as `6881` (or match `LISTENING_PORT` in the script).
3. Switch to **Advanced View** and add `--dns=10.2.0.1` to **Extra Parameters**. The import leaves out the `DNS` line of Proton's file, so without this the container's DNS lookups go to your normal DNS server outside the tunnel. `10.2.0.1` is Proton's DNS server inside the tunnel. Unraid's guide has the same step: https://docs.unraid.net/unraid-os/system-administration/secure-your-server/secure-your-outgoing-comms/. Then click **Apply**.
4. In qBittorrent, go to **Options** > **Connection** and untick **Use UPnP / NAT-PMP port forwarding from my router**. Don't set the listening port: the script changes it itself.
5. Still in **Options**, go to **WebUI**, tick **Bypass authentication for clients on localhost** and click **Save**. The script uses this to set the listening port.

### Step 4: Add the script

1. Go to **Plugins** > **User Scripts** and click **Add New Script** (for example `p2p-port-forward`).
2. Paste in the contents of [`p2p-port-forward-script.sh`](p2p-port-forward-script.sh).
3. Adjust the settings at the top. They look like `CONTAINER="${CONTAINER:-qbittorrent}"`: change the part after `:-`.

    | Setting | Default | What it is |
    |---|---|---|
    | `CONTAINER` | `qbittorrent` | The exact name of your torrent container |
    | `LISTENING_PORT` | `6881` | The torrent port mapped in the Docker tab |
    | `WEBUI_PORT` | `8080` | qBittorrent's WebUI port inside the container |
    | `PORT_COMMAND` | empty | Only for [another torrent client](#another-torrent-client) |
    | `WGTUNNEL` | `10.2.0.1` | The address from [Step 2](#step-2-import-it-into-unraid) |
    | `INTERVAL` | `45` | Seconds between renewals. Keep it below 60: Proton's mappings last 60 seconds and must be renewed before then |
    | `NOTIFY_AFTER` | `10` | Minutes the port has to be down before you get an Unraid notification, or `0` for never. A stopped container doesn't count |
    | `LOGFILE` | `/var/log/natpmp_forward.log` | `/var/log` is in RAM. Avoid logging to the USB flash drive |
    | `LOG_MAX_BYTES` | `5000000` | The log is cleared once it gets bigger than this |

    The script checks these settings when it starts and stops with an `ERROR:` line if one is invalid. If you start it from a shell instead of User Scripts, you can also pass them as environment variables.

    To forward ports for two containers, add a second User Script with a different `CONTAINER`, `LISTENING_PORT` and `LOGFILE`. Give it a name that doesn't start with the first one's name (`transmission-port-forward`, not `p2p-port-forward-2`): User Scripts' **Abort Script** also stops every script whose name starts with the one you abort.

4. Click **Save Changes**. Then set the schedule to **At First Array Start Only** and click **Apply** at the bottom of the page. The script keeps running while the array is stopped, so starting it once after each reboot is enough.
5. Click **Run In Background** to start it now.

### Another torrent client

Set `PORT_COMMAND` to a command that sets your client's listening port. The script runs it on the Unraid server, with the forwarded port in place of `%PORT%`, each time the port changes or the container restarts, and gives it 45 seconds. Replace the whole line and put the command in single quotes, so that it can contain double quotes. For Transmission, for example:

```bash
CONTAINER="${CONTAINER:-transmission}"
PORT_COMMAND='docker exec transmission transmission-remote -p %PORT%'
```

If Transmission has a login, add `-n user:password` before `-p`.

The script then doesn't use qBittorrent's WebUI, so skip the qBittorrent settings in Step 3, but do turn off UPnP and NAT-PMP port forwarding in your client.

---

## Verifying

1. Watch the log with **Show Log** in User Scripts, or:

    ```bash
    tail -f /var/log/natpmp_forward.log
    ```

2. Within a few seconds you should see:

    ```
    2026-12-22 14:26:01 p2p-port-forward v1.0.0 started for container 'qbittorrent'
    2026-12-22 14:26:01 Unraid 7.4.1, Docker 29.8.2, iptables v1.8.13 (legacy)
    2026-12-22 14:26:01 VPN port 54321 is open. Firewall rules set: 6881 to 172.31.200.2:54321
    2026-12-22 14:26:01 qBittorrent's listening port changed from 6881 to 54321
    2026-12-22 14:26:01 qBittorrent's connection status: firewalled
    ```

    After that, the log only gets a new line when something changes.

3. Within about five minutes, the log should say `qBittorrent's connection status: connected`, and qBittorrent's status bar should change from an orange flame (firewalled) to a green globe (connectable).

---

## Troubleshooting

| Log message | Meaning |
|---|---|
| `WARNING: Not tested on Unraid ...` | This Unraid release is newer than the newest one in [Tested versions](#tested-versions), or is a beta or release candidate. The script keeps running; check that your torrent client turns connectable, and report the result in an issue either way. |
| `WARNING: Unraid ... is not supported` | The script needs Unraid 7.4 or later. It keeps running, but update Unraid. |
| `ERROR: ...` | The script can't start. The line says why, usually an invalid setting at the top of the script. Fix it and run the script again. |
| `Docker is not running. Waiting for it to start.` | Normal while the array is stopped and when it starts, because User Scripts starts the script before Docker. |
| `Container 'qbittorrent' is not running.` | The container is stopped or restarting. The script keeps checking. |
| `Container 'qbittorrent' not found. Check CONTAINER.` | `CONTAINER` doesn't match any name in the list it prints. You can also see this for a moment while the container is being updated. |
| `Could not find the IP address of '...'` | The container has no network of its own, usually because its Network Type is `Host`. Use `Custom: wg0`. |
| `No answer from the VPN gateway at ...` | Check that the tunnel is active, `WGTUNNEL` is correct, the container's Network Type is `Custom: wg0`, the server supports P2P and NAT-PMP was turned on in the config. If the container is on more than one Docker network, `wg0` has to be its default gateway. |
| `The VPN gateway refused to open a port` | Check that the server supports P2P and NAT-PMP was turned on in the config. |
| `The VPN gave different ports for TCP and UDP` | Torrent clients use one port for both, so the script keeps asking until they match. |
| `Could not add the firewall rules.` | `iptables` failed. Its error is on the same line. |
| `qBittorrent's WebUI doesn't answer on port ...` | Check `WEBUI_PORT`, and untick **Use HTTPS instead of HTTP** in qBittorrent's WebUI settings: the script uses plain HTTP, and only inside the container. |
| `qBittorrent refused access to its settings.` | Tick **Bypass authentication for clients on localhost** in qBittorrent's WebUI settings. |
| `Could not set qBittorrent's listening port.` | qBittorrent rejected the change. The script tries again every 5 seconds. |
| `PORT_COMMAND failed.` | The command's output is on the same line. If there's none, it may have taken longer than 45 seconds. To test it, run it in Unraid's terminal with a port number in place of `%PORT%`. |
| `Another copy is already running. Exiting.` | The first copy keeps working, but User Scripts no longer shows its **Abort Script** button. This happens when the array is stopped and started with the schedule on **At Startup of Array**: use **At First Array Start Only** instead. To stop the first copy, run `pkill -f tmpScripts/p2p-port-forward/script` in Unraid's terminal, with your script's name in place of `p2p-port-forward`. |

---

## How the forwarding works

The script asks Proton for a port with NAT-PMP. It sends the request from the server but inside the container's network (with `nsenter`), so it goes through the tunnel and the container needs no extra software.

Proton gives you a public port (for example 54321) and sends incoming traffic for it to port `LISTENING_PORT` (6881) on the tunnel address. Three things are needed for it to reach qBittorrent:

1. qBittorrent must listen on 54321, because that's the port it tells peers to connect to.
2. Docker's port mapping sends 6881 to the container's 6881, so the script adds its own rule ahead of it that sends 6881 to the container's 54321.
3. Docker drops traffic to container ports it didn't publish, so the script allows 54321 in the `DOCKER-USER` chain.

The script's rules are tagged with the comment `p2p-port-forward:<container>` and replaced when the port or the container's IP changes. Docker's own rules are not changed. To see them:

```bash
iptables -t nat -S DOCKER | grep p2p-port-forward; iptables -S DOCKER-USER | grep p2p-port-forward
```

The script removes its rules within a second of being aborted or stopped, and within one `INTERVAL` of the container or Docker stopping, because a stopped container's IP address can be given to another container. (A small watcher process does the cleanup, because User Scripts' **Abort Script** ends the script with `kill -9`, which the script itself can't react to.) To remove them by hand:

```bash
iptables -t nat -S DOCKER | grep -F '"p2p-port-forward:qbittorrent"' | sed 's/^-A/-D/' | xargs -r -L1 iptables -t nat
iptables -S DOCKER-USER | grep -F '"p2p-port-forward:qbittorrent"' | sed 's/^-A/-D/' | xargs -r -L1 iptables
```

Replace `qbittorrent` with your `CONTAINER` name. `iptables -S` prints the comment in double quotes, so matching the closing quote too leaves the rules of other copies of the script (such as `qbittorrent2`) in place.

---

## Tested versions

The script depends on how Unraid's Docker sets up its firewall chains: v0.4.0 added a `DOCKER-USER` rule because without it Docker dropped the incoming connections ([#9](https://github.com/sombreserotonin/p2p-port-forward/issues/9)). So it has been tested on these versions, and it warns (in the log and as an Unraid notification) when it starts on an Unraid release below 7.4, newer than `TESTED_UNRAID`, or a beta or release candidate:

| Component | Tested version |
|---|---|
| Unraid | 7.4.0 and 7.4.1 (Docker 29.8.2, iptables 1.8.13 legacy) |
| qBittorrent image | `lscr.io/linuxserver/qbittorrent:5.3.1_v2.1.3-ls491` |
| VPN | ProtonVPN WireGuard config with NAT-PMP |

To keep a working setup working, set the container's **Repository** to a tested tag instead of `latest`, and update Unraid and the image when a new combination has been confirmed. If it works for you on another release, open an issue with the version line from the start of the log so it can be added. Until then, you can set `TESTED_UNRAID` to your release (for example `7.5.0`) to stop the warning. Betas and release candidates always warn.

---

## Compared with Gluetun

This script works with Unraid's **VPN Manager**, which connects the Unraid server itself to your VPN provider and lets containers on `Custom: wg0` use that connection. Container VPNs such as Gluetun connect only the containers that share Gluetun's network to the provider. What that means for security:

| | VPN Manager + this script | Gluetun |
|---|---|---|
| Where the tunnel runs | On the Unraid host (`wg0`), shared by every container on `Custom: wg0` | Inside the Gluetun container; qBittorrent shares its network |
| If the tunnel drops | Containers on `wg0` lose internet access (Unraid's routing kill switch) | Gluetun's firewall blocks internet traffic outside the tunnel |
| DNS lookups | Go through the tunnel with the `--dns` setting from [Step 3](#step-3-put-the-torrent-container-on-the-tunnel); without it, to your normal DNS server outside the tunnel | Go through the tunnel |
| Your LAN and the Unraid server | qBittorrent can reach your LAN and the Unraid web UI, SSH and SMB | Your LAN is blocked unless you allow it; the Unraid host stays reachable on its Docker bridge address |
| Traffic arriving through the tunnel | `wg0` has no firewall of its own; ports published by Docker answer on the tunnel address | Only the forwarded port is opened |

So with VPN Manager, the torrent client sits next to your server and LAN.

---

## Remote access is a different tunnel

The tunnel this script uses is an outgoing VPN for containers. It is not a way to reach your server from outside, and the forwarded port should only ever reach qBittorrent. Unraid's docs say: "Never expose the WebGUI directly to the internet. Instead, use secure remote access solutions: Tailscale is a recommended option" (https://docs.unraid.net/unraid-os/system-administration/secure-your-server/security-fundamentals/). The options:

- **Tailscale**, an official plugin in Unraid's **Apps** tab: needs no port opened on your router, and can share single containers instead of the whole server. https://docs.unraid.net/unraid-os/system-administration/secure-your-server/tailscale/ and https://tailscale.com/docs/integrations/unraid
- **VPN Manager's "Remote access to server" or "Remote access to LAN"**: a separate tunnel with its own peers. It needs a UDP port forwarded from your router to the server, and every peer can reach the web UI, SSH and shares like a device on your LAN ("VPN access is similar to physical network access, so only authorize trusted devices", https://docs.unraid.net/unraid-os/system-administration/secure-your-server/wireguard/).
- **Your router's own VPN server**, if it has one: the open port and the VPN endpoint stay on the router instead of the server.

---

## Upgrading from an earlier version

1. In User Scripts, edit the script, paste the new version over the old one, set your own values at the top again and save.
2. Change the schedule from **At Startup of Array** to **At First Array Start Only** and click **Apply**.
3. Coming from v0.3.1 or earlier: in qBittorrent, tick **Options** > **WebUI** > **Bypass authentication for clients on localhost** and click **Save**.
4. Click **Abort Script**, wait a few seconds for the old version to remove its firewall rules, then click **Run In Background**. If there's no **Abort Script** button although the script is running, see `Another copy is already running` under [Troubleshooting](#troubleshooting).

If you copy your old settings across, `LOG_RETENTION_DAY` (v0.2.0) is now `LOG_MAX_BYTES`, and `TESTED_UNRAID` (v0.5.0) takes one release instead of a list. The `natpmpc` that older versions installed in the container isn't used any more, and disappears with the container's next update.

---

## Changelog

### v1.0.0

- Nothing is installed in the container any more: the script sends the NAT-PMP requests itself. So any image works, not only Alpine-based ones, and there's no `natpmpc` install left to fail ([#10](https://github.com/sombreserotonin/p2p-port-forward/issues/10)).
- Works with other torrent clients, such as Transmission. New setting: `PORT_COMMAND`.
- Shows an Unraid notification when the port has been down for 10 minutes, and another when it works again. New setting: `NOTIFY_AFTER`.
- A failed renewal is tried again after 5 seconds instead of 45, so a VPN dropout of a few seconds no longer loses the port.
- Each renewal uses about a fifth of the CPU time it did.
- The log has timestamps, only gets a line when something changes, and shows qBittorrent's own connection status.
- Forwards to the right address when the container is on more than one Docker network.
- Waits for Docker when the array starts, instead of always waiting a minute.
- `TESTED_UNRAID` is now only the newest tested release instead of a list.
- README: the schedule is now **At First Array Start Only**. With **At Startup of Array**, stopping and starting the array made User Scripts lose the **Abort Script** button of the running script.

### v0.5.0

Thanks to [luuvasara](https://github.com/luuvasara) for this release ([#17](https://github.com/sombreserotonin/p2p-port-forward/pull/17)).

- Removes its firewall rules when it is aborted (including with User Scripts' Abort button), and while the container is stopped or being recreated, so a new container that gets the same IP address doesn't receive the forwarded traffic.
- Removes rules left over from an earlier run (or from v0.4.0) when it starts.
- Deletes its rules by their full rule instead of by line number, so two copies of the script (one per container) clearing at the same moment can't delete each other's rules or Docker's.
- Requires Unraid 7.4 or later. Logs the Unraid, Docker and iptables versions at start, and shows a warning notification on releases below 7.4, on releases newer than the newest tested one, and on betas and release candidates. New setting: `TESTED_UNRAID`.
- README: the `--dns` step, VPN Manager's name rules, tested versions, a short comparison with Gluetun, and remote access options.

### v0.4.0

Fixes qBittorrent staying firewalled even though the log shows a mapped port ([#6](https://github.com/sombreserotonin/p2p-port-forward/issues/6), [#9](https://github.com/sombreserotonin/p2p-port-forward/issues/9)). Thanks to [peglah](https://github.com/peglah) for pointing to the iptables approach.

- qBittorrent's listening port is set to the forwarded port through the WebUI API. New setting: `WEBUI_PORT`.
- Incoming traffic on `LISTENING_PORT` is sent to the forwarded port in the container, and allowed past Docker's firewall.
- `curl` is installed in the container alongside `natpmpc` if it's missing.

### v0.3.1

Thanks to [gautamk](https://github.com/gautamk) for the ideas in this release ([#7](https://github.com/sombreserotonin/p2p-port-forward/pull/7)).

- Settings are checked at startup, with a clear `ERROR:` if one is invalid.
- Settings can be overridden with environment variables.
- One copy can run per container, so two containers can each have their own script.
- Clearer messages when the container doesn't exist (lists the running containers), isn't Alpine-based, or the `natpmpc` install fails.
- A timed-out `natpmpc` request is now logged as a timeout instead of empty output.

### v0.3.0

- `natpmpc` is checked every loop and reinstalled if missing, so port forwarding survives container image updates.
- Log rotation fixed: the log is cleared once it passes `LOG_MAX_BYTES`. The old age-based check never ran, so the log grew until reboot. `LOG_RETENTION_DAY` has been removed.
- Waits for the container instead of exiting if it isn't running at startup.
- Only one copy can run at a time; aborting the script releases the lock immediately.
- Timeouts on all Docker calls.
- Both the TCP and the UDP mapping are checked.

### v0.2.0

- Initial release by the-ephus.

---

## License

GPL-3.0. See [LICENSE](LICENSE).
