#!/bin/bash
# Great Lakes Solar client TV screen: Raspberry Pi 5 setup (built 2026-11-04, first = Nghia's Auto).
# Turns a fresh Raspberry Pi OS (64-bit, WITH desktop) into a kiosk that:
#   - opens the client's showcase page full screen at boot (Chromium kiosk, relaunched if it ever closes)
#   - turns the TV on and off at shop hours over HDMI-CEC (cec-ctl, cec-client as backup)
#   - comes back by itself after a power cut (Pi boots on power, auto-login, kiosk starts, TV on if in hours)
#   - reboots nightly at 3:30 AM and has the hardware watchdog on, so a frozen Pi restarts itself
# Run it ONCE on the Pi, as the normal user (not root), with the Pi on the internet:
#   bash setup_pi.sh --url "https://<host>/<client>/#tv" --on 08:00 --off 18:00 --days 1-6
# Change hours later: run it again with new --on/--off/--days (it overwrites its own files only).
# Optional: --wifi "SSID" "PASSWORD" saves the client's Wi-Fi ahead of time (the Pi joins it once it is in range).
set -euo pipefail

URL=""; ON="08:00"; OFF="18:00"; DAYS="1-6"; WIFI_SSID=""; WIFI_PASS=""
while [ $# -gt 0 ]; do
  case "$1" in
    --url) URL="$2"; shift 2;;
    --on) ON="$2"; shift 2;;
    --off) OFF="$2"; shift 2;;
    --days) DAYS="$2"; shift 2;;
    --wifi) WIFI_SSID="$2"; WIFI_PASS="$3"; shift 3;;
    *) echo "Unknown option $1"; exit 2;;
  esac
done
[ -n "$URL" ] || { echo "Need --url (the client's page, ending in #tv)"; exit 2; }
[ "$(id -u)" -ne 0 ] || { echo "Run as the normal Pi user, not with sudo (the script asks for sudo itself)"; exit 2; }
case "$URL" in *"#tv") ;; *) URL="${URL%/}/#tv";; esac
U="$(id -un)"; H="$HOME"
echo "== GLS showcase setup for user $U =="
echo "   page: $URL"
echo "   TV on $ON, off $OFF, days $DAYS (cron: 0=Sun, 1=Mon ... 6=Sat)"

if [ -n "$WIFI_SSID" ]; then
  echo "== Wi-Fi: saving $WIFI_SSID (joins by itself when in range, so this works from the office too)"
  sudo nmcli connection delete "gls-$WIFI_SSID" >/dev/null 2>&1 || true
  sudo nmcli connection add type wifi con-name "gls-$WIFI_SSID" ifname wlan0 ssid "$WIFI_SSID" \
       wifi-sec.key-mgmt wpa-psk wifi-sec.psk "$WIFI_PASS" connection.autoconnect yes connection.autoconnect-priority 10 >/dev/null \
    || echo "   Could not save Wi-Fi: check the name/password"
fi

echo "== Time zone: Central"
sudo timedatectl set-timezone America/Chicago

echo "== Installing Chromium + HDMI-CEC tools (a few minutes)"
sudo apt-get update -y
CHROME_PKG=chromium; apt-cache show chromium >/dev/null 2>&1 || CHROME_PKG=chromium-browser
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y "$CHROME_PKG" cec-utils v4l-utils curl wlr-randr

echo "== Desktop auto-login, no screen blanking"
if command -v raspi-config >/dev/null; then
  sudo raspi-config nonint do_boot_behaviour B4 || true   # desktop, logged in automatically
  sudo raspi-config nonint do_wayland W3 2>/dev/null || true  # labwc (current Pi OS default)
  sudo raspi-config nonint do_blanking 1 || true          # 1 = screen never blanks
fi

