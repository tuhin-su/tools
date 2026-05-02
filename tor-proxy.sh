#!/bin/bash
# /opt/tor-proxy.sh
# Usage: tor-proxy up | down

PROXY_API="https://api.proxyscrape.com/v2/?request=getproxies&protocol=socks5&timeout=10000&country=all"
TEST_URL="http://api.ipify.org"
MAX_TIME=8
THREADS=100
TORRC="/etc/tor/torrc"
ROTATE_PID="/tmp/tor-rotate.pid"

# ─────────────────────────────────────
# SCAN FASTEST PROXY — NO FILE STORAGE
# ─────────────────────────────────────
scan_proxy() {
  echo "Fetching proxy list..."
  PROXIES=$(curl -s "$PROXY_API" | tr -d '\r')
  TOTAL=$(echo "$PROXIES" | wc -l)
  echo "Testing $TOTAL proxies..."

  test_proxy() {
    local proxy=$1
    local IP=$(echo $proxy | cut -d: -f1)
    local PORT=$(echo $proxy | cut -d: -f2)
    [ -z "$IP" ] || [ -z "$PORT" ] && return

    START=$(date +%s%N)
    RESULT=$(curl -s \
      --max-time $MAX_TIME \
      --socks5-hostname "$IP:$PORT" \
      --connect-timeout 4 \
      "$TEST_URL" 2>/dev/null)
    END=$(date +%s%N)

    if ! echo "$RESULT" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$'; then
      return
    fi

    # Test HTTPS tunnel
    HTTPS_TEST=$(curl -s \
      --max-time 5 \
      --socks5-hostname "$IP:$PORT" \
      --connect-timeout 3 \
      "https://api.ipify.org" 2>/dev/null)

    if ! echo "$HTTPS_TEST" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$'; then
      return
    fi

    DELAY=$(( (END - START) / 1000000 ))
    # Print result to stdout only — no file
    echo "$DELAY $IP:$PORT"
  }

  export -f test_proxy
  export MAX_TIME TEST_URL

  # Collect results in memory via subshell
  SCAN_RESULTS=$(echo "$PROXIES" | xargs -P "$THREADS" -I {} bash -c 'test_proxy "{}"')

  # Get fastest from memory
  FASTEST=$(echo "$SCAN_RESULTS" | grep -E '^[0-9]+ ' | sort -n | head -1 | awk '{print $2}')

  echo ""
  echo "Top 10 fastest:"
  echo "$SCAN_RESULTS" | grep -E '^[0-9]+ ' | sort -n | head -10 | while read delay proxy; do
    echo "  ${delay}ms → $proxy"
  done

  echo "$FASTEST"
}

# ─────────────────────────────────────
# ROTATE TOR CIRCUIT (every 15 min)
# ─────────────────────────────────────
rotate_loop() {
  echo "Circuit rotator started (every 15 min)"
  while true; do
    sleep 900
    echo "$(date) — Rotating Tor circuit..."
    sudo systemctl reload tor 2>/dev/null || \
    sudo systemctl restart tor
    echo "$(date) — Circuit rotated"
  done
}

# ─────────────────────────────────────
# UP COMMAND
# ─────────────────────────────────────
cmd_up() {
  echo "==============================="
  echo "  TOR PROXY — STARTING UP"
  echo "==============================="

  # Stop Tor if running
  sudo systemctl stop tor 2>/dev/null

  # Remove old proxy
  sudo sed -i '/Socks5Proxy/d' "$TORRC"

  # Scan — get fastest proxy into variable
  FASTEST=$(scan_proxy | tail -1)
  echo ""

  if [ -z "$FASTEST" ]; then
    echo "No working proxy found — starting Tor without proxy"
  else
    echo "Applying fastest proxy: $FASTEST"
    sudo sed -i '/Socks5Proxy/d' "$TORRC"
    echo "Socks5Proxy $FASTEST" | sudo tee -a "$TORRC"
  fi

  # Start Tor
  echo "Starting Tor..."
  sudo systemctl start tor
  sleep 5

  # Check Tor status
  if systemctl is-active --quiet tor; then
    echo "Tor is running"
  else
    echo "Tor failed — check: journalctl -u tor -f"
    exit 1
  fi

  # Test chain
  echo "Testing chain..."
  RESULT=$(curl -s --max-time 10 --socks5 127.0.0.1:9050 https://api.ipify.org)
  echo "Exit IP: $RESULT"

  # Start rotator in background
  rotate_loop &
  echo $! > "$ROTATE_PID"
  echo "Circuit rotator running (PID: $!)"

  echo ""
  echo "==============================="
  echo "  Chain: Tor → $FASTEST → Internet"
  echo "  Circuit rotates every 15 min"
  echo "==============================="
}

# ─────────────────────────────────────
# DOWN COMMAND
# ─────────────────────────────────────
cmd_down() {
  echo "==============================="
  echo "  TOR PROXY — SHUTTING DOWN"
  echo "==============================="

  # Kill rotator
  if [ -f "$ROTATE_PID" ]; then
    kill $(cat "$ROTATE_PID") 2>/dev/null
    rm "$ROTATE_PID"
    echo "Circuit rotator stopped"
  fi

  # Remove proxy from torrc
  sudo sed -i '/Socks5Proxy/d' "$TORRC"
  echo "Proxy removed from torrc"

  # Stop Tor
  sudo systemctl stop tor
  echo "Tor stopped"

  echo "==============================="
  echo "  All clean — Tor is down"
  echo "==============================="
}

# ─────────────────────────────────────
# MAIN
# ─────────────────────────────────────
case "$1" in
  up)
    cmd_up
    ;;
  down)
    cmd_down
    ;;
  *)
    echo "Usage: $0 up | down"
    echo "  up   → scan proxy + add to tor + start + rotate every 15min"
    echo "  down → remove proxy + stop tor + stop rotator"
    exit 1
    ;;
esac
