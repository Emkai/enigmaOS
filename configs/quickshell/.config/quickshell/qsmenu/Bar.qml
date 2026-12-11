// Bar.qml — native quickshell top bar, styled after the "Custom Arch dmenu
// launcher" design (claude.ai/design). waybar is parked (removed from
// autostart, config kept) while this bar is evaluated as its replacement;
// barTopMargin is 0 so this bar sits flush at the top. Bump it back up to
// waybar's old height (18) if waybar is re-enabled alongside it.
//
// Data sources are native Quickshell services where available (Hyprland
// workspaces/keyboard, Pipewire volume, UPower battery, Bluez, NetworkManager
// via Quickshell.Networking) and fall back to the project's existing
// scripts/src/vpn.sh / nmcli one-liners for things those services don't
// expose (VPN interface details, link/gateway/dns info).

import QtQuick
import QtQuick.Controls
import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import Quickshell.Hyprland
import Quickshell.Services.Pipewire
import Quickshell.Services.UPower
import Quickshell.Bluetooth
import Quickshell.Networking

Scope {
    id: root

    readonly property int barHeight: 34
    readonly property int barTopMargin: 0 // waybar is parked; bump to 18 if it's re-enabled alongside this bar
    readonly property int dropdownTopMargin: barTopMargin + barHeight

    readonly property color bg: "#000000"
    readonly property color textBright: "#f2f5f8"
    readonly property color textDefault: "#c7cdd6"
    readonly property color textDim: "#98a1ac"
    readonly property color textDimmer: "#6b7480"
    readonly property color textFaint: "#545c68"
    readonly property color hairline: "#232b36"
    readonly property color accent: Theme.accentColor
    readonly property color hoverBg: Qt.rgba(accent.r, accent.g, accent.b, 0.10)
    readonly property color dueLate: "#e2707a" // deadline already gone
    readonly property color dueSoon: "#d9a55c" // deadline lands today
    readonly property color cardBg: "#141619"
    readonly property color cardBorder: "#262a31"
    readonly property color divider: "#1f2329"
    readonly property color track: "#23272e"
    readonly property color ok: "#7fcf8e"
    readonly property color okBg: Qt.rgba(0.30, 0.65, 0.40, 0.16)

    readonly property string repoScripts: Quickshell.env("HOME") + "/src/enigmaOS/scripts"

    property date now: new Date()
    Timer { interval: 1000; running: true; repeat: true; onTriggered: root.now = new Date() }

    function pad2(n) { return String(n).padStart(2, "0"); }

    function isoWeek(d) {
        const t = new Date(Date.UTC(d.getFullYear(), d.getMonth(), d.getDate()));
        t.setUTCDate(t.getUTCDate() + 4 - (t.getUTCDay() || 7));
        const y0 = new Date(Date.UTC(t.getUTCFullYear(), 0, 1));
        return Math.ceil(((t - y0) / 86400000 + 1) / 7);
    }

    readonly property var monthNames: ["January", "February", "March", "April", "May", "June",
        "July", "August", "September", "October", "November", "December"]

    readonly property var dayNames: ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]

    property int calOffset: 0
    readonly property date calShown: new Date(now.getFullYear(), now.getMonth() + calOffset, 1)

    function calendarWeeks(shown, today, dueDays) {
        const y = shown.getFullYear(), m = shown.getMonth();
        const lead = (shown.getDay() + 6) % 7;
        const n = Math.ceil((lead + new Date(y, m + 1, 0).getDate()) / 7);
        const weeks = [];
        for (let w = 0; w < n; w++) {
            const days = [];
            let current = false;
            for (let i = 0; i < 7; i++) {
                const d = new Date(y, m, 1 - lead + w * 7 + i);
                const isToday = d.toDateString() === today.toDateString();
                current = current || isToday;
                const key = d.getFullYear() + "-" + pad2(d.getMonth() + 1) + "-" + pad2(d.getDate());
                days.push({ t: d.getDate(), out: d.getMonth() !== m, weekend: i >= 5, today: isToday, due: dueDays[key] || "" });
            }
            weeks.push({ wk: isoWeek(new Date(y, m, 1 - lead + w * 7)), current: current, days: days });
        }
        return weeks;
    }

    // ---- CPU usage: delta over /proc/stat every 2s ----
    property var _prevCpuSample: null
    property real cpuPct: 0

    Timer { interval: 2000; running: true; repeat: true; triggeredOnStart: true; onTriggered: cpuStatProc.running = true }

    Process {
        id: cpuStatProc
        command: ["sh", "-c", "head -n1 /proc/stat"]
        stdout: StdioCollector {
            id: cpuStatCollector
            onStreamFinished: {
                const parts = cpuStatCollector.text.trim().split(/\s+/).slice(1).map(Number);
                if (parts.length < 5)
                    return;
                const idle = parts[3] + parts[4];
                const total = parts.reduce((a, b) => a + b, 0);
                if (root._prevCpuSample) {
                    const dIdle = idle - root._prevCpuSample.idle;
                    const dTotal = total - root._prevCpuSample.total;
                    if (dTotal > 0)
                        root.cpuPct = Math.max(0, Math.min(100, 100 * (1 - dIdle / dTotal)));
                }
                root._prevCpuSample = { idle: idle, total: total };
            }
        }
    }

    // ---- Fans, RAPL power meters and NVIDIA GPU power, every 2s ----
    property var fans: []
    property var temps: []
    readonly property var _tempNames: [
        ["coretemp|Package id 0", "CPU"], ["dell_ddv|Video", "GPU"], ["dell_ddv|SODIMM", "RAM"],
        ["nvme|Composite", "SSD"], ["iwlwifi|", "Wi-Fi"], ["BAT0|temp", "Battery"], ["dell_ddv|Ambient", "Ambient"]
    ]
    property var raplWatts: ({})
    property var _prevRapl: ({})
    property var nvidiaWatts: null
    property bool nvidiaPoll: false
    property string platformProfile: ""
    property string cpuEpp: ""
    property string turbo: ""
    property var fanChoices: []
    property var eppChoices: []

    function powerPreset(p) {
        if (p === PowerProfile.Performance)
            return { fan: "performance", epp: "balance_performance", turbo: "on" };
        if (p === PowerProfile.PowerSaver)
            return { fan: "quiet", epp: "power", turbo: "off" };
        return { fan: "balanced", epp: "balance_power", turbo: "on" };
    }

    readonly property bool powerCustom: {
        if (platformProfile === "" || cpuEpp === "" || turbo === "")
            return false;
        const want = powerPreset(PowerProfiles.profile);
        return platformProfile !== want.fan || cpuEpp !== want.epp || turbo !== want.turbo;
    }

    function setPower(fan, epp, turbo) {
        powerWriteProc.command = ["sh", "-c", `
if [ -n "$1" ]; then echo "$1" > /sys/firmware/acpi/platform_profile || exit 1; fi
if [ -n "$2" ]; then for f in /sys/devices/system/cpu/cpu*/cpufreq/energy_performance_preference; do echo "$2" > $f || exit 1; done; fi
if [ -n "$3" ]; then echo "$3" > /sys/devices/system/cpu/intel_pstate/no_turbo || exit 1; fi`, "sh", fan, epp, turbo === "" ? "" : (turbo === "on" ? "0" : "1")];
        powerWriteProc.running = true;
    }

    function applyProfile(p) {
        PowerProfiles.profile = p;
        const want = powerPreset(p);
        setPower(want.fan, want.epp, want.turbo);
    }

    property string powerError: ""

    Process {
        id: powerWriteProc
        stderr: StdioCollector { id: powerWriteErr }
        onExited: code => {
            root.powerError = code === 0 ? "" : (powerWriteErr.text.includes("ermission") ? "no write access: run stages/16-power.sh" : "write failed: " + powerWriteErr.text.trim().split("\n").pop());
            sensorProc.running = true;
        }
    }

    function fmtWatts(w) { return w == null ? "" : w.toFixed(1) + " W"; }
    function fmtNum(w) { return w == null ? "" : w.toFixed(1); }

    Timer { interval: 2000; running: true; repeat: true; triggeredOnStart: true; onTriggered: sensorProc.running = true }

    Process {
        id: sensorProc
        command: ["bash", "-c", `
for h in /sys/class/hwmon/hwmon*; do
  [ "$(cat $h/name)" = dell_ddv ] && ddv=$h
  [ "$(cat $h/name)" = dell_smm ] && smm=$h
  for t in $h/temp*_input; do
    [ -e "$t" ] && echo "temp|$(cat $h/name)|$(cat \${t%_input}_label 2>/dev/null)|$(cat $t)"
  done
done
for f in $smm/fan*_input; do
  [ -e "$f" ] || continue
  n=$(basename \${f%_input})
  l=$(cat $smm/\${n}_label 2>/dev/null || cat $ddv/\${n}_label 2>/dev/null || echo "fan \${n#fan}")
  echo "fan|$l|$(cat $f)|$(cat $smm/\${n}_target 2>/dev/null)|$(cat $smm/\${n}_max 2>/dev/null)"
done
c=/sys/devices/system/cpu
echo "prof|$(cat /sys/firmware/acpi/platform_profile 2>/dev/null)|$(cat $c/cpu0/cpufreq/energy_performance_preference 2>/dev/null)|$(cat $c/intel_pstate/no_turbo 2>/dev/null)|$(cat /sys/firmware/acpi/platform_profile_choices 2>/dev/null)|$(cat $c/cpu0/cpufreq/energy_performance_available_preferences 2>/dev/null)"
for d in /sys/class/powercap/intel-rapl:*; do
  [ -r $d/energy_uj ] && echo "rapl|$(cat $d/name)|$(cat $d/energy_uj)|$(cat $d/max_energy_range_uj)"
done
for d in /sys/bus/pci/devices/*; do
  [ "$(cat $d/vendor)" = 0x10de ] && [[ $(cat $d/class) == 0x03* ]] || continue
  if [ "$1" = 1 ] && [ "$(cat $d/power/runtime_status)" = active ]; then
    echo "gpu|$(nvidia-smi --query-gpu=power.draw --format=csv,noheader,nounits | head -n1)"
  else
    echo "gpu|asleep"
  fi
done`, "bash", root.nvidiaPoll ? "1" : "0"]
        stdout: StdioCollector {
            id: sensorCollector
            onStreamFinished: {
                const now = Date.now();
                const fans = [];
                const temps = {};
                const watts = {};
                const prev = {};
                let gpu = null;
                for (const line of sensorCollector.text.split("\n")) {
                    const p = line.split("|");
                    if (p[0] === "temp") {
                        const key = p[1].replace(/_\d+$/, "") + "|" + p[2];
                        temps[key] = Math.max(temps[key] ?? -Infinity, Number(p[3]) / 1000);
                    } else if (p[0] === "fan")
                        fans.push({ label: p[1], rpm: Number(p[2]), target: Number(p[3]), max: Number(p[4]) || 0 });
                    else if (p[0] === "prof") {
                        root.platformProfile = p[1];
                        root.cpuEpp = p[2];
                        root.turbo = p[3] === "" ? "" : (p[3] === "1" ? "off" : "on");
                        root.fanChoices = p[4].trim().split(/\s+/).filter(x => x);
                        root.eppChoices = p[5].trim().split(/\s+/).filter(x => x && x !== "default");
                    }
                    else if (p[0] === "rapl") {
                        const e = Number(p[2]);
                        prev[p[1]] = { e: e, t: now };
                        const last = root._prevRapl[p[1]];
                        if (last && now > last.t) {
                            const dE = e >= last.e ? e - last.e : e + Number(p[3]) - last.e;
                            watts[p[1]] = dE / (now - last.t) / 1000;
                        }
                    } else if (p[0] === "gpu")
                        gpu = p[1] === "asleep" ? -1 : (isNaN(Number(p[1])) ? null : Number(p[1]));
                }
                root.fans = fans;
                root.temps = root._tempNames.filter(n => temps[n[0]] !== undefined).map(n => ({ label: n[1], c: temps[n[0]] }));
                root.raplWatts = watts;
                root._prevRapl = prev;
                root.nvidiaWatts = gpu;
            }
        }
    }

    // ---- RAM usage: MemTotal - MemAvailable, every 2s ----
    property real ramGiB: 0

    Timer { interval: 2000; running: true; repeat: true; triggeredOnStart: true; onTriggered: memInfoProc.running = true }

    Process {
        id: memInfoProc
        command: ["sh", "-c", "grep -E 'MemTotal|MemAvailable' /proc/meminfo"]
        stdout: StdioCollector {
            id: memInfoCollector
            onStreamFinished: {
                let total = 0, avail = 0;
                for (const line of memInfoCollector.text.split("\n")) {
                    const m = line.match(/(\d+)/);
                    if (!m) continue;
                    if (line.startsWith("MemTotal")) total = Number(m[1]);
                    else if (line.startsWith("MemAvailable")) avail = Number(m[1]);
                }
                root.ramGiB = (total - avail) / 1048576;
            }
        }
    }

    // ---- Top processes (fetched only while their dropdown is open) ----
    property var topCpuList: []
    property var topRamList: []
    readonly property real topCpuMax: Math.max(100, topCpuList.length ? topCpuList[0].v : 0)
    readonly property real topRamMax: Math.max(1, topRamList.length ? topRamList[0].mib : 0)

    Process {
        id: topCpuProc
        command: ["bash", "-c", `ps -eo pcpu=,comm= | awk '{p=$1; $1=""; n=substr($0,2); a[n]+=p; c[n]++} END{for(n in a) printf "%.1f %d %s\\n", a[n], c[n], n}' | sort -rn -k1 | head -n 8`]
        stdout: StdioCollector {
            id: topCpuCollector
            onStreamFinished: {
                const out = [];
                for (const line of topCpuCollector.text.split("\n")) {
                    const t = line.trim();
                    if (!t) continue;
                    const m = t.match(/^(\S+) (\d+) (.+)$/);
                    if (!m) continue;
                    const v = Number(m[1]);
                    out.push({ name: m[3], count: Number(m[2]), v: v, pct: (v >= 100 ? Math.round(v) : v.toFixed(1)) + "%" });
                }
                root.topCpuList = out;
            }
        }
    }

    Process {
        id: topRamProc
        command: ["bash", "-c", `ps -eo rss=,comm= | awk '{r=$1; $1=""; n=substr($0,2); a[n]+=r; c[n]++} END{for(n in a) printf "%d %d %s\\n", a[n], c[n], n}' | sort -rn -k1 | head -n 8`]
        stdout: StdioCollector {
            id: topRamCollector
            onStreamFinished: {
                const out = [];
                for (const line of topRamCollector.text.split("\n")) {
                    const t = line.trim();
                    if (!t) continue;
                    const m = t.match(/^(\d+) (\d+) (.+)$/);
                    if (!m) continue;
                    const mib = Number(m[1]) / 1024;
                    out.push({ name: m[3], count: Number(m[2]), mib: mib, num: mib >= 1024 ? (mib / 1024).toFixed(1) : String(Math.round(mib)), unit: mib >= 1024 ? "GiB" : "MiB" });
                }
                root.topRamList = out;
            }
        }
    }

    // ---- VPN status (wireguard/tailscale/openvpn), via scripts/src/vpn.sh ----
    property var vpnEntries: []

    Timer { interval: 5000; running: true; repeat: true; triggeredOnStart: true; onTriggered: vpnProc.running = true }

    Process {
        id: vpnProc
        command: ["bash", "-c", `
            source "${root.repoScripts}/src/vpn.sh" 2>/dev/null
            if wireguard_connected 2>/dev/null; then
                ip -4 addr show type wireguard 2>/dev/null | awk '
                    /^[0-9]+:/ { iface = $2; sub(/:$/, "", iface) }
                    /inet /    { print "WG\\t" iface "\\t" $2 }
                '
            fi
            if tailscale_connected 2>/dev/null; then
                ip=$(tailscale ip -4 2>/dev/null | head -1)
                printf 'TS\\ttailscale\\t%s\\n' "\${ip:-connected}"
            fi
            if openvpn_connected 2>/dev/null; then
                printf 'OVPN\\topenvpn3\\tactive\\n'
            fi
        `]
        stdout: StdioCollector {
            id: vpnCollector
            onStreamFinished: {
                const out = [];
                for (const line of vpnCollector.text.split("\n")) {
                    const parts = line.split("\t");
                    if (parts.length < 3) continue;
                    out.push({ kind: parts[0], iface: parts[1], detail: parts[2] });
                }
                root.vpnEntries = out;
            }
        }
    }

    // ---- Docker containers ----
    property bool dockerAvailable: false
    property var dockerList: []
    property int dockerRunning: 0
    property var dockerBusy: ({})

    Timer { interval: 5000; running: true; repeat: true; triggeredOnStart: true; onTriggered: dockerProc.running = true }

    Process {
        id: dockerProc
        command: ["docker", "ps", "-a", "--format", "{{.ID}}\t{{.Names}}\t{{.State}}\t{{.Status}}\t{{.Image}}"]
        onExited: code => { if (code !== 0) root.dockerAvailable = false; }
        stdout: StdioCollector {
            id: dockerCollector
            onStreamFinished: {
                const out = [];
                for (const line of dockerCollector.text.split("\n")) {
                    const p = line.split("\t");
                    if (p.length < 5) continue;
                    out.push({ id: p[0], name: p[1], state: p[2], status: p[3], image: p[4], running: p[2] === "running" || p[2] === "restarting" || p[2] === "paused" });
                }
                out.sort((a, b) => (b.running - a.running) || a.name.localeCompare(b.name));
                root.dockerList = out;
                root.dockerRunning = out.filter(c => c.running).length;
                root.dockerAvailable = true;
            }
        }
    }

    function dockerAction(action, list) {
        if (!Array.isArray(list)) list = [list];
        if (list.length === 0) return;
        const busy = Object.assign({}, root.dockerBusy);
        for (const c of list) busy[c.id] = action;
        root.dockerBusy = busy;
        dockerActComp.createObject(root, { action: action, cids: list.map(c => c.id) });
    }

    Component {
        id: dockerActComp
        Process {
            id: act
            property string action
            property var cids: []
            command: ["docker", action].concat(cids)
            running: true
            onExited: {
                const busy = Object.assign({}, root.dockerBusy);
                for (const id of act.cids) delete busy[id];
                root.dockerBusy = busy;
                dockerProc.running = true;
                act.destroy();
            }
        }
    }

    // ---- Network details (ip/gateway/link + wifi list), via nmcli/ip ----
    property string netKind: "none" // "ethernet" | "wifi" | "none"
    property bool wifiRadio: true
    property var netWiredList: []
    property var netVpnList: []
    property var netWifiDevList: []
    property var netWifiList: []
    property string wifiExpandedSsid: ""
    property bool wifiExpandedNeedsPassword: false
    property bool wifiShowPassword: false

    Process {
        id: netProc
        command: ["bash", "-c", `
            conn_type=$(nmcli -t -f type,state,connection dev status 2>/dev/null | grep -E '^(wifi|ethernet):connected:' | head -n1 | cut -d: -f1)
            printf 'TYPE\\t%s\\n' "\${conn_type:-none}"
            printf 'RADIO\\t%s\\n' "$(nmcli radio wifi 2>/dev/null)"
            nmcli -t -f type,state,device dev status 2>/dev/null | grep -E '^ethernet:(connected|connecting)' | while IFS=: read -r _ state dev; do
                gw=$(ip -4 route list default dev "$dev" 2>/dev/null | awk '/via/{print $3; exit}')
                printf 'ETH\\t%s\\t%s\\t%s\\n' "$dev" "\${gw:-?}" "\${state%% *}"
                # One line per address; the kernel flags DHCP-leased addresses
                # "dynamic" (finite lease lifetime), statics are permanent.
                ip -4 -o addr show dev "$dev" scope global 2>/dev/null | awk '{
                    kind = "static"
                    for (i = 5; i <= NF; i++) if ($i == "dynamic") kind = "dhcp"
                    print "ETHADDR\\t" $2 "\\t" $4 "\\t" kind
                }'
            done
            nmcli -t -f type,state,device,connection dev status 2>/dev/null | grep '^wifi:connected:' | while IFS=: read -r _ _ dev conn; do
                ip4=$(ip -4 addr show "$dev" 2>/dev/null | awk '/inet /{print $2; exit}')
                gw=$(ip -4 route list default dev "$dev" 2>/dev/null | awk '/via/{print $3; exit}')
                printf 'WIFIDEV\\t%s\\t%s\\t%s\\t%s\\n' "$dev" "\${ip4:-?}" "\${gw:-?}" "$conn"
            done
            # VPN tunnels: wireguard interfaces plus tun (tailscale/openvpn)
            for t in wireguard tun; do
                ip -o link show type "$t" up 2>/dev/null | awk -F': ' '{print $2}'
            done | while read -r dev; do
                ip4=$(ip -4 addr show "$dev" 2>/dev/null | awk '/inet /{print $2; exit}')
                routes=$(ip -4 route list dev "$dev" 2>/dev/null | awk '{print $1}' | paste -sd ',' - | sed 's/,/, /g')
                printf 'VPN\\t%s\\t%s\\t%s\\n' "$dev" "\${ip4:-?}" "\${routes:--}"
            done
            nmcli -t -f active,ssid,signal,security dev wifi 2>/dev/null | while IFS=: read -r active ssid signal sec; do
                [[ -z "$ssid" ]] && continue
                printf 'WIFI\\t%s\\t%s\\t%s\\t%s\\n' "$active" "$ssid" "$signal" "\${sec:-open}"
            done
            nmcli -t -f name,type connection show 2>/dev/null | awk -F: '$2=="802-11-wireless"{print "SAVED\\t"$1}'
        `]
        stdout: StdioCollector {
            id: netCollector
            onStreamFinished: {
                let kind = "none";
                const wired = [];
                const vpn = [];
                const wifiDevs = [];
                const wifi = [];
                const saved = new Set();
                for (const line of netCollector.text.split("\n")) {
                    const p = line.split("\t");
                    if (p[0] === "SAVED") saved.add(p[1]);
                }
                for (const line of netCollector.text.split("\n")) {
                    const p = line.split("\t");
                    if (p[0] === "TYPE") kind = p[1];
                    else if (p[0] === "RADIO") root.wifiRadio = p[1] === "enabled";
                    else if (p[0] === "ETH") wired.push({ dev: p[1], gw: p[2], connecting: p[3] === "connecting", addrs: [] });
                    else if (p[0] === "ETHADDR") {
                        const w = wired.find(x => x.dev === p[1]);
                        if (w) w.addrs.push({ cidr: p[2], kind: p[3] });
                    }
                    else if (p[0] === "VPN") vpn.push({ dev: p[1], ip4: p[2], routes: p[3] });
                    else if (p[0] === "WIFIDEV") wifiDevs.push({ dev: p[1], ip4: p[2], gw: p[3], conn: p[4] });
                    else if (p[0] === "WIFI") wifi.push({ active: p[1] === "yes", ssid: p[2], signal: p[3], security: p[4], saved: saved.has(p[2]) });
                }
                root.netKind = kind;
                root.netWiredList = wired;
                root.netVpnList = vpn;
                root.netWifiDevList = wifiDevs;
                root.netWifiList = wifi.filter(w => w.active).concat(wifi.filter(w => !w.active));
            }
        }
    }

    // ---- Keyboard layout: hyprctl devices -j, refreshed on activelayout events ----
    property string kbLayout: "??"

    function refreshKeyboard() { kbDevicesProc.running = true; }

    Process {
        id: kbDevicesProc
        command: ["hyprctl", "devices", "-j"]
        stdout: StdioCollector {
            id: kbDevicesCollector
            onStreamFinished: {
                try {
                    const d = JSON.parse(kbDevicesCollector.text);
                    const kb = d.keyboards.find(k => k.main) || d.keyboards[0];
                    if (kb && kb.layout) {
                        const layouts = kb.layout.split(",");
                        root.kbLayout = (layouts[kb.active_layout_index] || layouts[0] || "??").trim().toUpperCase();
                    }
                } catch (e) {}
            }
        }
    }

    Component.onCompleted: refreshKeyboard()

    Connections {
        target: Hyprland
        function onRawEvent(event) {
            if (event.name === "activelayout")
                root.refreshKeyboard();
        }
    }

    // ---- Pipewire: keep default sink/source and every node's audio bound ----
    PwObjectTracker {
        objects: [Pipewire.defaultAudioSink, Pipewire.defaultAudioSource].concat(Pipewire.nodes.values)
    }

    function volumePct() {
        const sink = Pipewire.defaultAudioSink;
        return sink && sink.audio ? Math.round(sink.audio.volume * 100) : 0;
    }

    // ---- Reusable hover/open state for a bar segment + its dropdown ----
    component HoverState: Item {
        property bool open: false
        property bool hovering: false
        // Held open regardless of the pointer — set by a dropdown the user is
        // typing into, which would otherwise vanish the moment the pointer
        // drifted off it (see the todo dropdown's composer).
        property bool pinned: false
        Timer { id: closeTimer; interval: 150; onTriggered: if (!parent.hovering && !parent.pinned) parent.open = false }
        onPinnedChanged: if (!pinned && !hovering) closeTimer.restart()
        function enter() { hovering = true; open = true; }
        function leave() { hovering = false; closeTimer.restart(); }
    }

    // ---- Reusable dropdown popup window ----
    //
    // Width follows the content: the widest row's natural (un-elided) width,
    // clamped to [minWidth, maxWidth]. See naturalWidth() for how rows are
    // measured. A row that should widen the popup around it (device names,
    // SSIDs) sets an explicit implicitWidth built from its texts' implicitWidth
    // and fixed-width status columns — never from its own width, which follows
    // the popup and would loop, and never from a value that changes while the
    // popup is open (volume %, signal %), which would make it jitter.
    component Dropdown: PanelWindow {
        id: dd
        required property var barScreen
        required property var hover // HoverState driving this dropdown's open/close
        property int minWidth: 220
        property int maxWidth: Math.min(720, Math.round(screenWidth * 0.6))
        property string align: "right" // "left" | "right" | "center"
        // Dropdowns open on hover, so they don't grab keyboard focus by default
        // (that would steal it from whatever app the user is typing in just from
        // glancing at the bar). Set true only while a dropdown has an actual text
        // input the user asked to type into (e.g. the wifi password field).
        property bool wantsKeyboard: false
        default property alias content: col.data
        // barScreen is briefly null while a monitor is being unplugged; don't
        // spam TypeErrors from the size/position bindings during that window.
        readonly property int screenWidth: barScreen ? barScreen.width : 0

        screen: barScreen
        visible: hover.open
        color: "transparent"
        exclusionMode: ExclusionMode.Ignore
        WlrLayershell.layer: WlrLayer.Overlay
        WlrLayershell.namespace: "qsbar-dropdown"
        WlrLayershell.keyboardFocus: wantsKeyboard ? WlrKeyboardFocus.Exclusive : WlrKeyboardFocus.None
        anchors {
            top: true
            left: align !== "right"
            right: align === "right"
        }
        margins.top: root.dropdownTopMargin + 6
        margins.left: align === "center" ? Math.round((screenWidth - implicitWidth) / 2) : 12
        margins.right: 12
        implicitWidth: Math.max(minWidth, Math.min(maxWidth, contentWidth + 2 * col.x))
        implicitHeight: barScreen ? barScreen.height - margins.top - 12 : 0
        mask: Region { item: card }

        // Natural width of an item tree. Positioners (Row/Column/Grid/Flow) can't
        // report one: their implicitWidth is read-only and tracks their children's
        // *actual* widths, which already follow the popup — reading it would be
        // circular. So a Row sums its children, a Column takes its widest, and a
        // Grid/Flow is skipped (its cells are sized from the popup). Wrapping text
        // is skipped too: it adapts to the popup rather than sizing it. Anything
        // else reports its implicitWidth: a Text's is its full unelided width, an
        // Item's/Rectangle's is 0 unless set explicitly.
        function naturalWidth(item) {
            if (!item.visible)
                return 0;
            if (item instanceof Grid || item instanceof Flow)
                return 0;
            if (item instanceof Text && item.wrapMode !== Text.NoWrap)
                return 0;
            if (item instanceof Row) {
                let w = 0, n = 0;
                for (let i = 0; i < item.children.length; i++) {
                    if (!item.children[i].visible)
                        continue;
                    w += naturalWidth(item.children[i]);
                    n++;
                }
                return w + Math.max(0, n - 1) * item.spacing + item.leftPadding + item.rightPadding;
            }
            if (item instanceof Column) {
                let w = 0;
                for (let i = 0; i < item.children.length; i++)
                    w = Math.max(w, naturalWidth(item.children[i]));
                return w + item.leftPadding + item.rightPadding;
            }
            return item.implicitWidth;
        }

        readonly property int contentWidth: {
            let w = 0;
            for (let i = 0; i < col.children.length; i++)
                w = Math.max(w, naturalWidth(col.children[i]));
            return Math.ceil(w);
        }

        // HoverHandler (not MouseArea) so it keeps tracking hover even when the
        // pointer is over a child MouseArea (e.g. MenuButton) stacked above it —
        // MouseArea hover is exclusive to the topmost hoverEnabled item and would
        // otherwise report a false exit, closing the dropdown while hovering a button.
        HoverHandler {
            onHoveredChanged: hovered ? dd.hover.enter() : dd.hover.leave()
        }

        Rectangle {
            id: card
            width: parent.width
            height: Math.min(parent.height, col.implicitHeight + 2 * col.y)
            clip: true
            color: root.cardBg
            radius: 2
            border.width: 1
            border.color: root.cardBorder

            Column {
                id: col
                x: 18
                y: 16
                width: parent.width - 36
                spacing: 6
            }
        }
    }

    component SectionLabel: Text {
        color: root.textDim
        font.family: Theme.fontFamily
        font.pixelSize: 12
        font.weight: Font.DemiBold
        font.letterSpacing: 1.5
        topPadding: 4
        bottomPadding: 2
    }

    component CopyText: Text {
        property string copyValue: text.split("/")[0]
        color: copyArea.containsMouse ? root.accent : root.textBright
        font.family: Theme.fontFamily
        font.pixelSize: 13
        MouseArea {
            id: copyArea
            anchors.fill: parent
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onClicked: Quickshell.execDetached(["wl-copy", parent.copyValue])
        }
    }

    component Divider: Rectangle {
        x: -18
        width: parent ? parent.width + 36 : 0
        height: 1
        color: root.divider
    }

    component Meter: Rectangle {
        property real frac: 0
        property color fill: root.accent
        width: parent ? parent.width : 0
        height: 4
        radius: 2
        color: root.track
        Rectangle {
            width: parent.width * Math.max(0, Math.min(1, parent.frac))
            height: parent.height
            radius: 2
            color: parent.fill
        }
    }

    component StatRow: Item {
        property string label
        property string value
        property string unit
        property bool sub: false
        property color valueColor: sub ? root.textDim : root.textBright
        width: parent ? parent.width : 0
        implicitWidth: (sub ? 20 : 0) + statLabel.implicitWidth + 32 + statValue.implicitWidth
        implicitHeight: 24
        Text {
            id: statLabel
            x: parent.sub ? 20 : 0
            anchors.verticalCenter: parent.verticalCenter
            text: parent.label
            color: parent.sub ? root.textDim : root.textDefault
            font.family: Theme.fontFamily
            font.pixelSize: 14
        }
        Row {
            id: statValue
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            spacing: 6
            Text { text: statValue.parent.value; color: statValue.parent.valueColor; font.family: Theme.fontFamily; font.pixelSize: 14 }
            Text { visible: text !== ""; text: statValue.parent.unit; color: root.textDimmer; font.family: Theme.fontFamily; font.pixelSize: 14 }
        }
    }

    property string powerChoiceOpen: ""

    component ChoiceRow: Column {
        id: ch
        property string label
        property string value
        property var choices: []
        property var hover
        readonly property bool open: root.powerChoiceOpen === label
        signal picked(string v)
        width: parent ? parent.width : 0
        Item {
            width: parent.width
            implicitWidth: 20 + chLabel.implicitWidth + 32 + chBtn.width
            implicitHeight: 28
            Text { id: chLabel; x: 20; anchors.verticalCenter: parent.verticalCenter; text: ch.label; color: root.textDim; font.family: Theme.fontFamily; font.pixelSize: 14 }
            Rectangle {
                id: chBtn
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                width: 190
                height: 26
                radius: 2
                color: chMa.containsMouse ? root.hoverBg : "transparent"
                border.width: 1
                border.color: ch.open || chMa.containsMouse ? root.accent : root.cardBorder
                Text { anchors.left: parent.left; anchors.leftMargin: 10; anchors.verticalCenter: parent.verticalCenter; text: ch.value.replace(/_/g, " "); color: root.textBright; font.family: Theme.fontFamily; font.pixelSize: 13 }
                Text { anchors.right: parent.right; anchors.rightMargin: 10; anchors.verticalCenter: parent.verticalCenter; text: ch.open ? "\u25b4" : "\u25be"; color: root.textDim; font.family: Theme.fontFamily; font.pixelSize: 12 }
                MouseArea { id: chMa; anchors.fill: parent; hoverEnabled: true; onClicked: root.powerChoiceOpen = ch.open ? "" : ch.label }
            }
        }
        PopupWindow {
            visible: ch.open && ch.visible
            anchor.item: chBtn
            anchor.rect.y: chBtn.height + 2
            implicitWidth: chBtn.width
            implicitHeight: chList.implicitHeight + 6
            color: "transparent"
            HoverHandler { onHoveredChanged: hovered ? ch.hover.enter() : ch.hover.leave() }
            Rectangle {
                anchors.fill: parent
                radius: 2
                color: root.bg
                border.width: 1
                border.color: root.cardBorder
                Column {
                    id: chList
                    x: 3
                    y: 3
                    width: parent.width - 6
                    Repeater {
                        model: ch.choices
                        delegate: Rectangle {
                            required property string modelData
                            width: chList.width
                            height: 26
                            radius: 2
                            color: optMa.containsMouse ? root.hoverBg : "transparent"
                            Text { anchors.left: parent.left; anchors.leftMargin: 7; anchors.verticalCenter: parent.verticalCenter; text: modelData.replace(/_/g, " "); color: modelData === ch.value ? root.accent : root.textDefault; font.family: Theme.fontFamily; font.pixelSize: 13 }
                            MouseArea {
                                id: optMa
                                anchors.fill: parent
                                hoverEnabled: true
                                onClicked: {
                                    root.powerChoiceOpen = "";
                                    ch.picked(modelData);
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    component Toggle: Rectangle {
        id: tg
        property bool checked: false
        signal toggled()
        width: 34
        height: 18
        radius: 9
        color: checked ? root.accent : root.track
        Rectangle {
            x: tg.checked ? tg.width - width - 2 : 2
            anchors.verticalCenter: parent.verticalCenter
            width: 14
            height: 14
            radius: 7
            color: root.textBright
            Behavior on x { NumberAnimation { duration: 120 } }
        }
        MouseArea { anchors.fill: parent; onClicked: tg.toggled() }
    }

    component SwitchRow: Item {
        id: sw
        property string label
        property bool checked: false
        signal toggled()
        width: parent ? parent.width : 0
        implicitWidth: 20 + swLabel.implicitWidth + 32 + 34
        implicitHeight: 26
        Text { id: swLabel; x: 20; anchors.verticalCenter: parent.verticalCenter; text: sw.label; color: root.textDim; font.family: Theme.fontFamily; font.pixelSize: 14 }
        Toggle {
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            checked: sw.checked
            onToggled: sw.toggled()
        }
    }

    component SectionHeader: Item {
        default property alias trailing: trail.data
        property string text
        width: parent ? parent.width : 0
        implicitWidth: hdrLabel.implicitWidth + 24 + trail.childrenRect.width
        implicitHeight: 22
        SectionLabel { id: hdrLabel; anchors.left: parent.left; anchors.verticalCenter: parent.verticalCenter; topPadding: 0; bottomPadding: 0; text: parent.text }
        Item { id: trail; anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter; width: childrenRect.width; height: childrenRect.height }
    }

    component Slider: Item {
        id: sl
        property real value: 0
        signal moved(real v)
        implicitHeight: 16
        Rectangle {
            anchors.verticalCenter: parent.verticalCenter
            width: parent.width
            height: 4
            radius: 2
            color: root.track
            Rectangle { width: knob.x + knob.width / 2; height: parent.height; radius: 2; color: root.accent }
        }
        Rectangle {
            id: knob
            x: (sl.width - width) * Math.max(0, Math.min(1, sl.value))
            anchors.verticalCenter: parent.verticalCenter
            width: 14
            height: 14
            radius: 7
            color: slMa.containsMouse || slMa.pressed ? Qt.lighter(root.accent, 1.15) : root.accent
        }
        MouseArea {
            id: slMa
            anchors.fill: parent
            hoverEnabled: true
            function setFromX(x) { sl.moved(Math.max(0, Math.min(1, (x - knob.width / 2) / (width - knob.width)))); }
            onPressed: mouse => setFromX(mouse.x)
            onPositionChanged: mouse => { if (pressed) setFromX(mouse.x); }
        }
    }

    component ProcRow: Column {
        property string name
        property int count: 1
        property string value
        property string unit
        property real frac: 0
        width: parent ? parent.width : 0
        spacing: 6
        bottomPadding: 6
        Item {
            width: parent.width
            implicitWidth: procName.implicitWidth + procCount.implicitWidth + 40 + procValue.implicitWidth
            implicitHeight: 20
            Text { id: procName; anchors.verticalCenter: parent.verticalCenter; text: parent.parent.name; color: root.textDefault; font.family: Theme.fontFamily; font.pixelSize: 14; elide: Text.ElideRight; width: Math.min(implicitWidth, parent.width - procValue.width - procCount.implicitWidth - 16) }
            Text { id: procCount; anchors.left: procName.right; anchors.leftMargin: 8; anchors.verticalCenter: parent.verticalCenter; visible: parent.parent.count > 1; text: "\u00d7" + parent.parent.count; color: root.textDimmer; font.family: Theme.fontFamily; font.pixelSize: 12 }
            Row {
                id: procValue
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                spacing: 7
                Text { text: procValue.parent.parent.value; color: root.textBright; font.family: Theme.fontFamily; font.pixelSize: 14 }
                Text { visible: text !== ""; text: procValue.parent.parent.unit; color: root.textDimmer; font.family: Theme.fontFamily; font.pixelSize: 14 }
            }
        }
        Meter { frac: parent.frac }
    }

    // Bordered, hover-highlighted click target for dropdown rows/links.
    component MenuButton: Rectangle {
        id: btn
        default property alias content: inner.data
        // Discrete: no visible border/fill at rest, looks like plain text —
        // only shows the button chrome on hover.
        property bool discrete: false
        readonly property int contentInset: 8 // horizontal padding around content
        readonly property bool hovered: ma.containsMouse
        signal clicked()
        implicitHeight: 22
        height: implicitHeight
        opacity: enabled ? 1 : 0.4
        radius: 2
        border.width: 1
        border.color: ma.containsMouse ? root.accent : (discrete ? "transparent" : root.cardBorder)
        color: ma.containsMouse ? root.hoverBg : "transparent"

        Item {
            id: inner
            anchors.fill: parent
            anchors.leftMargin: btn.contentInset
            anchors.rightMargin: btn.contentInset
        }

        MouseArea {
            id: ma
            anchors.fill: parent
            hoverEnabled: true
            onClicked: btn.clicked()
        }
    }

    component DockerRow: Item {
        id: drow
        required property var modelData
        readonly property string busy: root.dockerBusy[modelData.id] || ""
        property bool confirmRm: false
        Timer { id: rmReset; interval: 3000; onTriggered: drow.confirmRm = false }
        width: parent ? parent.width : 0
        implicitWidth: 18 + Math.max(dName.implicitWidth, dSub.implicitWidth) + 16 + 2 * 28 + 4
        implicitHeight: 38
        Rectangle {
            anchors.verticalCenter: parent.verticalCenter
            width: 8; height: 8; radius: 4
            color: drow.busy !== "" ? root.dueSoon : drow.modelData.state === "running" ? root.ok : drow.modelData.running ? root.dueSoon : root.textFaint
        }
        Column {
            x: 18
            anchors.verticalCenter: parent.verticalCenter
            width: btns.x - x - 16
            spacing: 1
            Text { id: dName; width: parent.width; elide: Text.ElideRight; text: drow.modelData.name; color: drow.modelData.running ? root.textBright : root.textDim; font.family: Theme.fontFamily; font.pixelSize: 14; font.weight: Font.DemiBold }
            Text { id: dSub; width: parent.width; elide: Text.ElideRight; text: drow.busy !== "" ? ({ restart: "restarting…", stop: "stopping…", start: "starting…", rm: "deleting…" })[drow.busy] : drow.confirmRm ? "click again to delete" : drow.modelData.status; color: root.textDimmer; font.family: Theme.fontFamily; font.pixelSize: 12 }
        }
        Row {
            id: btns
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            spacing: 4
            enabled: drow.busy === ""
            Repeater {
                model: drow.modelData.running ? [["restart", ""], ["stop", ""]] : [["start", ""], ["rm", ""]]
                delegate: MenuButton {
                    id: dbtn
                    required property var modelData
                    width: 28
                    implicitHeight: 28
                    discrete: true
                    onClicked: {
                        if (modelData[0] !== "rm") root.dockerAction(modelData[0], drow.modelData);
                        else if (drow.confirmRm) { drow.confirmRm = false; root.dockerAction("rm", drow.modelData); }
                        else { drow.confirmRm = true; rmReset.restart(); }
                    }
                    Text { anchors.centerIn: parent; text: dbtn.modelData[1]; color: dbtn.modelData[0] === "rm" && drow.confirmRm ? root.dueLate : root.textDim; font.family: Theme.fontFamily; font.pixelSize: 13 }
                }
            }
        }
    }

    component TextButton: MenuButton {
        id: tb
        property string label
        property string icon: ""
        property bool external: false
        property color textColor: root.textDefault
        implicitHeight: 28
        implicitWidth: tbRow.implicitWidth + 2 * contentInset + 8
        width: implicitWidth
        Row {
            id: tbRow
            anchors.centerIn: parent
            spacing: 8
            Text { visible: tb.icon !== ""; anchors.verticalCenter: parent.verticalCenter; text: tb.icon; color: tb.textColor; font.family: Theme.fontFamily; font.pixelSize: 13 }
            Text { anchors.verticalCenter: parent.verticalCenter; text: tb.label; color: tb.textColor; font.family: Theme.fontFamily; font.pixelSize: 13 }
            Text { visible: tb.external; anchors.verticalCenter: parent.verticalCenter; text: "\uf08e"; color: root.textDim; font.family: Theme.fontFamily; font.pixelSize: 11 }
        }
    }

    component Footer: Column {
        default property alias content: footRow.data
        width: parent ? parent.width : 0
        spacing: 14
        topPadding: 6
        Divider {}
        Row { id: footRow; spacing: 8 }
    }

    component Card: Rectangle {
        default property alias content: cardCol.data
        width: parent ? parent.width : 0
        implicitHeight: cardCol.implicitHeight + 2 * cardCol.y
        radius: 2
        color: Qt.rgba(1, 1, 1, 0.025)
        border.width: 1
        border.color: root.cardBorder
        Column {
            id: cardCol
            x: 12
            y: 12
            width: parent.width - 24
            spacing: 6
        }
    }

    property string feedExpandedId: ""
    readonly property int feedRowWidth: 460
    readonly property int feedAgeWidth: 34

    component PostRow: Rectangle {
        id: prow
        required property var modelData
        property bool showFeed: true
        readonly property bool fresh: modelData.fresh
        width: parent ? parent.width : 0
        implicitWidth: root.feedRowWidth
        height: 24
        radius: 2
        color: pma.containsMouse ? root.hoverBg : "transparent"

        Rectangle {
            id: pdotBg
            x: 2
            anchors.verticalCenter: parent.verticalCenter
            width: 22; height: 20; radius: 2
            color: dma.containsMouse ? root.hoverBg : "transparent"
            border.width: dma.containsMouse ? 1 : 0
            border.color: root.hairline
        }
        Text {
            id: pdot
            anchors.centerIn: pdotBg
            text: (prow.fresh !== dma.containsMouse) ? "\uf06e" : "\uf070"
            color: dma.containsMouse ? root.accent : (prow.fresh ? root.accent : root.textFaint)
            font.family: Theme.fontFamily
            font.pixelSize: 13
        }
        Text {
            id: ptitle
            anchors.left: pdotBg.right
            anchors.leftMargin: 8
            anchors.right: pfeed.left
            anchors.rightMargin: 12
            anchors.verticalCenter: parent.verticalCenter
            text: prow.modelData.title
            elide: Text.ElideRight
            color: pma.containsMouse ? root.accent : (prow.fresh ? root.textBright : root.textDim)
            font.family: Theme.fontFamily
            font.pixelSize: 13
        }
        property bool tipShown: false
        property point tipPos: Qt.point(0, 0)
        Timer { id: tipClose; interval: 120; onTriggered: if (!pma.containsMouse && !tipHover.hovered) prow.tipShown = false }
        Connections {
            target: pma
            function onContainsMouseChanged() {
                if (pma.containsMouse && ptitle.truncated) {
                    prow.tipPos = Qt.point(pma.mouseX, pma.mouseY);
                    prow.tipShown = true;
                }
                else tipClose.restart();
            }
        }
        PopupWindow {
            visible: prow.tipShown && prow.visible
            anchor.item: prow
            anchor.rect.x: prow.tipPos.x + 12
            anchor.rect.y: prow.tipPos.y + 16
            implicitWidth: Math.min(tipText.implicitWidth, 560) + 12
            implicitHeight: tipText.height + 8
            color: "transparent"
            HoverHandler {
                id: tipHover
                onHoveredChanged: {
                    if (hovered) hsFeed.enter();
                    else { hsFeed.leave(); tipClose.restart(); }
                }
            }
            Rectangle {
                anchors.fill: parent
                radius: 2
                color: root.bg
                border.width: 1
                border.color: root.accent
                Text {
                    id: tipText
                    x: 6
                    y: 4
                    width: Math.min(implicitWidth, 560)
                    text: prow.modelData.title
                    wrapMode: Text.Wrap
                    color: root.accent
                    font.family: Theme.fontFamily
                    font.pixelSize: 13
                }
                MouseArea {
                    anchors.fill: parent
                    cursorShape: Qt.PointingHandCursor
                    onClicked: {
                        prow.tipShown = false;
                        FeedStore.markPostRead(prow.modelData.feedUrl, prow.modelData.id);
                        Quickshell.execDetached(["xdg-open", prow.modelData.url]);
                    }
                }
            }
        }
        Text {
            id: pfeed
            anchors.right: page.left
            anchors.rightMargin: 10
            anchors.verticalCenter: parent.verticalCenter
            width: prow.showFeed ? Math.min(implicitWidth, 130) : 0
            visible: prow.showFeed
            text: prow.showFeed ? prow.modelData.feed : ""
            elide: Text.ElideRight
            color: root.textDimmer
            font.family: Theme.fontFamily
            font.pixelSize: 12
        }
        Text {
            id: page
            anchors.right: parent.right
            anchors.rightMargin: 6
            anchors.verticalCenter: parent.verticalCenter
            width: root.feedAgeWidth
            horizontalAlignment: Text.AlignRight
            text: FeedStore.ago(prow.modelData.time)
            color: prow.fresh ? root.textDim : root.textFaint
            font.family: Theme.fontFamily
            font.pixelSize: 12
        }
        MouseArea {
            id: pma
            anchors.fill: parent
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onClicked: {
                FeedStore.markPostRead(prow.modelData.feedUrl, prow.modelData.id);
                Quickshell.execDetached(["xdg-open", prow.modelData.url]);
            }
        }
        MouseArea {
            id: dma
            anchors.fill: pdotBg
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onClicked: FeedStore.markPostRead(prow.modelData.feedUrl, prow.modelData.id, prow.fresh)
        }
    }

    component FeedRow: Column {
        id: frow
        required property var modelData
        readonly property bool expanded: root.feedExpandedId === modelData.id
        readonly property int fresh: modelData.fresh
        width: parent ? parent.width : 0

        Rectangle {
            width: parent.width
            implicitWidth: root.feedRowWidth
            height: 26
            radius: 2
            color: fma.containsMouse ? root.hoverBg : "transparent"

            Text {
                id: fchev
                x: 6
                width: 12
                anchors.verticalCenter: parent.verticalCenter
                text: frow.expanded ? "" : ""
                color: root.textDimmer
                font.family: Theme.fontFamily
                font.pixelSize: 10
            }
            Text {
                anchors.left: fchev.right
                anchors.leftMargin: 8
                anchors.right: fbadge.left
                anchors.rightMargin: 10
                anchors.verticalCenter: parent.verticalCenter
                text: frow.modelData.title
                elide: Text.ElideRight
                color: frow.fresh > 0 ? root.textBright : root.textDim
                font.family: Theme.fontFamily
                font.pixelSize: 13
            }
            Rectangle {
                id: fbadge
                anchors.right: ferr.visible ? ferr.left : fage.left
                anchors.rightMargin: 10
                anchors.verticalCenter: parent.verticalCenter
                visible: frow.fresh > 0
                width: Math.max(22, fbadgeText.implicitWidth + 12)
                height: 16
                radius: 8
                color: Qt.rgba(root.accent.r, root.accent.g, root.accent.b, 0.18)
                Text {
                    id: fbadgeText
                    anchors.centerIn: parent
                    text: frow.fresh
                    color: root.accent
                    font.family: Theme.fontFamily
                    font.pixelSize: 11
                    font.weight: Font.DemiBold
                }
            }
            Text {
                id: fage
                anchors.right: parent.right
                anchors.rightMargin: 6
                anchors.verticalCenter: parent.verticalCenter
                visible: !ferr.visible
                width: root.feedAgeWidth
                horizontalAlignment: Text.AlignRight
                text: frow.modelData.posts.length ? FeedStore.ago(frow.modelData.posts[0].time) : ""
                color: root.textFaint
                font.family: Theme.fontFamily
                font.pixelSize: 12
            }
            Text {
                id: ferr
                anchors.right: parent.right
                anchors.rightMargin: 6
                anchors.verticalCenter: parent.verticalCenter
                visible: frow.modelData.error !== ""
                text: frow.modelData.error
                color: root.dueLate
                font.family: Theme.fontFamily
                font.pixelSize: 12
            }
            MouseArea {
                id: fma
                anchors.fill: parent
                hoverEnabled: true
                cursorShape: Qt.PointingHandCursor
                onClicked: root.feedExpandedId = frow.expanded ? "" : frow.modelData.id
            }
        }

        Column {
            x: 18
            width: parent.width - 18
            visible: frow.expanded
            topPadding: 2
            bottomPadding: 6
            Repeater {
                model: frow.modelData.posts.filter(p => p.fresh).concat(frow.modelData.posts.filter(p => !p.fresh)).slice(0, 12)
                delegate: PostRow { showFeed: false }
            }
        }
    }

    component FeedCategory: Column {
        id: fcat
        required property var modelData
        width: parent ? parent.width : 0
        topPadding: 6

        Item {
            width: parent.width
            implicitWidth: root.feedRowWidth
            height: 24

            SectionLabel {
                id: fcName
                anchors.left: parent.left
                anchors.verticalCenter: parent.verticalCenter
                topPadding: 0
                bottomPadding: 0
                text: fcat.modelData.name.toUpperCase()
            }
            Text {
                anchors.left: fcName.right
                anchors.leftMargin: 10
                anchors.verticalCenter: parent.verticalCenter
                text: [fcat.modelData.markRead ? "read after " + FeedStore.duration(fcat.modelData.markRead) : "",
                       fcat.modelData.clear ? "clear after " + FeedStore.duration(fcat.modelData.clear) : ""]
                      .filter(s => s).join(" · ")
                color: root.textFaint
                font.family: Theme.fontFamily
                font.pixelSize: 11
            }
            MenuButton {
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                discrete: true
                implicitHeight: 20
                width: fcBell.implicitWidth + 2 * contentInset
                onClicked: FeedStore.setCounter(fcat.modelData.name, !fcat.modelData.counter)
                Row {
                    id: fcBell
                    anchors.centerIn: parent
                    spacing: 6
                    Text {
                        text: fcat.modelData.counter ? "in bar" : "muted"
                        color: root.textDimmer
                        font.family: Theme.fontFamily
                        font.pixelSize: 11
                    }
                    Text {
                        text: fcat.modelData.counter ? "\uf0f3" : "\uf1f6"
                        color: fcat.modelData.counter ? root.accent : root.textFaint
                        font.family: Theme.fontFamily
                        font.pixelSize: 12
                    }
                }
            }
        }

        Repeater {
            model: fcat.modelData.feeds
            delegate: FeedRow {}
        }
    }

    // ---- Todo dropdown state ----
    //
    // Shared across screens, like the wifi expander above: only one todo
    // dropdown is ever hovered at a time. Either flag pulls compositor keyboard
    // focus to the open dropdown, and (with something actually typed) pins it
    // open, so editing doesn't end the moment the pointer drifts off.
    property bool todoComposing: false  // the new-task row wants the keyboard
    property string todoExpandedId: ""  // task whose editor is open, at most one
    readonly property int todoDueWidth: 96 // fixed deadline column: an ageing label ("fri" -> "2d late") must not resize the popup
    readonly property int todoNoteWidth: 14
    readonly property int todoIndent: 30 // left inset shared by every expanded editor

    function todoDueColor(tone, done) {
        if (done)
            return root.textFaint;
        if (tone === "overdue")
            return root.dueLate;
        if (tone === "today")
            return root.dueSoon;
        if (tone === "soon")
            return root.textDefault;
        if (tone === "later")
            return root.textDim;
        return root.textFaint;
    }

    function todoDismiss() {
        root.todoComposing = false;
        root.todoExpandedId = "";
    }

    // "-" / ":" between the picker's cells.
    component DueSep: Text {
        color: root.textDimmer
        font.family: Theme.fontFamily
        font.pixelSize: 12
        height: 22
        verticalAlignment: Text.AlignVCenter
    }

    // ---- One numeric cell of the deadline picker ----
    //
    // Type into it, wheel over it, or use up/down. It reports edits rather than
    // writing them back itself: DueFields owns the arithmetic, because a day or
    // month only means something against the rest of the date.
    component DueField: Rectangle {
        id: cell
        property int digits: 2
        property int value: -1 // -1 = unset, shown as dashes
        property Item nextFocus: null
        readonly property alias focusItem: input
        signal stepped(int delta)
        signal typed(int v)

        width: 8 + cell.digits * 9
        height: 22
        radius: 3
        color: "transparent"
        border.width: 1
        border.color: input.activeFocus ? root.accent : (cellHover.hovered ? root.textDimmer : root.hairline)

        // Pushed in whenever the owner recalculates, including right after an
        // edit of our own — a plain binding on `text` would be dropped the
        // moment the user typed, and the clamped result would never show.
        function sync() {
            input.text = cell.value < 0 ? "" : String(cell.value).padStart(cell.digits, "0");
        }
        onValueChanged: cell.sync()
        Component.onCompleted: cell.sync()

        HoverHandler { id: cellHover }

        TextInput {
            id: input
            anchors.fill: parent
            anchors.margins: 3
            horizontalAlignment: TextInput.AlignHCenter
            verticalAlignment: TextInput.AlignVCenter
            color: root.textDefault
            font.family: Theme.fontFamily
            font.pixelSize: 12
            maximumLength: cell.digits
            validator: IntValidator { bottom: 0; top: 9999 }
            clip: true
            KeyNavigation.tab: cell.nextFocus
            Keys.onUpPressed: cell.stepped(1)
            Keys.onDownPressed: cell.stepped(-1)
            onEditingFinished: cell.typed(input.text === "" ? -1 : Number(input.text))
        }

        Text {
            anchors.centerIn: parent
            text: "-".repeat(cell.digits)
            color: root.textFaint
            font.family: Theme.fontFamily
            font.pixelSize: 12
            visible: input.text === "" && !input.activeFocus
        }

        // Wheel only: NoButton lets presses fall through to the TextInput below.
        MouseArea {
            anchors.fill: parent
            acceptedButtons: Qt.NoButton
            onWheel: wheel => cell.stepped(wheel.angleDelta.y > 0 ? 1 : -1)
        }
    }

    // ---- Deadline picker: year, month, day, hour, minute ----
    //
    // Holds the parts rather than a string so a half-filled date is a legal
    // intermediate state; `stamp` is "" until the date is complete, and carries
    // the time only once an hour is set. Date parts do real calendar arithmetic
    // (31 jan + 1 month is 28 feb, not 3 mar); time parts deliberately don't
    // carry into the date, so nudging an hour can never move the day.
    component DueFields: Row {
        id: df
        property int yr: -1
        property int mo: -1
        property int dy: -1
        property int hh: -1 // -1 = whole day, no time
        property int mi: 0
        property Item tabTarget: null
        readonly property alias firstFocus: cellYear.focusItem

        readonly property bool hasDate: df.yr > 0 && df.mo > 0 && df.dy > 0
        readonly property string stamp: !df.hasDate ? ""
            : df.yr + "-" + root.pad2(df.mo) + "-" + root.pad2(df.dy)
                + (df.hh < 0 ? "" : "T" + root.pad2(df.hh) + ":" + root.pad2(df.mi))

        spacing: 3

        function load(s) {
            const d = TodoStore.dueDate(s);
            if (!d) {
                df.clear();
                return;
            }
            df.yr = d.getFullYear();
            df.mo = d.getMonth() + 1;
            df.dy = d.getDate();
            const timed = TodoStore.dueHasTime(s);
            df.hh = timed ? d.getHours() : -1;
            df.mi = timed ? d.getMinutes() : 0;
        }

        function clear() {
            df.yr = -1;
            df.mo = -1;
            df.dy = -1;
            df.hh = -1;
            df.mi = 0;
        }

        function today() {
            const n = new Date();
            df.yr = n.getFullYear();
            df.mo = n.getMonth() + 1;
            df.dy = n.getDate();
        }

        function _daysInMonth(y, m) { return new Date(y, m, 0).getDate(); }

        function _setDate(d) {
            df.yr = d.getFullYear();
            df.mo = d.getMonth() + 1;
            df.dy = d.getDate();
        }

        // Keeps the day legal after the month or year moves under it.
        function _clampDay() {
            df.dy = Math.min(df.dy, df._daysInMonth(df.yr, df.mo));
        }

        function step(part, delta) {
            if (!df.hasDate)
                df.today(); // nothing to step from yet; start from today
            if (part === "h" || part === "mi") {
                if (df.hh < 0) {
                    df.hh = 0;
                    df.mi = 0;
                }
                if (part === "h")
                    df.hh = Math.max(0, Math.min(23, df.hh + delta));
                else
                    df.mi = (df.mi + delta * 5 + 60) % 60;
                return;
            }
            if (part === "y") {
                df.yr = Math.max(1, df.yr + delta);
                df._clampDay();
            } else if (part === "mo") {
                const keep = df.dy;
                const m = new Date(df.yr, df.mo - 1 + delta, 1);
                df.yr = m.getFullYear();
                df.mo = m.getMonth() + 1;
                df.dy = Math.min(keep, df._daysInMonth(df.yr, df.mo));
            } else {
                df._setDate(new Date(df.yr, df.mo - 1, df.dy + delta));
            }
        }

        function commit(part, v) {
            if (v < 0) {
                // Emptying any date cell drops the deadline; emptying a time cell
                // just takes the clock off it.
                if (part === "h" || part === "mi")
                    df.hh = -1;
                else
                    df.clear();
                return;
            }
            if (part === "h" || part === "mi") {
                if (!df.hasDate)
                    df.today();
                if (df.hh < 0)
                    df.hh = 0;
                if (part === "h")
                    df.hh = Math.min(23, v);
                else
                    df.mi = Math.min(59, v);
                return;
            }
            if (part === "y")
                df.yr = v;
            else if (part === "mo")
                df.mo = Math.max(1, Math.min(12, v));
            else
                df.dy = Math.max(1, v);
            // A cell can be filled before its neighbours; assume this month/year
            // so a lone day still produces a usable date.
            const n = new Date();
            if (df.yr < 0) df.yr = n.getFullYear();
            if (df.mo < 0) df.mo = n.getMonth() + 1;
            if (df.dy < 0) df.dy = n.getDate();
            df._clampDay();
        }

        DueField {
            id: cellYear
            digits: 4
            value: df.yr
            nextFocus: cellMonth.focusItem
            onStepped: function (d) { df.step("y", d); }
            onTyped: function (v) { df.commit("y", v); }
        }
        DueSep { text: "-" }
        DueField {
            id: cellMonth
            value: df.mo
            nextFocus: cellDay.focusItem
            onStepped: function (d) { df.step("mo", d); }
            onTyped: function (v) { df.commit("mo", v); }
        }
        DueSep { text: "-" }
        DueField {
            id: cellDay
            value: df.dy
            nextFocus: cellHour.focusItem
            onStepped: function (d) { df.step("d", d); }
            onTyped: function (v) { df.commit("d", v); }
        }
        Item { width: 8; height: 1 }
        DueField {
            id: cellHour
            value: df.hh
            nextFocus: cellMinute.focusItem
            onStepped: function (d) { df.step("h", d); }
            onTyped: function (v) { df.commit("h", v); }
        }
        DueSep { text: ":" }
        DueField {
            id: cellMinute
            value: df.hh < 0 ? -1 : df.mi
            nextFocus: df.tabTarget
            onStepped: function (d) { df.step("mi", d); }
            onTyped: function (v) { df.commit("mi", v); }
        }
        Item { width: 4; height: 1 }
        MenuButton {
            width: 52
            implicitHeight: 22
            discrete: true
            onClicked: df.hasDate ? df.clear() : df.today()
            Text {
                anchors.centerIn: parent
                text: df.hasDate ? "clear" : "today"
                color: root.textDimmer
                font.family: Theme.fontFamily
                font.pixelSize: 12
            }
        }
    }

    // ---- One task in the todo dropdown ----
    //
    // The line itself is checkbox / title / notes mark / deadline / delete.
    // Hovering reveals the description underneath; clicking anywhere that isn't
    // the checkbox or the delete mark opens the editor below the row, where both
    // the deadline and the description are changed and committed together.
    component TodoRow: Column {
        id: trow
        required property var modelData
        readonly property bool expanded: root.todoExpandedId === trow.modelData.id
        width: parent.width
        spacing: 0

        function apply() {
            TodoStore.edit(trow.modelData.id, dueFields.stamp, descInput.text);
            root.todoExpandedId = "";
        }

        // Every mutation re-sorts the list and so rebuilds these delegates; a row
        // rebuilt mid-edit comes up already expanded and never sees the
        // visibility change, hence the prime runs from both places.
        function prime() {
            dueFields.load(trow.modelData.due);
            descInput.text = trow.modelData.desc;
            descInput.cursorPosition = descInput.length;
            descInput.forceActiveFocus();
        }

        Rectangle {
            x: -8
            width: parent.width + 16
            height: 34
            radius: 2
            color: rowHover.hovered || trow.expanded ? Qt.rgba(1, 1, 1, 0.04) : "transparent"
            // Widens the popup around the task text (see Dropdown.naturalWidth);
            // the deadline is a fixed column so its changing label can't.
            implicitWidth: 6 + box.implicitWidth + 8 + title.implicitWidth + 6 + root.todoNoteWidth
                + 6 + root.todoDueWidth + 6 + 16 + 6

            // HoverHandler, not MouseArea: the checkbox/delete MouseAreas stack on
            // top and would take hover tracking away from a MouseArea here.
            HoverHandler { id: rowHover }

            // Declared first so it sits under the checkbox and delete targets,
            // which keep their own clicks.
            MouseArea {
                anchors.fill: parent
                onClicked: root.todoExpandedId = trow.expanded ? "" : trow.modelData.id
            }

            Rectangle {
                id: box
                anchors.left: parent.left
                anchors.leftMargin: 8
                anchors.verticalCenter: parent.verticalCenter
                implicitWidth: 15
                width: 15
                height: 15
                radius: 2
                color: trow.modelData.done ? root.accent : root.textBright
                border.width: 1
                border.color: boxMa.containsMouse ? root.accent : root.textDim
                Text {
                    anchors.centerIn: parent
                    visible: trow.modelData.done
                    text: "\uf00c"
                    color: "#ffffff"
                    font.family: Theme.fontFamily
                    font.pixelSize: 10
                }
                MouseArea {
                    id: boxMa
                    anchors.fill: parent
                    anchors.margins: -4
                    hoverEnabled: true
                    onClicked: TodoStore.toggle(trow.modelData.id)
                }
            }

            Text {
                id: title
                anchors.left: box.right
                anchors.leftMargin: 12
                anchors.right: note.left
                anchors.rightMargin: 6
                anchors.verticalCenter: parent.verticalCenter
                text: trow.modelData.text
                elide: Text.ElideRight
                color: trow.modelData.done ? root.textFaint : root.textBright
                font.family: Theme.fontFamily
                font.pixelSize: 14
                font.strikeout: trow.modelData.done
            }

            // Marks a task that carries notes. Purely an indicator now — the row
            // click is what opens them.
            Text {
                id: note
                width: root.todoNoteWidth
                anchors.right: dueText.left
                anchors.rightMargin: 6
                anchors.verticalCenter: parent.verticalCenter
                horizontalAlignment: Text.AlignHCenter
                text: "\uf036"
                visible: trow.modelData.desc !== ""
                color: trow.modelData.done ? root.textFaint : root.textDim
                font.family: Theme.fontFamily
                font.pixelSize: 13
            }

            Item {
                id: dueText
                readonly property bool late: !trow.modelData.done && trow.modelData.due !== "" && TodoStore.dueTone(trow.modelData.due, TodoStore.now) === "overdue"
                width: root.todoDueWidth
                height: 22
                anchors.right: del.left
                anchors.rightMargin: 6
                anchors.verticalCenter: parent.verticalCenter
                Rectangle {
                    visible: dueText.late
                    anchors.right: parent.right
                    width: dueLabel.implicitWidth + 14
                    height: parent.height
                    radius: 2
                    color: Qt.rgba(root.dueLate.r, root.dueLate.g, root.dueLate.b, 0.15)
                }
                Text {
                    id: dueLabel
                    anchors.right: parent.right
                    anchors.rightMargin: dueText.late ? 7 : 0
                    anchors.verticalCenter: parent.verticalCenter
                    width: Math.min(implicitWidth, parent.width)
                    horizontalAlignment: Text.AlignRight
                    elide: Text.ElideRight
                    text: trow.modelData.due !== "" ? TodoStore.dueLabel(trow.modelData.due, TodoStore.now).replace(/ late$/, " overdue")
                        : (rowHover.hovered ? "\uf073" : "")
                    color: trow.modelData.due !== "" ? root.todoDueColor(TodoStore.dueTone(trow.modelData.due, TodoStore.now), trow.modelData.done)
                        : root.textDim
                    font.family: Theme.fontFamily
                    font.pixelSize: trow.modelData.due !== "" ? 12 : 14
                }
            }

            Text {
                id: del
                width: 16
                anchors.right: parent.right
                anchors.rightMargin: 6
                anchors.verticalCenter: parent.verticalCenter
                horizontalAlignment: Text.AlignHCenter
                text: "\uf00d"
                color: delMa.containsMouse ? root.dueLate : root.textFaint
                font.family: Theme.fontFamily
                font.pixelSize: 12
                visible: rowHover.hovered || trow.expanded
                MouseArea {
                    id: delMa
                    anchors.fill: parent
                    anchors.margins: -4
                    hoverEnabled: true
                    onClicked: {
                        if (trow.expanded)
                            root.todoExpandedId = "";
                        TodoStore.remove(trow.modelData.id);
                    }
                }
            }
        }

        // Hover preview of the notes. Only grows downwards, so the row line the
        // pointer is on never moves out from under it.
        Row {
            width: parent.width
            visible: !trow.expanded && rowHover.hovered && trow.modelData.desc !== ""
            leftPadding: root.todoIndent
            rightPadding: 8
            bottomPadding: 4

            Text {
                width: parent.width - parent.leftPadding - parent.rightPadding
                text: trow.modelData.desc
                wrapMode: Text.Wrap
                color: root.textDimmer
                font.family: Theme.fontFamily
                font.pixelSize: 12
            }
        }

        Column {
            id: editPanel
            width: parent.width
            visible: trow.expanded
            spacing: 6
            leftPadding: root.todoIndent
            rightPadding: 8
            topPadding: 4
            bottomPadding: 6
            onVisibleChanged: if (visible) trow.prime()
            Component.onCompleted: if (visible) trow.prime()

            DueFields {
                id: dueFields
                tabTarget: descInput
            }

            Rectangle {
                width: editPanel.width - editPanel.leftPadding - editPanel.rightPadding
                // Grows with the text, but always offers a couple of lines to
                // start writing in.
                height: Math.max(52, descInput.implicitHeight + 16)
                radius: 3
                color: "transparent"
                border.width: 1
                border.color: descInput.activeFocus ? root.accent : root.hairline

                TextEdit {
                    id: descInput
                    anchors.fill: parent
                    anchors.margins: 8
                    wrapMode: TextEdit.Wrap
                    selectByMouse: true
                    color: root.textDefault
                    font.family: Theme.fontFamily
                    font.pixelSize: 12
                    // BeforeItem, or TextEdit swallows tab as a character.
                    KeyNavigation.priority: KeyNavigation.BeforeItem
                    KeyNavigation.tab: dueFields.firstFocus
                    Keys.onEscapePressed: root.todoExpandedId = ""
                    // Enter belongs to the text here, so ctrl+enter is what saves.
                    Keys.onReturnPressed: event => {
                        if (event.modifiers & Qt.ControlModifier)
                            trow.apply();
                        else
                            event.accepted = false;
                    }
                }
                Text {
                    anchors.left: parent.left
                    anchors.leftMargin: 8
                    anchors.top: parent.top
                    anchors.topMargin: 8
                    text: "description (optional)"
                    color: root.textFaint
                    font.family: Theme.fontFamily
                    font.pixelSize: 12
                    visible: descInput.text === ""
                }
            }

            Row {
                spacing: 6

                MenuButton {
                    width: 48
                    implicitHeight: 22
                    onClicked: trow.apply()
                    Text { anchors.centerIn: parent; text: "save"; color: root.textDefault; font.family: Theme.fontFamily; font.pixelSize: 12 }
                }

                MenuButton {
                    width: 56
                    implicitHeight: 22
                    discrete: true
                    onClicked: root.todoExpandedId = ""
                    Text { anchors.centerIn: parent; text: "cancel"; color: root.textDimmer; font.family: Theme.fontFamily; font.pixelSize: 12 }
                }

                Text {
                    height: 22
                    verticalAlignment: Text.AlignVCenter
                    leftPadding: 6
                    text: "ctrl+enter"
                    color: root.textFaint
                    font.family: Theme.fontFamily
                    font.pixelSize: 11
                }
            }
        }
    }


    property var powerConfirm: null

    function powerConfirmAccept() {
        const cmd = root.powerConfirm.cmd;
        root.powerConfirm = null;
        Quickshell.execDetached(cmd);
    }

    PanelWindow {
        visible: root.powerConfirm !== null
        exclusionMode: ExclusionMode.Ignore
        WlrLayershell.layer: WlrLayer.Overlay
        WlrLayershell.namespace: "qsbar-confirm"
        WlrLayershell.keyboardFocus: WlrKeyboardFocus.Exclusive
        color: "transparent"
        implicitWidth: 380
        implicitHeight: 150

        onVisibleChanged: if (visible) confirmBox.forceActiveFocus()

        Rectangle {
            id: confirmBox
            anchors.fill: parent
            color: root.bg
            border.width: 1
            border.color: root.accent
            focus: true
            Keys.onReturnPressed: root.powerConfirmAccept()
            Keys.onEnterPressed: root.powerConfirmAccept()
            Keys.onEscapePressed: root.powerConfirm = null

            Text {
                anchors.horizontalCenter: parent.horizontalCenter
                y: 32
                text: root.powerConfirm ? root.powerConfirm.name + "?" : ""
                color: root.textBright
                font.family: Theme.fontFamily
                font.pixelSize: 20
            }

            Row {
                anchors.horizontalCenter: parent.horizontalCenter
                anchors.bottom: parent.bottom
                anchors.bottomMargin: 24
                spacing: 16
                MenuButton {
                    width: 140
                    implicitHeight: 32
                    onClicked: root.powerConfirm = null
                    Text {
                        anchors.centerIn: parent
                        text: "cancel  esc"; color: root.textDefault; font.family: Theme.fontFamily; font.pixelSize: 14
                    }
                }
                MenuButton {
                    width: 140
                    implicitHeight: 32
                    border.color: root.accent
                    onClicked: root.powerConfirmAccept()
                    Text {
                        anchors.centerIn: parent
                        text: "ok  enter"; color: root.accent; font.family: Theme.fontFamily; font.pixelSize: 14
                    }
                }
            }
        }
    }

    Variants {
        model: Quickshell.screens

        PanelWindow {
            id: barWin
            required property var modelData
            screen: modelData

            anchors { top: true; left: true; right: true }
            margins.top: root.barTopMargin
            implicitHeight: root.barHeight
            exclusionMode: ExclusionMode.Normal
            exclusiveZone: root.barHeight
            WlrLayershell.layer: WlrLayer.Top
            WlrLayershell.namespace: "qsbar"
            color: "transparent"

            HoverState {
                id: hsTodo
                // Pinned only while there is something to lose: a deadline being
                // edited or a half-typed task. An empty composer closes on
                // pointer-out like every other dropdown, so it can't strand
                // itself open after the user wanders off.
                pinned: root.todoExpandedId !== ""
                    || (root.todoComposing && (newTaskInput.text !== "" || newDescInput.text !== ""
                        || newDue.hasDate))
            }
            HoverState {
                id: hsFeed
                onOpenChanged: if (!open) root.feedExpandedId = ""
            }
            HoverState { id: hsClock }
            HoverState { id: hsCpu }
            HoverState { id: hsRam }
            HoverState { id: hsVpn }
            HoverState { id: hsDocker }
            HoverState { id: hsVol }
            HoverState { id: hsBt }
            HoverState { id: hsNet }
            HoverState {
                id: hsPow
                onOpenChanged: {
                    root.nvidiaPoll = open;
                    if (!open)
                        root.powerChoiceOpen = "";
                }
            }

            // ---- Workspaces (native Hyprland IPC, filtered to this monitor) ----
            property var wsList: []
            property bool isFocusedMonitor: Hyprland.focusedMonitor && Hyprland.focusedMonitor.name === barWin.screen.name
            function refreshWorkspaces() {
                const mine = Hyprland.workspaces.values.filter(w => w.monitor && w.monitor.name === barWin.screen.name);
                mine.sort((a, b) => a.id - b.id);
                barWin.wsList = mine;
            }
            Component.onCompleted: barWin.refreshWorkspaces()
            Connections {
                target: Hyprland.workspaces
                function onValuesChanged() { barWin.refreshWorkspaces(); }
            }
            Connections {
                target: Hyprland
                function onFocusedWorkspaceChanged() { barWin.refreshWorkspaces(); }
                function onFocusedMonitorChanged() { barWin.refreshWorkspaces(); }
            }

            Rectangle {
                anchors.fill: parent
                color: "transparent"

                // ---------------- LEFT ----------------
                Row {
                    id: leftRow
                    anchors.left: parent.left
                    anchors.verticalCenter: parent.verticalCenter
                    spacing: 0

                    // Todo
                    Rectangle {
                        width: todoRow.implicitWidth + 18
                        height: root.barHeight
                        color: hsTodo.open ? root.hoverBg : "transparent"

                        Row {
                            id: todoRow
                            anchors.centerIn: parent
                            spacing: 5

                            Text {
                                text: "\uf0ae"
                                color: TodoStore.overdueCount > 0 ? root.dueLate
                                    : (TodoStore.openCount > 0 ? root.accent : root.textDimmer)
                                font.family: Theme.fontFamily
                                font.pixelSize: 14
                            }
                            Text {
                                text: TodoStore.openCount
                                visible: TodoStore.openCount > 0
                                color: TodoStore.overdueCount > 0 ? root.dueLate : root.textDefault
                                font.family: Theme.fontFamily
                                font.pixelSize: 13
                            }
                        }

                        MouseArea {
                            anchors.fill: parent
                            hoverEnabled: true
                            onEntered: hsTodo.enter()
                            onExited: hsTodo.leave()
                            // Hover just shows the list; clicking holds it open and
                            // drops the cursor in the composer, clicking again lets go.
                            onClicked: {
                                if (root.todoComposing || root.todoExpandedId !== "") {
                                    todoDropdown.dismiss();
                                } else {
                                    hsTodo.enter();
                                    root.todoComposing = true;
                                    todoDropdown.focusComposer();
                                }
                            }
                        }
                    }

                    Rectangle {
                        width: feedRow.implicitWidth + 18
                        height: root.barHeight
                        color: hsFeed.open ? root.hoverBg : "transparent"

                        Row {
                            id: feedRow
                            anchors.centerIn: parent
                            spacing: 5

                            Text {
                                text: ""
                                color: FeedStore.counterNew > 0 ? root.accent : root.textDimmer
                                font.family: Theme.fontFamily
                                font.pixelSize: 13
                            }
                            Text {
                                text: FeedStore.counterNew
                                visible: FeedStore.counterNew > 0
                                color: root.textDefault
                                font.family: Theme.fontFamily
                                font.pixelSize: 13
                            }
                        }

                        MouseArea {
                            anchors.fill: parent
                            hoverEnabled: true
                            onEntered: hsFeed.enter()
                            onExited: hsFeed.leave()
                        }
                    }

                    Text {
                        text: root.isoWeek(root.now)
                        color: root.textDim
                        font.family: Theme.fontFamily
                        font.pixelSize: 13
                        leftPadding: 10
                        rightPadding: 8
                        verticalAlignment: Text.AlignVCenter
                        height: root.barHeight
                    }

                    Rectangle {
                        width: clockText.implicitWidth + 20
                        height: root.barHeight
                        color: hsClock.open ? root.hoverBg : "transparent"

                        Text {
                            id: clockText
                            anchors.centerIn: parent
                            text: root.pad2(root.now.getHours()) + ":" + root.pad2(root.now.getMinutes())
                            color: root.textBright
                            font.family: Theme.fontFamily
                            font.pixelSize: 13
                        }

                        MouseArea {
                            anchors.fill: parent
                            hoverEnabled: true
                            onEntered: hsClock.enter()
                            onExited: hsClock.leave()
                        }
                    }
                }

                Dropdown {
                    barScreen: barWin.screen
                    hover: hsClock
                    align: "left"
                    minWidth: 340
                    onVisibleChanged: if (!visible) root.calOffset = 0

                    Item {
                        width: parent.width
                        height: 30
                        Row {
                            anchors.left: parent.left
                            anchors.leftMargin: 2
                            anchors.verticalCenter: parent.verticalCenter
                            spacing: 8
                            Text { text: root.monthNames[root.calShown.getMonth()]; color: root.textBright; font.family: Theme.fontFamily; font.pixelSize: 16; font.weight: Font.DemiBold }
                            Text { text: root.calShown.getFullYear(); color: root.textDim; font.family: Theme.fontFamily; font.pixelSize: 16 }
                        }
                        Row {
                            anchors.right: parent.right
                            anchors.verticalCenter: parent.verticalCenter
                            spacing: 4
                            Repeater {
                                model: [{ t: "‹", d: -1 }, { t: "›", d: 1 }]
                                delegate: MenuButton {
                                    required property var modelData
                                    width: 26
                                    implicitHeight: 26
                                    discrete: true
                                    onClicked: root.calOffset += modelData.d
                                    Text { anchors.centerIn: parent; text: modelData.t; color: root.textDim; font.family: Theme.fontFamily; font.pixelSize: 18 }
                                }
                            }
                        }
                    }

                    Column {
                        id: calGrid
                        width: parent.width
                        spacing: 4
                        readonly property real cellW: (width - 7 * 8) / 8

                        Row {
                            spacing: 8
                            Repeater {
                                model: ["WK", "M", "T", "W", "T", "F", "S", "S"]
                                delegate: Text {
                                    required property string modelData
                                    required property int index
                                    width: calGrid.cellW
                                    height: 26
                                    horizontalAlignment: Text.AlignHCenter
                                    verticalAlignment: Text.AlignVCenter
                                    text: modelData
                                    color: index === 0 ? root.textDimmer : (index >= 6 ? root.textDimmer : root.textDim)
                                    font.family: Theme.fontFamily
                                    font.pixelSize: index === 0 ? 11 : 12
                                    font.weight: Font.DemiBold
                                }
                            }
                        }

                        Repeater {
                            model: root.calendarWeeks(root.calShown, root.now, TodoStore.dueDays)
                            delegate: Row {
                                id: calWeek
                                required property var modelData
                                spacing: 8
                                Text {
                                    width: calGrid.cellW
                                    height: 30
                                    horizontalAlignment: Text.AlignHCenter
                                    verticalAlignment: Text.AlignVCenter
                                    text: calWeek.modelData.wk
                                    color: calWeek.modelData.current ? root.accent : root.textDimmer
                                    font.family: Theme.fontFamily
                                    font.pixelSize: 11
                                }
                                Repeater {
                                    model: calWeek.modelData.days
                                    delegate: Rectangle {
                                        required property var modelData
                                        width: calGrid.cellW
                                        height: 30
                                        radius: 2
                                        color: modelData.today ? root.accent : (calWeek.modelData.current ? Qt.rgba(1, 1, 1, 0.04) : "transparent")
                                        Text {
                                            anchors.centerIn: parent
                                            text: modelData.t
                                            color: modelData.today ? "#ffffff" : modelData.out ? root.textFaint : modelData.weekend ? root.textDim : root.textBright
                                            font.family: Theme.fontFamily
                                            font.pixelSize: 13
                                            font.weight: modelData.today ? Font.Bold : Font.Normal
                                        }
                                        Rectangle {
                                            visible: modelData.due !== ""
                                            anchors.horizontalCenter: parent.horizontalCenter
                                            anchors.bottom: parent.bottom
                                            anchors.bottomMargin: 2
                                            width: 4
                                            height: 4
                                            radius: 2
                                            opacity: modelData.out ? 0.5 : 1
                                            color: modelData.today ? "#ffffff"
                                                : modelData.due === "overdue" ? root.dueLate
                                                : modelData.due === "today" ? root.dueSoon
                                                : root.accent
                                        }
                                    }
                                }
                            }
                        }
                    }

                    Footer {
                        id: calFooter
                        Item {
                            width: calFooter.width
                            height: 28
                            Text {
                                anchors.left: parent.left
                                anchors.leftMargin: 2
                                anchors.verticalCenter: parent.verticalCenter
                                text: root.dayNames[root.now.getDay()] + ", " + root.now.getDate() + " " + root.monthNames[root.now.getMonth()]
                                color: root.textDim
                                font.family: Theme.fontFamily
                                font.pixelSize: 13
                            }
                            TextButton {
                                anchors.right: parent.right
                                anchors.verticalCenter: parent.verticalCenter
                                label: "Today"
                                onClicked: root.calOffset = 0
                            }
                        }
                    }
                }

                Dropdown {
                    id: todoDropdown
                    barScreen: barWin.screen
                    hover: hsTodo
                    align: "left"
                    minWidth: 380
                    // Gated on being open: todoComposing is shared by every screen's
                    // dropdown, and an off-screen window must never hold the
                    // compositor's keyboard grab.
                    wantsKeyboard: hsTodo.open && (root.todoComposing || root.todoExpandedId !== "")

                    onVisibleChanged: {
                        if (visible)
                            return;
                        root.todoDismiss();
                        newTaskInput.focus = false;
                        newDescInput.focus = false;
                    }

                    // The composer can only take focus once the popup is mapped,
                    // so a click on the bar icon hands off through a tick.
                    function focusComposer() { composerFocusTimer.restart(); }

                    function dismiss() {
                        root.todoDismiss();
                        newTaskInput.focus = false;
                        newDescInput.focus = false;
                        hsTodo.open = false;
                    }

                    Timer { id: composerFocusTimer; interval: 40; onTriggered: newTaskInput.forceActiveFocus() }

                    SectionHeader {
                        text: "TODO"
                        Row {
                            spacing: 0
                            Text {
                                text: TodoStore.openCount === 0 ? (TodoStore.tasks.length === 0 ? "" : "all done") : TodoStore.openCount + " open"
                                color: root.textDim
                                font.family: Theme.fontFamily
                                font.pixelSize: 13
                            }
                            Text {
                                visible: TodoStore.openCount > 0 && (TodoStore.overdueCount > 0 || TodoStore.dueTodayCount > 0)
                                text: " · "
                                color: root.textDimmer
                                font.family: Theme.fontFamily
                                font.pixelSize: 13
                            }
                            Text {
                                visible: TodoStore.openCount > 0 && (TodoStore.overdueCount > 0 || TodoStore.dueTodayCount > 0)
                                text: TodoStore.overdueCount > 0 ? TodoStore.overdueCount + " overdue" : TodoStore.dueTodayCount + " today"
                                color: TodoStore.overdueCount > 0 ? root.dueLate : root.dueSoon
                                font.family: Theme.fontFamily
                                font.pixelSize: 13
                            }
                        }
                    }

                    Text {
                        visible: TodoStore.tasks.length === 0
                        text: "nothing on the list"
                        color: root.textFaint
                        font.family: Theme.fontFamily
                        font.pixelSize: 13
                        topPadding: 4
                        bottomPadding: 2
                    }

                    Repeater {
                        model: TodoStore.openTasks
                        delegate: TodoRow {}
                    }

                    Item {
                        width: parent.width
                        height: 18
                        visible: TodoStore.doneTasks.length > 0

                        SectionLabel {
                            anchors.left: parent.left
                            anchors.bottom: parent.bottom
                            text: "DONE"
                        }
                        MenuButton {
                            anchors.right: parent.right
                            anchors.bottom: parent.bottom
                            width: 56
                            implicitHeight: 18
                            discrete: true
                            onClicked: TodoStore.clearDone()
                            Text { anchors.centerIn: parent; text: "clear"; color: root.textDimmer; font.family: Theme.fontFamily; font.pixelSize: 11 }
                        }
                    }

                    Repeater {
                        model: TodoStore.doneTasks
                        delegate: TodoRow {}
                    }

                    Item { width: parent.width; height: 2 }
                    Divider {}

                    Row {
                        id: composer
                        width: parent.width
                        spacing: 8
                        topPadding: 8

                        Rectangle {
                            width: composer.width - addBtn.width - composer.spacing
                            height: 32
                            radius: 2
                            color: root.bg
                            border.width: 1
                            border.color: newTaskInput.activeFocus ? root.accent : root.cardBorder

                            TextInput {
                                id: newTaskInput
                                anchors.fill: parent
                                anchors.leftMargin: 10
                                anchors.rightMargin: 10
                                verticalAlignment: TextInput.AlignVCenter
                                color: root.textDefault
                                font.family: Theme.fontFamily
                                font.pixelSize: 13
                                clip: true
                                // Scene focus alone isn't enough: wantsKeyboard follows
                                // todoComposing, and that is what actually gets the
                                // compositor to route keys here.
                                onActiveFocusChanged: if (activeFocus) root.todoComposing = true
                                KeyNavigation.tab: newDescInput
                                Keys.onReturnPressed: addBtn.clicked()
                                Keys.onEscapePressed: todoDropdown.dismiss()
                            }
                            Text {
                                anchors.left: parent.left
                                anchors.leftMargin: 8
                                anchors.verticalCenter: parent.verticalCenter
                                text: "Add a task..."
                                color: root.textFaint
                                font.family: Theme.fontFamily
                                font.pixelSize: 13
                                visible: newTaskInput.text === ""
                            }
                        }

                        TextButton {
                            id: addBtn
                            implicitHeight: 32
                            width: 80
                            icon: "+"
                            label: "Add"
                            textColor: "#ffffff"
                            color: hovered ? Qt.lighter(root.accent, 1.15) : root.accent
                            border.color: "transparent"
                            onClicked: {
                                if (newTaskInput.text.trim() === "") {
                                    newTaskInput.forceActiveFocus();
                                    return;
                                }
                                TodoStore.add(newTaskInput.text, newDue.stamp, newDescInput.text);
                                newTaskInput.text = "";
                                newDescInput.text = "";
                                newDue.clear();
                                newTaskInput.forceActiveFocus();
                            }
                        }
                    }

                    // Deadline and notes for the new task, both optional. Only in
                    // the way once the composer has the keyboard.
                    Row {
                        width: parent.width
                        visible: root.todoComposing
                        spacing: 8
                        topPadding: 2

                        Text {
                            height: 22
                            verticalAlignment: Text.AlignVCenter
                            text: "due"
                            color: root.textDimmer
                            font.family: Theme.fontFamily
                            font.pixelSize: 12
                        }

                        DueFields {
                            id: newDue
                            tabTarget: newTaskInput
                        }
                    }

                    Rectangle {
                        width: parent.width
                        visible: root.todoComposing
                        height: Math.max(40, newDescInput.implicitHeight + 16)
                        radius: 3
                        color: "transparent"
                        border.width: 1
                        border.color: newDescInput.activeFocus ? root.accent : root.hairline

                        TextEdit {
                            id: newDescInput
                            anchors.fill: parent
                            anchors.margins: 8
                            wrapMode: TextEdit.Wrap
                            selectByMouse: true
                            color: root.textDefault
                            font.family: Theme.fontFamily
                            font.pixelSize: 12
                            onActiveFocusChanged: if (activeFocus) root.todoComposing = true
                            // BeforeItem, or TextEdit swallows tab as a character.
                            KeyNavigation.priority: KeyNavigation.BeforeItem
                            KeyNavigation.tab: newDue.firstFocus
                            Keys.onEscapePressed: todoDropdown.dismiss()
                            // Enter belongs to the text here, so ctrl+enter adds.
                            Keys.onReturnPressed: event => {
                                if (event.modifiers & Qt.ControlModifier)
                                    addBtn.clicked();
                                else
                                    event.accepted = false;
                            }
                        }
                        Text {
                            anchors.left: parent.left
                            anchors.leftMargin: 8
                            anchors.top: parent.top
                            anchors.topMargin: 8
                            text: "description (optional)"
                            color: root.textFaint
                            font.family: Theme.fontFamily
                            font.pixelSize: 12
                            visible: newDescInput.text === ""
                        }
                    }
                }

                Dropdown {
                    barScreen: barWin.screen
                    hover: hsFeed
                    align: "left"
                    minWidth: root.feedRowWidth + 36

                    SectionHeader {
                        text: "FEEDS"
                        Row {
                            Text {
                                text: FeedStore.totalNew > 0 ? FeedStore.totalNew + " new" : "all caught up"
                                color: FeedStore.totalNew > 0 ? root.accent : root.textDim
                                font.family: Theme.fontFamily
                                font.pixelSize: 13
                            }
                            Text {
                                text: " · checked " + FeedStore.since(FeedStore.lastChecked)
                                color: root.textDimmer
                                font.family: Theme.fontFamily
                                font.pixelSize: 13
                            }
                        }
                    }

                    Text {
                        visible: FeedStore.totalNew === 0
                        text: "nothing new since you last looked"
                        color: root.textFaint
                        font.family: Theme.fontFamily
                        font.pixelSize: 13
                        topPadding: 4
                        bottomPadding: 2
                    }

                    Repeater {
                        model: FeedStore.newPosts.slice(0, 8)
                        delegate: PostRow {}
                    }

                    Text {
                        visible: FeedStore.totalNew > 8
                        text: "+ " + (FeedStore.totalNew - 8) + " more"
                        color: root.textFaint
                        font.family: Theme.fontFamily
                        font.pixelSize: 12
                        leftPadding: 22
                    }

                    Item { width: parent.width; height: 4 }
                    Divider {}

                    Text {
                        visible: FeedStore.config.length === 0
                        text: "add feeds to ~/.config/enigmaos/feeds"
                        color: root.textFaint
                        font.family: Theme.fontFamily
                        font.pixelSize: 13
                        topPadding: 6
                    }

                    Repeater {
                        model: FeedStore.view
                        delegate: FeedCategory {}
                    }

                    Footer {
                        TextButton { icon: ""; label: "Mark read"; onClicked: FeedStore.markSeen() }
                        TextButton { icon: ""; label: "Refresh"; onClicked: FeedStore.refresh() }
                        TextButton {
                            icon: "\uf013"
                            label: "Setup"
                            onClicked: {
                                FeedStore.configOpen = true;
                                hsFeed.open = false;
                            }
                        }
                        Text {
                            height: 28
                            verticalAlignment: Text.AlignVCenter
                            leftPadding: 6
                            text: FeedStore.fetching ? "fetching..." : "fetched " + FeedStore.since(FeedStore.lastFetched)
                            color: root.textFaint
                            font.family: Theme.fontFamily
                            font.pixelSize: 12
                        }
                    }
                }

                // ---------------- CENTER ----------------
                Row {
                    id: centerRow
                    anchors.centerIn: parent
                    spacing: 0

                    Rectangle {
                        width: cpuText.implicitWidth + 20
                        height: root.barHeight
                        color: hsCpu.open ? root.hoverBg : "transparent"
                        Text {
                            id: cpuText
                            anchors.centerIn: parent
                            text: Math.round(root.cpuPct) + "%"
                            color: root.textBright
                            font.family: Theme.fontFamily
                            font.pixelSize: 13
                        }
                        MouseArea {
                            anchors.fill: parent
                            hoverEnabled: true
                            onEntered: { hsCpu.enter(); topCpuProc.running = true; }
                            onExited: hsCpu.leave()
                        }
                    }

                    Row {
                        spacing: 2
                        leftPadding: 12
                        rightPadding: 12
                        anchors.verticalCenter: parent.verticalCenter

                        Repeater {
                            model: barWin.wsList
                            delegate: Rectangle {
                                id: wsDelegate
                                required property var modelData
                                width: 22
                                height: 20
                                color: modelData.active
                                    ? (barWin.isFocusedMonitor ? root.accent : Qt.rgba(root.accent.r, root.accent.g, root.accent.b, 0.35))
                                    : (wsMa.containsMouse ? root.hoverBg : "transparent")
                                Text {
                                    anchors.centerIn: parent
                                    text: wsDelegate.modelData.id
                                    color: "#ffffff"
                                    font.family: Theme.fontFamily
                                    font.pixelSize: 13
                                }
                                MouseArea {
                                    id: wsMa
                                    anchors.fill: parent
                                    hoverEnabled: true
                                    onClicked: wsDelegate.modelData.activate()
                                }
                            }
                        }
                    }

                    Rectangle {
                        width: ramText.implicitWidth + 24
                        height: root.barHeight
                        color: hsRam.open ? root.hoverBg : "transparent"
                        Text {
                            id: ramText
                            anchors.centerIn: parent
                            text: root.ramGiB.toFixed(1) + " GiB"
                            color: root.textBright
                            font.family: Theme.fontFamily
                            font.pixelSize: 13
                        }
                        MouseArea {
                            anchors.fill: parent
                            hoverEnabled: true
                            onEntered: { hsRam.enter(); topRamProc.running = true; }
                            onExited: hsRam.leave()
                        }
                    }
                }

                Dropdown {
                    barScreen: barWin.screen
                    hover: hsCpu
                    align: "center"
                    minWidth: 380

                    SectionLabel { text: "FANS"; visible: root.fans.length > 0 }
                    Repeater {
                        model: root.fans
                        delegate: Column {
                            required property var modelData
                            readonly property real frac: modelData.max > 0 ? modelData.rpm / modelData.max : 0
                            width: parent.width
                            spacing: 4
                            bottomPadding: 6
                            StatRow { label: modelData.label; value: String(modelData.rpm); unit: "rpm" }
                            Meter { frac: parent.frac; fill: parent.frac > 0.75 ? root.dueSoon : root.accent }
                        }
                    }

                    SectionLabel { text: "TEMPERATURES"; visible: root.temps.length > 0 }
                    Grid {
                        id: tempGrid
                        width: parent.width
                        columns: 2
                        columnSpacing: 32
                        Repeater {
                            model: root.temps
                            delegate: StatRow {
                                required property var modelData
                                width: (tempGrid.width - tempGrid.columnSpacing) / 2
                                label: modelData.label
                                value: Math.round(modelData.c) + "\u00b0"
                                valueColor: modelData.c >= 85 ? root.dueLate : modelData.c >= 70 ? root.dueSoon : root.textBright
                            }
                        }
                    }

                    SectionLabel { text: "CPU POWER"; visible: root.raplWatts["package-0"] !== undefined }
                    StatRow { visible: root.raplWatts["package-0"] !== undefined; label: "Package"; value: root.fmtNum(root.raplWatts["package-0"]); unit: "W" }
                    StatRow { visible: root.raplWatts["core"] !== undefined; label: "cores"; value: root.fmtNum(root.raplWatts["core"]); unit: "W"; sub: true }

                    Item {
                        width: parent.width
                        implicitHeight: topLbl.implicitHeight
                        SectionLabel { id: topLbl; text: "TOP PROCESSES" }
                        Text { anchors.right: parent.right; anchors.bottom: parent.bottom; anchors.bottomMargin: 2; text: "% of one core"; color: root.textDimmer; font.family: Theme.fontFamily; font.pixelSize: 12 }
                    }
                    Repeater {
                        model: root.topCpuList
                        delegate: ProcRow {
                            required property var modelData
                            name: modelData.name
                            count: modelData.count
                            value: modelData.pct
                            frac: modelData.v / root.topCpuMax
                        }
                    }
                }

                Dropdown {
                    barScreen: barWin.screen
                    hover: hsRam
                    align: "center"
                    minWidth: 340

                    SectionLabel { text: "MEMORY" }
                    Row {
                        spacing: 10
                        bottomPadding: 10
                        Text {
                            id: bigRam
                            text: root.ramGiB.toFixed(1)
                            color: root.textBright
                            font.family: Theme.fontFamily
                            font.pixelSize: 30
                            font.weight: Font.DemiBold
                        }
                        Text {
                            anchors.baseline: bigRam.baseline
                            text: "GiB used"
                            color: root.textDim
                            font.family: Theme.fontFamily
                            font.pixelSize: 14
                        }
                    }
                    Divider {}
                    SectionLabel { text: "BY PROCESS"; topPadding: 8 }
                    Repeater {
                        model: root.topRamList
                        delegate: ProcRow {
                            required property var modelData
                            name: modelData.name
                            count: modelData.count
                            value: modelData.num
                            unit: modelData.unit
                            frac: modelData.mib / root.topRamMax
                        }
                    }
                }

                // ---------------- RIGHT ----------------
                Row {
                    id: rightRow
                    anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                    spacing: 8

                    // VPN
                    Rectangle {
                        width: vpnRow.implicitWidth + 14
                        height: root.barHeight
                        color: hsVpn.open ? root.hoverBg : "transparent"
                        Row {
                            id: vpnRow
                            anchors.centerIn: parent
                            spacing: 5
                            Text { text: ""; color: root.accent; font.family: Theme.fontFamily; font.pixelSize: 13; visible: root.vpnEntries.length > 0 }
                            Repeater {
                                model: root.vpnEntries
                                delegate: Text {
                                    required property var modelData
                                    text: modelData.kind === "WG" ? "W" : modelData.kind === "TS" ? "T" : "O"
                                    color: root.accent
                                    font.family: Theme.fontFamily
                                    font.pixelSize: 12
                                }
                            }
                        }
                        MouseArea {
                            anchors.fill: parent
                            hoverEnabled: true
                            onEntered: hsVpn.enter()
                            onExited: hsVpn.leave()
                            onClicked: Quickshell.execDetached([root.repoScripts + "/qs-vpn"])
                        }
                    }

                    // Docker
                    Rectangle {
                        visible: root.dockerAvailable
                        width: dockerIcons.implicitWidth + 14
                        height: root.barHeight
                        color: hsDocker.open ? root.hoverBg : "transparent"
                        Row {
                            id: dockerIcons
                            anchors.centerIn: parent
                            spacing: 5
                            Text { text: ""; color: root.dockerRunning > 0 ? root.accent : root.textDim; font.family: Theme.fontFamily; font.pixelSize: 14 }
                            Text { text: root.dockerRunning; visible: root.dockerRunning > 0; color: root.accent; font.family: Theme.fontFamily; font.pixelSize: 12; anchors.verticalCenter: parent.verticalCenter }
                        }
                        MouseArea {
                            anchors.fill: parent
                            hoverEnabled: true
                            onEntered: hsDocker.enter()
                            onExited: hsDocker.leave()
                            onClicked: Quickshell.execDetached([root.repoScripts + "/qs-docker"])
                        }
                    }

                    // Keyboard layout
                    Rectangle {
                        width: kbText.implicitWidth + 16
                        height: root.barHeight
                        color: kbMa.containsMouse ? root.hoverBg : "transparent"
                        Text {
                            id: kbText
                            anchors.centerIn: parent
                            text: root.kbLayout
                            color: root.textBright
                            font.family: Theme.fontFamily
                            font.pixelSize: 13
                        }
                        MouseArea {
                            id: kbMa
                            anchors.fill: parent
                            hoverEnabled: true
                            onClicked: {
                                Quickshell.execDetached(["hyprctl", "switchxkblayout", "all", "next"]);
                                refreshKbTimer.start();
                            }
                        }
                        Timer { id: refreshKbTimer; interval: 150; onTriggered: root.refreshKeyboard() }
                    }

                    // Volume
                    Rectangle {
                        width: volRow.implicitWidth + 16
                        height: root.barHeight
                        color: hsVol.open ? root.hoverBg : "transparent"
                        Row {
                            id: volRow
                            anchors.centerIn: parent
                            spacing: 5
                            Text {
                                text: Pipewire.defaultAudioSink && Pipewire.defaultAudioSink.audio && Pipewire.defaultAudioSink.audio.muted ? "" : ""
                                color: root.textDefault
                                font.family: Theme.fontFamily
                                font.pixelSize: 15
                            }
                            Text { text: root.volumePct() + "%"; color: root.textDefault; font.family: Theme.fontFamily; font.pixelSize: 13 }
                        }
                        MouseArea {
                            anchors.fill: parent
                            hoverEnabled: true
                            onEntered: hsVol.enter()
                            onExited: hsVol.leave()
                            onClicked: if (Pipewire.defaultAudioSink && Pipewire.defaultAudioSink.audio)
                                Pipewire.defaultAudioSink.audio.muted = !Pipewire.defaultAudioSink.audio.muted
                            onWheel: wheel => {
                                const sink = Pipewire.defaultAudioSink;
                                if (!sink || !sink.audio) return;
                                const delta = wheel.angleDelta.y > 0 ? 0.02 : -0.02;
                                sink.audio.volume = Math.max(0, Math.min(1, sink.audio.volume + delta));
                            }
                        }
                    }

                    // Bluetooth
                    Rectangle {
                        width: 34
                        height: root.barHeight
                        color: hsBt.open ? root.hoverBg : "transparent"
                        Text {
                            anchors.centerIn: parent
                            text: ""
                            color: Bluetooth.defaultAdapter && Bluetooth.defaultAdapter.enabled ? root.accent : root.textDimmer
                            font.family: Theme.fontFamily
                            font.pixelSize: 15
                        }
                        MouseArea {
                            anchors.fill: parent
                            hoverEnabled: true
                            onEntered: hsBt.enter()
                            onExited: hsBt.leave()
                        }
                    }

                    // Network
                    Rectangle {
                        width: 34
                        height: root.barHeight
                        color: hsNet.open ? root.hoverBg : "transparent"
                        Text {
                            anchors.centerIn: parent
                            text: root.netKind === "ethernet" ? "" : ""
                            color: root.textDefault
                            font.family: Theme.fontFamily
                            font.pixelSize: 15
                        }
                        MouseArea {
                            anchors.fill: parent
                            hoverEnabled: true
                            onEntered: { hsNet.enter(); netProc.running = true; }
                            onExited: hsNet.leave()
                        }
                    }

                    // Battery / power
                    Rectangle {
                        width: powRow.implicitWidth + 18
                        height: root.barHeight
                        color: hsPow.open ? root.hoverBg : "transparent"
                        Row {
                            id: powRow
                            anchors.centerIn: parent
                            spacing: 5
                            Text {
                                text: UPower.displayDevice && UPower.displayDevice.state === UPowerDeviceState.Charging ? "󰂄" : "󰁹"
                                color: root.textDefault
                                font.family: Theme.fontFamily
                                font.pixelSize: 15
                            }
                            Text {
                                text: UPower.displayDevice ? Math.round(UPower.displayDevice.percentage * 100) + "%" : "?"
                                color: root.textDefault
                                font.family: Theme.fontFamily
                                font.pixelSize: 13
                            }
                        }
                        MouseArea {
                            anchors.fill: parent
                            hoverEnabled: true
                            onEntered: hsPow.enter()
                            onExited: hsPow.leave()
                        }
                    }
                }

                Dropdown {
                    barScreen: barWin.screen
                    hover: hsVpn
                    align: "right"
                    minWidth: 300

                    SectionLabel { text: "VPN" }
                    Repeater {
                        model: root.vpnEntries
                        delegate: Item {
                            id: vpnItem
                            required property var modelData
                            width: parent.width
                            implicitWidth: 18 + Math.max(vpnName.implicitWidth, vpnIp.implicitWidth) + 24 + 28
                            implicitHeight: 42
                            Rectangle { anchors.verticalCenter: parent.verticalCenter; width: 8; height: 8; radius: 4; color: root.ok }
                            Column {
                                x: 18
                                anchors.verticalCenter: parent.verticalCenter
                                spacing: 2
                                Text { id: vpnName; text: vpnItem.modelData.iface; color: root.textBright; font.family: Theme.fontFamily; font.pixelSize: 14; font.weight: Font.DemiBold }
                                Text { id: vpnIp; text: vpnItem.modelData.detail; color: root.textDim; font.family: Theme.fontFamily; font.pixelSize: 13 }
                            }
                            MenuButton {
                                anchors.right: parent.right
                                anchors.verticalCenter: parent.verticalCenter
                                width: 28
                                implicitHeight: 28
                                discrete: true
                                onClicked: Quickshell.execDetached(["wl-copy", vpnItem.modelData.detail])
                                Text { anchors.centerIn: parent; text: ""; color: root.textDim; font.family: Theme.fontFamily; font.pixelSize: 13 }
                            }
                        }
                    }
                    Text {
                        visible: root.vpnEntries.length === 0
                        text: "no active VPN connections"
                        color: root.textFaint
                        font.family: Theme.fontFamily
                        font.pixelSize: 13
                    }
                }

                Dropdown {
                    id: dockerDropdown
                    barScreen: barWin.screen
                    hover: hsDocker
                    align: "right"
                    minWidth: 340
                    Flickable {
                        id: dockerFlick
                        x: -8
                        width: parent.width + 16
                        implicitWidth: dockerDropdown.naturalWidth(dockerCol)
                        height: Math.min(contentHeight, dockerDropdown.height - 32)
                        contentHeight: dockerCol.height
                        clip: true
                        boundsBehavior: Flickable.StopAtBounds
                        ScrollBar.vertical: ScrollBar {
                            policy: dockerFlick.contentHeight > dockerFlick.height ? ScrollBar.AlwaysOn : ScrollBar.AlwaysOff
                            width: 4
                            padding: 0
                            x: dockerFlick.width - width
                            background: null
                            contentItem: Rectangle {
                                radius: 2
                                color: parent.pressed ? root.textDim : root.textFaint
                            }
                        }

                        Column {
                            id: dockerCol
                            x: 8
                            width: dockerFlick.width - 16
                            spacing: 6
                            Item {
                                width: parent.width
                                visible: root.dockerRunning > 0
                                implicitWidth: runningLbl.implicitWidth + 16 + runningBtns.implicitWidth
                                implicitHeight: Math.max(runningLbl.implicitHeight, runningBtns.implicitHeight)
                                SectionLabel { id: runningLbl; text: "RUNNING"; anchors.verticalCenter: parent.verticalCenter }
                                Row {
                                    id: runningBtns
                                    anchors.right: parent.right
                                    anchors.verticalCenter: parent.verticalCenter
                                    spacing: 4
                                    TextButton { discrete: true; implicitHeight: 24; icon: ""; label: "restart all"; textColor: root.textDim; onClicked: root.dockerAction("restart", root.dockerList.filter(c => c.running)) }
                                    TextButton { discrete: true; implicitHeight: 24; icon: ""; label: "stop all"; textColor: root.textDim; onClicked: root.dockerAction("stop", root.dockerList.filter(c => c.running)) }
                                }
                            }
                            Repeater {
                                model: root.dockerList.filter(c => c.running)
                                delegate: DockerRow {}
                            }
                            Divider { visible: root.dockerRunning > 0 && root.dockerRunning < root.dockerList.length }
                            Item {
                                width: parent.width
                                visible: root.dockerRunning < root.dockerList.length
                                implicitWidth: stoppedLbl.implicitWidth + 16 + stoppedBtns.implicitWidth
                                implicitHeight: Math.max(stoppedLbl.implicitHeight, stoppedBtns.implicitHeight)
                                SectionLabel { id: stoppedLbl; text: "STOPPED"; anchors.verticalCenter: parent.verticalCenter }
                                Row {
                                    id: stoppedBtns
                                    anchors.right: parent.right
                                    anchors.verticalCenter: parent.verticalCenter
                                    spacing: 4
                                    TextButton { discrete: true; implicitHeight: 24; icon: ""; label: "start all"; textColor: root.textDim; onClicked: root.dockerAction("start", root.dockerList.filter(c => !c.running)) }
                                }
                            }
                            Repeater {
                                model: root.dockerList.filter(c => !c.running)
                                delegate: DockerRow {}
                            }
                            Text {
                                visible: root.dockerList.length === 0
                                text: "no containers"
                                color: root.textFaint
                                font.family: Theme.fontFamily
                                font.pixelSize: 13
                            }
                        }
                    }
                }

                Dropdown {
                    id: volDropdown
                    barScreen: barWin.screen
                    hover: hsVol
                    align: "right"
                    minWidth: 292

                    readonly property var appStreams: Pipewire.nodes.values.filter(n => n.isStream && n.isSink && n.audio)
                    function appName(n) {
                        return n.properties && n.properties["application.name"] ? n.properties["application.name"] : n.name;
                    }
                    // One name column shared by all application rows so their sliders
                    // line up, sized to the longest name (monospace font, so the
                    // longest by character count is the widest) and capped so one
                    // absurd name can't eat the whole popup.
                    TextMetrics {
                        id: appNameMetrics
                        font.family: Theme.fontFamily
                        font.pixelSize: 13
                        text: volDropdown.appStreams.map(n => volDropdown.appName(n)).reduce((a, b) => b.length > a.length ? b : a, "")
                    }
                    readonly property int appNameColWidth: Math.min(Math.ceil(appNameMetrics.advanceWidth) + 1, 240)

                    readonly property var sinkAudio: Pipewire.defaultAudioSink ? Pipewire.defaultAudioSink.audio : null
                    readonly property bool muted: sinkAudio !== null && sinkAudio.muted

                    SectionHeader {
                        text: "OUTPUT"
                        Text {
                            text: volDropdown.muted ? "muted" : root.volumePct() + "%"
                            color: volDropdown.muted ? root.accent : root.textBright
                            font.family: Theme.fontFamily
                            font.pixelSize: 14
                        }
                    }

                    Item {
                        width: parent.width
                        height: 32
                        MenuButton {
                            id: muteBtn
                            anchors.left: parent.left
                            anchors.leftMargin: -6
                            anchors.verticalCenter: parent.verticalCenter
                            width: 30
                            implicitHeight: 28
                            discrete: true
                            onClicked: if (volDropdown.sinkAudio) volDropdown.sinkAudio.muted = !volDropdown.sinkAudio.muted
                            Text {
                                anchors.centerIn: parent
                                text: volDropdown.muted ? "" : ""
                                color: volDropdown.muted ? root.accent : root.textDim
                                font.family: Theme.fontFamily
                                font.pixelSize: 15
                            }
                        }
                        Slider {
                            anchors.left: muteBtn.right
                            anchors.leftMargin: 10
                            anchors.right: parent.right
                            anchors.verticalCenter: parent.verticalCenter
                            value: root.volumePct() / 100
                            onMoved: v => {
                                if (!volDropdown.sinkAudio) return;
                                volDropdown.sinkAudio.volume = v;
                                volDropdown.sinkAudio.muted = false;
                            }
                        }
                    }

                    SectionLabel { text: "DEVICE"; topPadding: 8 }
                    Repeater {
                        model: Pipewire.nodes.values.filter(n => n.isSink && !n.isStream)
                        delegate: MenuButton {
                            id: sinkRow
                            required property var modelData
                            readonly property bool active: modelData === Pipewire.defaultAudioSink
                            x: -8
                            width: parent.width + 16
                            implicitHeight: 36
                            implicitWidth: 30 + sinkName.implicitWidth + 8 + 20 + 2 * contentInset
                            discrete: true
                            onClicked: Pipewire.preferredDefaultAudioSink = modelData
                            Text {
                                id: sinkIcon
                                width: 20
                                anchors.left: parent.left
                                anchors.verticalCenter: parent.verticalCenter
                                horizontalAlignment: Text.AlignHCenter
                                text: sinkRow.modelData.name.startsWith("bluez") ? "" : ""
                                color: root.textDim
                                font.family: Theme.fontFamily
                                font.pixelSize: 15
                            }
                            Text {
                                id: sinkName
                                anchors.left: sinkIcon.right
                                anchors.leftMargin: 10
                                anchors.right: sinkCheck.left
                                anchors.rightMargin: 8
                                anchors.verticalCenter: parent.verticalCenter
                                text: sinkRow.modelData.description || sinkRow.modelData.name
                                color: sinkRow.active ? root.textBright : root.textDefault
                                font.family: Theme.fontFamily
                                font.pixelSize: 14
                                elide: Text.ElideRight
                            }
                            Text {
                                id: sinkCheck
                                width: 20
                                anchors.right: parent.right
                                anchors.verticalCenter: parent.verticalCenter
                                horizontalAlignment: Text.AlignHCenter
                                text: sinkRow.active ? "" : ""
                                color: root.accent
                                font.family: Theme.fontFamily
                                font.pixelSize: 13
                            }
                        }
                    }

                    SectionLabel { text: "APPLICATIONS"; topPadding: 8; visible: volDropdown.appStreams.length > 0 }
                    Repeater {
                        model: volDropdown.appStreams
                        delegate: Item {
                            id: appRow
                            required property var modelData
                            width: parent.width
                            height: 30
                            implicitWidth: volDropdown.appNameColWidth + 12 + 100 + 12 + appPct.width
                            Text {
                                id: appName
                                anchors.left: parent.left
                                anchors.verticalCenter: parent.verticalCenter
                                width: volDropdown.appNameColWidth
                                text: volDropdown.appName(appRow.modelData)
                                color: root.textDefault
                                font.family: Theme.fontFamily
                                font.pixelSize: 14
                                elide: Text.ElideRight
                            }
                            Slider {
                                anchors.left: appName.right
                                anchors.leftMargin: 12
                                anchors.right: appPct.left
                                anchors.rightMargin: 12
                                anchors.verticalCenter: parent.verticalCenter
                                value: appRow.modelData.audio.volume
                                onMoved: v => appRow.modelData.audio.volume = v
                            }
                            Text {
                                id: appPct
                                anchors.right: parent.right
                                anchors.verticalCenter: parent.verticalCenter
                                text: Math.round(appRow.modelData.audio.volume * 100) + "%"
                                color: root.textDim
                                font.family: Theme.fontFamily
                                font.pixelSize: 13
                                width: 40
                                horizontalAlignment: Text.AlignRight
                            }
                        }
                    }

                    Footer {
                        TextButton { label: "pavucontrol"; external: true; onClicked: Quickshell.execDetached(["pavucontrol"]) }
                    }
                }

                Dropdown {
                    barScreen: barWin.screen
                    id: btDropdown
                    hover: hsBt
                    align: "right"
                    minWidth: 330

                    readonly property var adapter: Bluetooth.defaultAdapter
                    function btIcon(d) {
                        const i = d.icon || "";
                        if (i.includes("keyboard")) return "";
                        if (i.includes("mouse")) return "󰍽";
                        if (i.includes("headset") || i.includes("headphone")) return "";
                        if (i.startsWith("audio")) return "󰓃";
                        if (i.includes("phone")) return "";
                        return "";
                    }

                    SectionHeader {
                        text: "BLUETOOTH"
                        Toggle {
                            checked: btDropdown.adapter !== null && btDropdown.adapter.enabled
                            onToggled: if (btDropdown.adapter) btDropdown.adapter.enabled = !btDropdown.adapter.enabled
                        }
                    }

                    Repeater {
                        model: Bluetooth.devices.values.filter(d => d.connected)
                        delegate: Card {
                            id: btCard
                            required property var modelData
                            implicitWidth: 24 + 34 + btCardName.implicitWidth + 16 + btDisc.implicitWidth
                            Item {
                                width: parent.width
                                height: 40
                                Text {
                                    width: 24
                                    anchors.left: parent.left
                                    anchors.verticalCenter: parent.verticalCenter
                                    horizontalAlignment: Text.AlignHCenter
                                    text: btDropdown.btIcon(btCard.modelData)
                                    color: root.accent
                                    font.family: Theme.fontFamily
                                    font.pixelSize: 17
                                }
                                Column {
                                    x: 34
                                    anchors.verticalCenter: parent.verticalCenter
                                    width: parent.width - x - btDisc.width - 12
                                    spacing: 2
                                    Text { id: btCardName; width: parent.width; elide: Text.ElideRight; text: btCard.modelData.name || btCard.modelData.deviceName; color: root.textBright; font.family: Theme.fontFamily; font.pixelSize: 14; font.weight: Font.DemiBold }
                                    Text { text: btCard.modelData.batteryAvailable ? "Connected · " + Math.round(btCard.modelData.battery * 100) + "%" : "Connected"; color: root.ok; font.family: Theme.fontFamily; font.pixelSize: 13 }
                                }
                                TextButton {
                                    id: btDisc
                                    anchors.right: parent.right
                                    anchors.verticalCenter: parent.verticalCenter
                                    label: "Disconnect"
                                    onClicked: btCard.modelData.disconnect()
                                }
                            }
                        }
                    }

                    SectionLabel { text: "PAIRED"; topPadding: 8; visible: btPaired.count > 0 }
                    Repeater {
                        id: btPaired
                        model: Bluetooth.devices.values.filter(d => d.paired && !d.connected)
                        delegate: MenuButton {
                            id: btRow
                            required property var modelData
                            readonly property bool busy: modelData.state === BluetoothDeviceState.Connecting
                            x: -8
                            width: parent.width + 16
                            implicitHeight: 36
                            implicitWidth: 34 + btName.implicitWidth + 12 + btAction.implicitWidth + 2 * contentInset
                            discrete: true
                            color: hovered ? Qt.rgba(1, 1, 1, 0.04) : "transparent"
                            border.color: "transparent"
                            onClicked: modelData.connect()
                            Text {
                                id: btIconText
                                width: 24
                                anchors.left: parent.left
                                anchors.verticalCenter: parent.verticalCenter
                                horizontalAlignment: Text.AlignHCenter
                                text: btDropdown.btIcon(btRow.modelData)
                                color: root.textDim
                                font.family: Theme.fontFamily
                                font.pixelSize: 16
                            }
                            Text {
                                id: btName
                                anchors.left: btIconText.right
                                anchors.leftMargin: 10
                                anchors.right: btAction.left
                                anchors.rightMargin: 12
                                anchors.verticalCenter: parent.verticalCenter
                                text: btRow.modelData.name || btRow.modelData.deviceName
                                color: root.textDefault
                                font.family: Theme.fontFamily
                                font.pixelSize: 14
                                elide: Text.ElideRight
                            }
                            Text {
                                id: btAction
                                anchors.right: parent.right
                                anchors.verticalCenter: parent.verticalCenter
                                visible: btRow.hovered || btRow.busy
                                text: btRow.busy ? "Connecting…" : "Connect"
                                color: root.textDim
                                font.family: Theme.fontFamily
                                font.pixelSize: 13
                            }
                        }
                    }

                    Footer {
                        TextButton {
                            readonly property bool scanning: btDropdown.adapter !== null && btDropdown.adapter.discovering
                            icon: ""
                            label: scanning ? "Scanning…" : "Scan"
                            enabled: !scanning
                            onClicked: if (btDropdown.adapter) btDropdown.adapter.discovering = true
                        }
                        TextButton { label: "qs-bluetooth"; external: true; onClicked: Quickshell.execDetached([root.repoScripts + "/qs-bluetooth"]) }
                    }
                }

                Dropdown {
                    barScreen: barWin.screen
                    id: netDropdown
                    hover: hsNet
                    align: "right"
                    minWidth: 340
                    wantsKeyboard: root.wifiExpandedSsid !== "" && root.wifiExpandedNeedsPassword

                    function signalIcon(s) {
                        const n = Number(s);
                        return n >= 75 ? "󰤨" : n >= 50 ? "󰤥" : n >= 25 ? "󰤢" : "󰤟";
                    }
                    function securityLabel(sec) {
                        if (sec.includes("802.1X")) return "802.1X";
                        if (sec.includes("WPA3")) return "WPA3";
                        if (sec.includes("WPA2")) return "WPA2";
                        if (sec.includes("WPA")) return "WPA";
                        if (sec.includes("WEP")) return "WEP";
                        return "Open";
                    }
                    readonly property var activeWifi: root.netWifiList.find(w => w.active) || null
                    readonly property var activeDev: activeWifi ? (root.netWifiDevList.find(d => d.conn === activeWifi.ssid) || root.netWifiDevList[0] || null) : null

                    Repeater {
                        model: root.netWiredList
                        delegate: Column {
                            required property var modelData
                            required property int index
                            width: parent.width
                            spacing: 4
                            bottomPadding: 6
                            SectionLabel { text: "WIRED · " + modelData.dev + (modelData.connecting ? " · CONNECTING" : ""); topPadding: index > 0 ? 6 : 0 }
                            Repeater {
                                model: modelData.addrs
                                delegate: Row {
                                    required property var modelData
                                    width: parent.width
                                    Text { text: modelData.kind; color: root.textDim; font.family: Theme.fontFamily; font.pixelSize: 13; width: parent.width - 150 }
                                    CopyText { text: modelData.cidr; width: 150; horizontalAlignment: Text.AlignRight }
                                }
                            }
                            Text {
                                visible: modelData.addrs.length === 0
                                text: "no ipv4 address"
                                color: root.textFaint
                                font.family: Theme.fontFamily
                                font.pixelSize: 13
                            }
                            Row {
                                width: parent.width
                                Text { text: "gateway"; color: root.textDim; font.family: Theme.fontFamily; font.pixelSize: 13; width: parent.width - 120 }
                                CopyText { text: modelData.gw; width: 120; horizontalAlignment: Text.AlignRight }
                            }
                        }
                    }

                    SectionHeader {
                        text: "WI-FI"
                        Toggle {
                            checked: root.wifiRadio
                            onToggled: {
                                root.wifiRadio = !root.wifiRadio;
                                Quickshell.execDetached(["nmcli", "radio", "wifi", root.wifiRadio ? "on" : "off"]);
                                wifiRefreshTimer.restart();
                            }
                        }
                    }
                    Timer { id: wifiRefreshTimer; interval: 2500; onTriggered: netProc.running = true }

                    Card {
                        visible: netDropdown.activeWifi !== null
                        implicitWidth: 24 + 34 + activeSsid.implicitWidth + 16 + 80
                        Item {
                            width: parent.width
                            height: 26
                            Text {
                                width: 24
                                anchors.left: parent.left
                                anchors.verticalCenter: parent.verticalCenter
                                horizontalAlignment: Text.AlignHCenter
                                text: netDropdown.activeWifi ? netDropdown.signalIcon(netDropdown.activeWifi.signal) : ""
                                color: root.accent
                                font.family: Theme.fontFamily
                                font.pixelSize: 17
                            }
                            Text {
                                id: activeSsid
                                x: 34
                                anchors.verticalCenter: parent.verticalCenter
                                width: parent.width - x - activeState.width - 12
                                elide: Text.ElideRight
                                text: netDropdown.activeWifi ? netDropdown.activeWifi.ssid : ""
                                color: root.textBright
                                font.family: Theme.fontFamily
                                font.pixelSize: 14
                                font.weight: Font.DemiBold
                            }
                            Text {
                                id: activeState
                                anchors.right: parent.right
                                anchors.verticalCenter: parent.verticalCenter
                                text: "Connected"
                                color: root.ok
                                font.family: Theme.fontFamily
                                font.pixelSize: 13
                            }
                        }
                        Column {
                            x: 34
                            width: parent.width - 34
                            spacing: 4
                            topPadding: 2
                            bottomPadding: 4
                            Repeater {
                                model: netDropdown.activeDev ? [
                                    ["IPv4", netDropdown.activeDev.ip4],
                                    ["Gateway", netDropdown.activeDev.gw],
                                    ["Interface", netDropdown.activeDev.dev]
                                ] : []
                                delegate: Row {
                                    required property var modelData
                                    Text { width: 90; text: modelData[0]; color: root.textDim; font.family: Theme.fontFamily; font.pixelSize: 13 }
                                    CopyText { text: modelData[1] }
                                }
                            }
                        }
                        Row {
                            x: 34
                            spacing: 8
                            bottomPadding: 2
                            TextButton {
                                label: "Disconnect"
                                onClicked: {
                                    Quickshell.execDetached([root.repoScripts + "/qs-wifi", "--disconnect"]);
                                    wifiRefreshTimer.restart();
                                }
                            }
                            TextButton {
                                label: "Forget"
                                visible: netDropdown.activeWifi !== null && netDropdown.activeWifi.saved
                                onClicked: {
                                    Quickshell.execDetached([root.repoScripts + "/qs-wifi", "--forget", netDropdown.activeWifi.ssid]);
                                    wifiRefreshTimer.restart();
                                }
                            }
                        }
                    }

                    SectionLabel { text: "AVAILABLE"; topPadding: 8; visible: root.wifiRadio && root.netWifiList.some(w => !w.active) }
                    Flickable {
                        id: wifiFlick
                        x: -8
                        width: parent.width + 16
                        implicitWidth: netDropdown.naturalWidth(wifiList)
                        height: Math.min(contentHeight, 420)
                        contentHeight: wifiList.height
                        clip: true
                        boundsBehavior: Flickable.StopAtBounds
                        ScrollBar.vertical: ScrollBar {
                            policy: wifiFlick.contentHeight > wifiFlick.height ? ScrollBar.AlwaysOn : ScrollBar.AlwaysOff
                            width: 4
                            padding: 0
                            x: wifiFlick.width - width
                            background: null
                            contentItem: Rectangle {
                                radius: 2
                                color: parent.pressed ? root.textDim : root.textFaint
                            }
                        }

                        Column {
                            id: wifiList
                            x: 8
                            width: wifiFlick.width - 16
                            Repeater {
                                model: root.wifiRadio ? root.netWifiList.filter(w => !w.active) : []
                                delegate: Column {
                                    id: wifiRow
                                    required property var modelData
                                    readonly property bool expanded: root.wifiExpandedSsid === modelData.ssid
                                    readonly property string sec: netDropdown.securityLabel(modelData.security)
                                    width: parent.width
                                    spacing: 0

                                    MenuButton {
                                        id: wifiBtn
                                        x: -8
                                        width: parent.width + 16
                                        implicitHeight: 36
                                        implicitWidth: 34 + ssidText.implicitWidth + 12 + secText.width + 8 + 16 + 2 * contentInset
                                        discrete: true
                                        color: hovered || wifiRow.expanded ? Qt.rgba(1, 1, 1, 0.04) : "transparent"
                                        border.color: "transparent"
                                        onClicked: {
                                            root.wifiExpandedSsid = wifiRow.expanded ? "" : wifiRow.modelData.ssid;
                                            root.wifiExpandedNeedsPassword = !wifiRow.modelData.saved && wifiRow.sec !== "Open";
                                            root.wifiShowPassword = false;
                                        }
                                        Text {
                                            id: sigIcon
                                            width: 24
                                            anchors.left: parent.left
                                            anchors.verticalCenter: parent.verticalCenter
                                            horizontalAlignment: Text.AlignHCenter
                                            text: netDropdown.signalIcon(wifiRow.modelData.signal)
                                            color: Number(wifiRow.modelData.signal) >= 25 ? root.textDefault : root.textDimmer
                                            font.family: Theme.fontFamily
                                            font.pixelSize: 16
                                        }
                                        Text {
                                            id: ssidText
                                            anchors.left: sigIcon.right
                                            anchors.leftMargin: 10
                                            anchors.right: secText.left
                                            anchors.rightMargin: 12
                                            anchors.verticalCenter: parent.verticalCenter
                                            text: wifiRow.modelData.ssid
                                            color: root.textDefault
                                            font.family: Theme.fontFamily
                                            font.pixelSize: 14
                                            elide: Text.ElideRight
                                        }
                                        Text {
                                            id: secText
                                            width: 52
                                            anchors.right: lockIcon.left
                                            anchors.rightMargin: 8
                                            anchors.verticalCenter: parent.verticalCenter
                                            horizontalAlignment: Text.AlignRight
                                            text: wifiRow.sec
                                            color: root.textDim
                                            font.family: Theme.fontFamily
                                            font.pixelSize: 12
                                        }
                                        Text {
                                            id: lockIcon
                                            width: 16
                                            anchors.right: parent.right
                                            anchors.verticalCenter: parent.verticalCenter
                                            horizontalAlignment: Text.AlignHCenter
                                            text: wifiRow.sec === "Open" ? "" : ""
                                            color: root.textDim
                                            font.family: Theme.fontFamily
                                            font.pixelSize: 12
                                        }
                                    }

                                    Column {
                                        width: parent.width
                                        visible: wifiRow.expanded
                                        topPadding: 4
                                        bottomPadding: 8
                                        leftPadding: 34
                                        spacing: 8
                                        onVisibleChanged: if (visible && root.wifiExpandedNeedsPassword) pwInput.forceActiveFocus()

                                        Rectangle {
                                            width: parent.width - parent.leftPadding
                                            height: 30
                                            radius: 2
                                            visible: root.wifiExpandedNeedsPassword
                                            color: root.bg
                                            border.width: 1
                                            border.color: pwInput.activeFocus ? root.accent : root.cardBorder

                                            TextInput {
                                                id: pwInput
                                                anchors.fill: parent
                                                anchors.leftMargin: 10
                                                anchors.rightMargin: 10
                                                verticalAlignment: TextInput.AlignVCenter
                                                color: root.textDefault
                                                font.family: Theme.fontFamily
                                                font.pixelSize: 13
                                                clip: true
                                                echoMode: root.wifiShowPassword ? TextInput.Normal : TextInput.Password
                                                passwordCharacter: "•"
                                                Keys.onReturnPressed: connectBtn.clicked()
                                                Keys.onEscapePressed: root.wifiExpandedSsid = ""
                                            }
                                            Text {
                                                anchors.left: parent.left
                                                anchors.leftMargin: 10
                                                anchors.verticalCenter: parent.verticalCenter
                                                text: "Password"
                                                color: root.textFaint
                                                font.family: Theme.fontFamily
                                                font.pixelSize: 13
                                                visible: pwInput.text === "" && !pwInput.activeFocus
                                            }
                                        }

                                        Row {
                                            spacing: 8

                                            TextButton {
                                                id: connectBtn
                                                label: "Connect"
                                                onClicked: {
                                                    Quickshell.execDetached([root.repoScripts + "/qs-wifi", "--connect", wifiRow.modelData.ssid, pwInput.text]);
                                                    root.wifiExpandedSsid = "";
                                                    wifiRefreshTimer.restart();
                                                }
                                            }
                                            TextButton {
                                                visible: root.wifiExpandedNeedsPassword
                                                discrete: true
                                                label: root.wifiShowPassword ? "Hide" : "Show"
                                                textColor: root.textDim
                                                onClicked: root.wifiShowPassword = !root.wifiShowPassword
                                            }
                                            TextButton {
                                                visible: wifiRow.modelData.saved
                                                label: "Forget"
                                                onClicked: {
                                                    Quickshell.execDetached([root.repoScripts + "/qs-wifi", "--forget", wifiRow.modelData.ssid]);
                                                    root.wifiExpandedSsid = "";
                                                    wifiRefreshTimer.restart();
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }

                    Item { width: 1; height: 2 }
                    Divider {}

                    SectionLabel { text: "VPN"; topPadding: 8; visible: root.netVpnList.length > 0 }
                    Repeater {
                        model: root.netVpnList
                        delegate: Column {
                            required property var modelData
                            width: parent.width
                            spacing: 4
                            Item {
                                width: parent.width
                                implicitWidth: 18 + vpnDev.implicitWidth + 24 + vpnAddr.implicitWidth
                                height: 24
                                Rectangle { anchors.verticalCenter: parent.verticalCenter; width: 8; height: 8; radius: 4; color: root.ok }
                                Text { id: vpnDev; x: 18; anchors.verticalCenter: parent.verticalCenter; text: modelData.dev; color: root.textBright; font.family: Theme.fontFamily; font.pixelSize: 14 }
                                Text { id: vpnAddr; anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter; text: modelData.ip4; color: root.textBright; font.family: Theme.fontFamily; font.pixelSize: 13 }
                            }
                            Row {
                                width: parent.width
                                Text { leftPadding: 18; text: "Routes"; color: root.textDim; font.family: Theme.fontFamily; font.pixelSize: 13; width: 90 }
                                Text { text: modelData.routes === "-" ? "none" : modelData.routes; color: root.textDim; font.family: Theme.fontFamily; font.pixelSize: 13; width: parent.width - 90; horizontalAlignment: Text.AlignRight; wrapMode: Text.Wrap }
                            }
                        }
                    }

                    Row {
                        spacing: 8
                        topPadding: 8
                        TextButton { label: "nmtui"; external: true; onClicked: Quickshell.execDetached(["kitty", "--class", "nmtui-popup", "-e", "nmtui"]) }
                        TextButton { label: "qs-wifi"; external: true; onClicked: Quickshell.execDetached([root.repoScripts + "/qs-wifi"]) }
                    }
                }

                Dropdown {
                    barScreen: barWin.screen
                    hover: hsPow
                    align: "right"
                    minWidth: 340

                    Item {
                        width: parent.width
                        implicitHeight: 24
                        SectionLabel { anchors.verticalCenter: parent.verticalCenter; text: "POWER DRAW" }
                        Rectangle {
                            readonly property var dev: UPower.displayDevice
                            readonly property int st: dev ? dev.state : -1
                            readonly property bool draining: st === UPowerDeviceState.Discharging
                            anchors.right: parent.right
                            anchors.verticalCenter: parent.verticalCenter
                            width: pill.implicitWidth + 20
                            height: 24
                            radius: 12
                            color: draining ? Qt.rgba(0.85, 0.65, 0.36, 0.16) : root.okBg
                            Row {
                                id: pill
                                anchors.centerIn: parent
                                spacing: 6
                                Text {
                                    text: parent.parent.st === UPowerDeviceState.Charging ? "󰂄" : parent.parent.draining ? "󰁹" : "󰚥"
                                    color: parent.parent.draining ? root.dueSoon : root.ok
                                    font.family: Theme.fontFamily
                                    font.pixelSize: 13
                                }
                                Text {
                                    text: parent.parent.st === UPowerDeviceState.Charging ? "Charging " + root.fmtWatts(parent.parent.dev.changeRate)
                                        : parent.parent.draining ? "Battery " + root.fmtWatts(parent.parent.dev.changeRate) : "On AC"
                                    color: parent.parent.draining ? root.dueSoon : root.ok
                                    font.family: Theme.fontFamily
                                    font.pixelSize: 13
                                }
                            }
                        }
                    }

                    Row {
                        spacing: 10
                        topPadding: 2
                        bottomPadding: 8
                        Text {
                            id: bigWatts
                            text: root.raplWatts["psys"] !== undefined ? root.fmtNum(root.raplWatts["psys"]) : "\u2014"
                            color: root.textBright
                            font.family: Theme.fontFamily
                            font.pixelSize: 34
                            font.weight: Font.DemiBold
                        }
                        Text {
                            anchors.baseline: bigWatts.baseline
                            text: "W system"
                            color: root.textDim
                            font.family: Theme.fontFamily
                            font.pixelSize: 15
                        }
                    }

                    StatRow { visible: root.raplWatts["package-0"] !== undefined; label: "CPU package"; value: root.fmtNum(root.raplWatts["package-0"]); unit: "W" }
                    StatRow { visible: root.raplWatts["core"] !== undefined; label: "cores"; value: root.fmtNum(root.raplWatts["core"]); unit: "W"; sub: true }
                    StatRow { visible: root.nvidiaWatts !== null; label: "NVIDIA GPU"; value: root.nvidiaWatts === -1 ? "asleep" : root.fmtNum(root.nvidiaWatts); unit: root.nvidiaWatts === -1 ? "" : "W"; valueColor: root.nvidiaWatts === -1 ? root.textDim : root.textBright }
                    StatRow { visible: root.raplWatts["uncore"] !== undefined; label: "Intel GPU"; value: root.fmtNum(root.raplWatts["uncore"]); unit: "W" }

                    Item { width: 1; height: 6 }
                    Divider {}
                    Item { width: 1; height: 4 }

                    Item {
                        width: parent.width
                        implicitHeight: 22
                        SectionLabel { anchors.verticalCenter: parent.verticalCenter; text: "PROFILE" }
                        Rectangle {
                            visible: root.powerCustom
                            anchors.right: parent.right
                            anchors.verticalCenter: parent.verticalCenter
                            width: customTxt.implicitWidth + 18
                            height: 20
                            radius: 10
                            color: Qt.rgba(root.accent.r, root.accent.g, root.accent.b, 0.18)
                            Text { id: customTxt; anchors.centerIn: parent; text: "Custom"; color: root.accent; font.family: Theme.fontFamily; font.pixelSize: 12 }
                        }
                    }
                    Row {
                        id: profRow
                        width: parent.width
                        spacing: 6
                        Repeater {
                            model: [
                                { name: "Saver", p: PowerProfile.PowerSaver },
                                { name: "Balanced", p: PowerProfile.Balanced },
                                { name: "Performance", p: PowerProfile.Performance }
                            ]
                            delegate: Rectangle {
                                required property var modelData
                                readonly property bool active: !root.powerCustom && PowerProfiles.profile === modelData.p
                                width: (profRow.width - 2 * profRow.spacing) / 3
                                height: 30
                                radius: 2
                                color: active ? Qt.rgba(root.accent.r, root.accent.g, root.accent.b, 0.18) : (profMa.containsMouse ? root.hoverBg : "transparent")
                                border.width: 1
                                border.color: active ? root.accent : root.cardBorder
                                Text {
                                    anchors.centerIn: parent
                                    text: modelData.name
                                    color: parent.active ? root.textBright : root.textDefault
                                    font.family: Theme.fontFamily
                                    font.pixelSize: 13
                                }
                                MouseArea {
                                    id: profMa
                                    anchors.fill: parent
                                    hoverEnabled: true
                                    onClicked: root.applyProfile(modelData.p)
                                }
                            }
                        }
                    }
                    Item { width: 1; height: 2 }
                    ChoiceRow {
                        visible: root.platformProfile !== ""
                        label: "Fan mode"
                        value: root.platformProfile
                        choices: root.fanChoices
                        hover: hsPow
                        onPicked: v => root.setPower(v, "", "")
                    }
                    ChoiceRow {
                        visible: root.cpuEpp !== ""
                        label: "CPU preference"
                        value: root.cpuEpp
                        choices: root.eppChoices
                        hover: hsPow
                        onPicked: v => root.setPower("", v, "")
                    }
                    Text {
                        visible: root.powerError !== ""
                        width: parent.width
                        leftPadding: 20
                        text: root.powerError
                        color: root.dueLate
                        wrapMode: Text.Wrap
                        font.family: Theme.fontFamily
                        font.pixelSize: 12
                    }
                    SwitchRow {
                        visible: root.turbo !== ""
                        label: "Turbo boost"
                        checked: root.turbo === "on"
                        onToggled: root.setPower("", "", root.turbo === "on" ? "off" : "on")
                    }

                    Item { width: 1; height: 6 }
                    Divider {}
                    Item { width: 1; height: 4 }

                    Repeater {
                        model: [
                            { name: "Lock", icon: "󰌾", key: "l", cmd: ["hyprlock"] },
                            { name: "Suspend", icon: "󰤄", key: "s", cmd: ["systemctl", "suspend"], confirm: true },
                            { name: "Log out", icon: "󰍃", key: "e", cmd: ["hyprctl", "dispatch", "exit"], confirm: true },
                            { name: "Reboot", icon: "󰜉", key: "r", cmd: ["systemctl", "reboot"], confirm: true, sep: true },
                            { name: "Power off", icon: "󰐥", key: "p", cmd: ["systemctl", "poweroff"], confirm: true }
                        ]
                        delegate: Column {
                            required property var modelData
                            width: parent.width
                            spacing: 6
                            Rectangle { visible: modelData.sep === true; x: 8; width: parent.width - 16; height: 1; color: root.divider }
                            MenuButton {
                                width: parent.width
                                implicitHeight: 36
                                discrete: true
                                onClicked: {
                                    if (!modelData.confirm)
                                        return Quickshell.execDetached(modelData.cmd);
                                    hsPow.open = false;
                                    root.powerConfirm = modelData;
                                }
                                Row {
                                    anchors.left: parent.left
                                    anchors.verticalCenter: parent.verticalCenter
                                    spacing: 14
                                    Text { width: 18; text: modelData.icon; color: root.textDefault; font.family: Theme.fontFamily; font.pixelSize: 16; horizontalAlignment: Text.AlignHCenter }
                                    Text { text: modelData.name; color: root.textDefault; font.family: Theme.fontFamily; font.pixelSize: 14 }
                                }
                                Rectangle {
                                    anchors.right: parent.right
                                    anchors.verticalCenter: parent.verticalCenter
                                    width: 22
                                    height: 20
                                    radius: 4
                                    color: "transparent"
                                    border.width: 1
                                    border.color: root.cardBorder
                                    Text { anchors.centerIn: parent; text: modelData.key.toUpperCase(); color: root.textDim; font.family: Theme.fontFamily; font.pixelSize: 11 }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