echo "== Settings file /etc/gls-showcase.conf"
sudo tee /etc/gls-showcase.conf >/dev/null <<EOF
# Written by setup_pi.sh. Run setup_pi.sh again to change.
URL="$URL"
ON="$ON"
OFF="$OFF"
DAYS="$DAYS"
EOF

echo "$U" | sudo tee /etc/gls-showcase.user >/dev/null

echo "== Kiosk launcher /usr/local/bin/gls-kiosk"
sudo tee /usr/local/bin/gls-kiosk >/dev/null <<'EOF'
#!/bin/bash
# Opens the showcase page full screen and reopens it if Chromium ever closes. One copy only (flock).
exec 9>/tmp/gls-kiosk.lock; flock -n 9 || exit 0
. /etc/gls-showcase.conf
B=$(command -v chromium || command -v chromium-browser)
P="$HOME/.config/chromium/Default/Preferences"
for i in $(seq 1 24); do curl -s -o /dev/null --max-time 5 "${URL%%#*}" && break; sleep 5; done  # wait up to 2 min for Wi-Fi
while true; do
  [ -f "$P" ] && sed -i 's/"exited_cleanly":false/"exited_cleanly":true/; s/"exit_type":"[^"]*"/"exit_type":"Normal"/' "$P"  # no "restore pages?" bar after a power cut
  "$B" --kiosk --noerrdialogs --disable-infobars --no-first-run --disable-session-crashed-bubble \
       --disable-features=Translate,TranslateUI --disable-pinch --overscroll-history-navigation=0 \
       --password-store=basic --check-for-update-interval=31536000 --ozone-platform-hint=auto \
       --autoplay-policy=no-user-gesture-required "$URL" >/tmp/gls-kiosk.log 2>&1
  sleep 5
done
EOF
sudo chmod 755 /usr/local/bin/gls-kiosk

echo "== Start the kiosk at login (labwc autostart + desktop autostart; the lock keeps it to one copy)"
mkdir -p "$H/.config/labwc" "$H/.config/autostart"
touch "$H/.config/labwc/autostart"
grep -q gls-kiosk "$H/.config/labwc/autostart" || echo "/usr/local/bin/gls-kiosk &" >> "$H/.config/labwc/autostart"
cat > "$H/.config/autostart/gls-kiosk.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=GLS showcase kiosk
Exec=/usr/local/bin/gls-kiosk
X-GNOME-Autostart-enabled=true
EOF

echo "== TV control /usr/local/bin/gls-tv (on | off | auto | status)"
sudo tee /usr/local/bin/gls-tv >/dev/null <<'EOF'
#!/bin/bash
# HDMI-CEC TV power. The TV must have CEC turned on (LG: SimpLink ON). Tries every Pi HDMI port.
. /etc/gls-showcase.conf
cmd="${1:-status}"
if [ "$cmd" = auto ]; then  # on if now is inside shop hours on a shop day, else off
  dow=$(date +%w); now=$(date +%H%M); on=${ON/:/}; off=${OFF/:/}
  inday=0; IFS=, read -ra parts <<< "$DAYS"
  for p in "${parts[@]}"; do a=${p%-*}; b=${p#*-}; [ "$dow" -ge "$a" ] && [ "$dow" -le "$b" ] && inday=1; done
  if [ $inday = 1 ] && [ "$now" -ge "$on" ] && [ "$now" -lt "$off" ]; then cmd=on; else cmd=off; fi
fi
# Test window: for 8 hours after the first setup nothing switches the TV off by itself, so an evening test at home doesn't go dark
H=$(cat /var/lib/gls/hold 2>/dev/null || echo 0)
if [ "$cmd" = off ] && [ ! -t 0 ] && [ "$(date +%s)" -lt "$H" ]; then logger -t gls-tv "off skipped, test window"; echo "Test window: TV left on"; exit 0; fi
ok=0
for d in /dev/cec*; do
  [ -e "$d" ] || continue
  cec-ctl -d "$d" --playback -o GLS >/dev/null 2>&1 || continue
  case "$cmd" in
    on) cec-ctl -d "$d" --to 0 --image-view-on >/dev/null 2>&1 && ok=1
        pa=$(cec-ctl -d "$d" | awk '/Physical Address/{print $NF; exit}')
        [ -n "$pa" ] && cec-ctl -d "$d" --to 0 --active-source phys-addr="$pa" >/dev/null 2>&1 ;;
    off) cec-ctl -d "$d" --to 0 --standby >/dev/null 2>&1 && ok=1 ;;
    status) cec-ctl -d "$d" --to 0 --give-device-power-status 2>&1 | grep -i "pwr-state" && ok=1 ;;
  esac
