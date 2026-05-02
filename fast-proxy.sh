#!/bin/bash
# /opt/fast-proxy.sh

PROXY_API="https://api.proxyscrape.com/v2/?request=getproxies&protocol=socks5&timeout=10000&country=all"
TEST_URL="http://api.ipify.org"  # http not https faster
MAX_TIME=8                        # increased timeout
THREADS=100                       # more threads
RESULTS="/tmp/proxy-results.txt"
> "$RESULTS"

echo "Fetching proxy list..."
PROXIES=$(curl -s "$PROXY_API" | tr -d '\r')  # remove windows line endings
TOTAL=$(echo "$PROXIES" | wc -l)
echo "Testing $TOTAL proxies with $THREADS threads..."

test_proxy() {
  local proxy=$1
  local IP=$(echo $proxy | cut -d: -f1)
  local PORT=$(echo $proxy | cut -d: -f2)

  # Skip empty lines
  [ -z "$IP" ] || [ -z "$PORT" ] && return

  START=$(date +%s%N)
  RESULT=$(curl -s \
    --max-time $MAX_TIME \
    --socks5-hostname "$IP:$PORT" \
    --connect-timeout 4 \
    "$TEST_URL" 2>/dev/null)
  END=$(date +%s%N)

  # Check result is valid IP
  if echo "$RESULT" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$'; then
    DELAY=$(( (END - START) / 1000000 ))
    echo "$DELAY $IP:$PORT" >> "$RESULTS"
    echo "OK ${DELAY}ms → $IP:$PORT"
  fi
}

export -f test_proxy
export MAX_TIME TEST_URL RESULTS

# Run parallel tests
echo "$PROXIES" | xargs -P "$THREADS" -I {} bash -c 'test_proxy "{}"'

echo ""
echo "=========================="
echo "Top 10 Fastest Proxies:"
echo "=========================="

if [ -s "$RESULTS" ]; then
  sort -n "$RESULTS" | head -10 | while read delay proxy; do
    echo "  ${delay}ms → $proxy"
  done

  FASTEST=$(sort -n "$RESULTS" | head -1 | awk '{print $2}')
  echo ""
  echo "Fastest: $FASTEST"

  # Apply to torrc
  sudo sed -i '/Socks5Proxy/d' /etc/tor/torrc
  echo "Socks5Proxy $FASTEST" | sudo tee -a /etc/tor/torrc
  sudo systemctl restart tor
  echo "Applied to Tor!"

else
  echo "No working proxies found"
  echo "Try running again — free proxies die fast"
fi
