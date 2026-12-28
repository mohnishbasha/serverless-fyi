#!/usr/bin/env bash
# fix-spark-wifi.sh
# Makes the "Serverless" Wi-Fi connection on a DGX Spark stick:
#   1. Adds user to netdev group (if not already) to fix polkit policy block
#   2. Stores the Wi-Fi password system-wide (no more keyring prompts)
#   3. Makes the profile available to all users, auto-connecting, retrying forever
#   4. Turns off Wi-Fi power saving (checks/creates config file safely)
#   5. Stops the login screen (and your account) from auto-suspending
#
# Usage:  sudo bash fix-spark-wifi.sh

set -euo pipefail

SSID="Serverless"
POWERSAVE_CONF="/etc/NetworkManager/conf.d/wifi-powersave-off.conf"

if [[ $EUID -ne 0 ]]; then
  echo "Please run with sudo:  sudo bash $0" >&2
  exit 1
fi

if ! command -v nmcli >/dev/null 2>&1; then
  echo "nmcli not found. This script needs NetworkManager." >&2
  exit 1
fi

# ---- Fix 1: Add user to netdev group (if not already) ----
TARGET_USER="${SUDO_USER:-$USER}"
echo "[1/6] Checking netdev group membership for $TARGET_USER..."
if groups "$TARGET_USER" | grep -qw netdev; then
  echo "✓ $TARGET_USER is already in the netdev group. Skipping."
  NEED_LOGOUT=false
else
  echo "→ Adding $TARGET_USER to netdev group..."
  usermod -aG netdev "$TARGET_USER"
  echo "✓ Done. A logout/login will be needed after this script finishes."
  NEED_LOGOUT=true
fi