done
if [ $ok = 0 ] && command -v cec-client >/dev/null; then  # backup route
  case "$cmd" in on) echo "on 0" | cec-client -s -d 1 >/dev/null && ok=1;; off) echo "standby 0" | cec-client -s -d 1 >/dev/null && ok=1;;
    status) echo "pow 0" | cec-client -s -d 1 | grep -i power && ok=1;; esac
fi
# Backup when the TV ignores CEC: switch the Pi's HDMI signal off/on, so after hours the TV shows "no signal" (most TVs then sleep)
if [ $ok = 0 ] && [ "$cmd" != status ] && command -v wlr-randr >/dev/null; then
  KU=$(cat /etc/gls-showcase.user 2>/dev/null); KID=$(id -u "$KU" 2>/dev/null)
  if [ -n "$KID" ]; then
    for o in $(sudo -u "$KU" XDG_RUNTIME_DIR=/run/user/$KID WAYLAND_DISPLAY=wayland-0 wlr-randr 2>/dev/null | awk '/^HDMI/{print $1}'); do
      sudo -u "$KU" XDG_RUNTIME_DIR=/run/user/$KID WAYLAND_DISPLAY=wayland-0 wlr-randr --output "$o" --"$cmd" && ok=2
    done
  fi
fi
logger -t gls-tv "$cmd ok=$ok"
[ $ok = 2 ] && { echo "TV ignored HDMI-CEC; switched the Pi's picture $cmd instead"; exit 0; }
[ $ok = 1 ] || { echo "TV did not answer over HDMI-CEC ($cmd). Check: TV CEC/SimpLink ON, cable in the Pi's HDMI 0 port."; exit 1; }
echo "TV $cmd: sent"
EOF
sudo chmod 755 /usr/local/bin/gls-tv

echo "== Schedule /etc/cron.d/gls-showcase"
onh=${ON%:*}; onm=${ON#*:}; offh=${OFF%:*}; offm=${OFF#*:}
sudo tee /etc/cron.d/gls-showcase >/dev/null <<EOF
# GLS showcase: TV on/off at shop hours, nightly fresh start. Written by setup_pi.sh.
SHELL=/bin/bash
$((10#$onm)) $((10#$onh)) * * $DAYS root /usr/local/bin/gls-tv on
$((10#$offm)) $((10#$offh)) * * $DAYS root /usr/local/bin/gls-tv off
30 3 * * * root /sbin/shutdown -r now
@reboot root sleep 90 && /usr/local/bin/gls-tv auto
EOF

echo "== Hardware watchdog (a frozen Pi restarts itself)"
sudo mkdir -p /etc/systemd/system.conf.d
printf "[Manager]\nRuntimeWatchdogSec=15\n" | sudo tee /etc/systemd/system.conf.d/gls-watchdog.conf >/dev/null

echo "== Test: TV status over HDMI-CEC"
/usr/local/bin/gls-tv status || true

echo
echo "DONE. Reboot now with:  sudo reboot"
echo "After the reboot the page opens full screen by itself. Test the TV: gls-tv off, then gls-tv on."
echo "Last step once it all works (protects the memory card from power cuts):  sudo raspi-config nonint do_overlayfs 0  then reboot."