# ---- Ask for the Wi-Fi password (hidden input, asked twice) ----
echo ""
echo "[2/6] Enter Wi-Fi credentials..."
while true; do
  read -r -s -p "Wi-Fi password for \"$SSID\": " PSK; echo
  read -r -s -p "Re-enter password: " PSK2; echo
  if [[ "$PSK" != "$PSK2" ]]; then
    echo "Passwords do not match. Try again."
    continue
  fi
  if (( ${#PSK} < 8 || ${#PSK} > 63 )); then
    echo "A WPA password must be 8 to 63 characters. Try again."
    continue
  fi
  break
done
unset PSK2

# ---- Find the Wi-Fi interface ----
echo ""
echo "[3/6] Detecting Wi-Fi interface..."
IFACE="$(nmcli -t -f DEVICE,TYPE device status | awk -F: '$2=="wifi"{print $1; exit}')"
if [[ -z "$IFACE" ]]; then
  echo "No Wi-Fi interface found." >&2
  exit 1
fi
echo "✓ Wi-Fi interface: $IFACE"

# ---- Find every saved profile whose SSID is "Serverless" ----
echo ""
echo "[4/6] Looking for saved \"$SSID\" profiles..."
UUIDS=()
while IFS=: read -r uuid type; do
  [[ "$type" == "802-11-wireless" ]] || continue
  ssid="$(nmcli -g 802-11-wireless.ssid connection show "$uuid" 2>/dev/null || true)"
  if [[ "$ssid" == "$SSID" ]]; then
    UUIDS+=("$uuid")
  fi
done < <(nmcli -t -f UUID,TYPE connection show)

# ---- Create the profile if none exists ----
if (( ${#UUIDS[@]} == 0 )); then
  echo "→ No saved profile for \"$SSID\" found. Creating one."
  nmcli connection add type wifi ifname "$IFACE" con-name "$SSID" ssid "$SSID" \
    wifi-sec.key-mgmt wpa-psk >/dev/null
  UUIDS+=("$(nmcli -g connection.uuid connection show "$SSID")")
else
  echo "✓ Found ${#UUIDS[@]} profile(s) for \"$SSID\"."
fi

# ---- Apply the fix to each matching profile ----
for uuid in "${UUIDS[@]}"; do
  name="$(nmcli -g connection.id connection show "$uuid")"
  echo "→ Updating profile: $name"
  nmcli connection modify "$uuid" \
    connection.permissions "" \
    connection.autoconnect yes \
    connection.autoconnect-retries 0 \
    wifi-sec.key-mgmt wpa-psk \
    wifi-sec.psk-flags 0 \
    wifi-sec.psk "$PSK" \
    802-11-wireless.powersave 2
done
unset PSK
echo "✓ Profile(s) updated."

# ---- Fix 2: Disable Wi-Fi power saving globally (safe file check) ----
echo ""
echo "[5/6] Disabling Wi-Fi power saving..."
if [[ -f "$POWERSAVE_CONF" ]]; then
  CURRENT=$(grep -oP 'wifi\.powersave\s*=\s*\K\d+' "$POWERSAVE_CONF" 2>/dev/null || echo "not set")
  echo "→ $POWERSAVE_CONF exists (current value: wifi.powersave = $CURRENT)"
  if [[ "$CURRENT" == "2" ]]; then
    echo "✓ Power save already disabled. Skipping file write."
  else
    echo "→ Updating wifi.powersave to 2..."
    sed -i 's/wifi\.powersave\s*=\s*[0-9]*/wifi.powersave = 2/' "$POWERSAVE_CONF"
    echo "✓ Updated."
  fi
else
  echo "→ $POWERSAVE_CONF not found. Creating it..."
  cat > "$POWERSAVE_CONF" <<'EOF'
[connection]
wifi.powersave = 2
EOF
  echo "✓ Created."
fi

nmcli general reload || true
if command -v iw >/dev/null 2>&1; then
  iw dev "$IFACE" set power_save off || true
fi
echo "✓ Wi-Fi power saving disabled."

# ---- Stop auto-suspend at the login screen ----
echo ""
echo "[6/6] Disabling auto-suspend..."
if id gdm >/dev/null 2>&1; then
  for key_val in "sleep-inactive-ac-type nothing" "sleep-inactive-ac-timeout 0"; do
    # shellcheck disable=SC2086
    sudo -u gdm dbus-run-session gsettings set \
      org.gnome.settings-daemon.plugins.power $key_val 2>/dev/null \
      || echo "Note: could not set login-screen $key_val (safe to ignore if no desktop)."
  done
  echo "✓ Login-screen auto-suspend disabled."
fi

# ---- Stop auto-suspend for the account that ran sudo ----
if [[ -n "${SUDO_USER:-}" && "$SUDO_USER" != "root" ]]; then
  USER_UID="$(id -u "$SUDO_USER")"
  BUS="/run/user/$USER_UID/bus"
  if [[ -S "$BUS" ]]; then
    sudo -u "$SUDO_USER" DBUS_SESSION_BUS_ADDRESS="unix:path=$BUS" gsettings set \
      org.gnome.settings-daemon.plugins.power sleep-inactive-ac-type nothing 2>/dev/null \
      && echo "✓ Auto-suspend disabled for $SUDO_USER." \
      || echo "Note: could not change suspend setting for $SUDO_USER (set it in Settings > Power)."
  fi
fi

# ---- Reconnect with the new settings ----
echo ""
echo "→ Reconnecting to \"$SSID\" (an SSH session over Wi-Fi may pause for a few seconds)..."
if nmcli connection up "${UUIDS[0]}" ifname "$IFACE" >/dev/null 2>&1; then
  echo "✓ Connected."
else
  echo "Could not connect. Check the password and that \"$SSID\" is in range," >&2
  echo "then run this script again." >&2
  exit 1
fi

# ---- Summary ----
echo ""
echo "Current state:"
nmcli -f GENERAL.CONNECTION,IP4.ADDRESS device show "$IFACE" || true
if command -v iw >/dev/null 2>&1; then
  iw dev "$IFACE" get power_save || true
fi

echo ""
echo "=== Done ==="
if [[ "$NEED_LOGOUT" == "true" ]]; then
  echo "⚠️  ACTION REQUIRED: Log out and log back in to activate the netdev group change."
  echo "   After logging back in, the system policy error should be gone."
else
  echo "✓ The Spark should now rejoin \"$SSID\" on its own after drops and reboots."
fi
