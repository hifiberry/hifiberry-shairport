#!/bin/bash
#
# Tests for start-shairport.sh and the event scripts.
#
# The scripts use absolute paths such as /etc/shairport-sync.conf and
# /usr/bin/config-soundcard, so the tests put mocks there and must run in a
# disposable container, never on a device:
#
#   tests/start-shairport.sh
#
# runs itself as root in debian:trixie through docker.

set -u

if [ "${1:-}" != "--in-container" ]; then
  repo="$(cd "$(dirname "$0")/.." && pwd)"
  exec docker run --rm -v "$repo:/src:ro" debian:trixie \
    bash /src/tests/start-shairport.sh --in-container
fi

WORK=$(mktemp -d)
FAILURES=0
export MOCK_ARGS="$WORK/args"

mock() {
  printf '#!/bin/bash\n%s\n' "$2" > "$1"
  chmod +x "$1"
}
# shellcheck disable=SC2016 # expanded by the mocks, not here
{
mock /usr/bin/config-soundcard 'case "$1" in
  --detect) exit "${MOCK_NO_CARD:-0}" ;;
  --hw) echo "${MOCK_CARD-2}" ;;
  --volume-control) echo "${MOCK_MIXER-Digital}" ;;
esac'
mock /usr/local/bin/hostnamectl 'echo "${MOCK_PRETTY-Living Room}"'
mock /usr/local/bin/hostname 'echo "${MOCK_HOST-player}"'
mock /usr/local/bin/curl '[ -n "${MOCK_DB:-}" ] || exit 7
echo "{\"data\":{\"key\":\"player.shairport.airplay_version\",\"value\":\"$MOCK_DB\"},\"status\":\"success\"}"'
for binary in shairport shairport-airplay2; do
  mock "/usr/bin/$binary" 'printf "%s\n" "$(basename "$0")" "$@" > "$MOCK_ARGS"'
done
}

# Runs the script with the default configuration and an empty home.
run() {
  rm -rf "$WORK/home" "$MOCK_ARGS"
  mkdir "$WORK/home"
  cp /src/shairport-sync.conf.default /etc/shairport-sync.conf
  [ -z "${CONFIG_EDIT:-}" ] || sed -i "$CONFIG_EDIT" /etc/shairport-sync.conf
  rerun "$@"
}
rerun() {
  OUTPUT=$(env -u XDG_SESSION_ID XDG_RUNTIME_DIR=/run HOME="$WORK/home" "$@" \
    bash /src/start-shairport.sh 2>&1)
  STATUS=$?
}
CONFIG="$WORK/home/.shairport/shairport-sync.conf"

check() {
  local description="$1"
  shift
  if "$@"; then
    echo "ok - $description"
  else
    echo "not ok - $description"
    FAILURES=$((FAILURES + 1))
  fi
}
started() { [ "$(head -1 "$MOCK_ARGS" 2>/dev/null)" = "$1" ]; }
not_started() { [ ! -e "$MOCK_ARGS" ]; }
passed() { grep -qxF -- "$1" "$MOCK_ARGS"; }
configured() { grep -qF -- "$1" "$CONFIG"; }
logged() { grep -qF -- "$1" <<< "$OUTPUT"; }

run env
check "starts AirPlay 1, as the default configuration says" started shairport
check "announces the pretty hostname" passed "--name=Living Room"
check "uses its own copy of the configuration" passed "--configfile=$CONFIG"
check "sets the mixer" configured 'mixer_control_name = "Digital";'
check "sets the sound card" configured 'mixer_device = "hw:2";'
check "leaves the original configuration alone" \
  cmp -s /src/shairport-sync.conf.default /etc/shairport-sync.conf

CONFIG_EDIT='s/version = "1"/version = "2"/' run env
check "starts AirPlay 2 when the configuration says so" started shairport-airplay2
CONFIG_EDIT='/version = /d' run env
check "starts AirPlay 2 when the configuration says nothing" started shairport-airplay2

run env MOCK_DB=2
check "the setting of the web interface wins: 2" started shairport-airplay2
CONFIG_EDIT='s/version = "1"/version = "2"/' run env MOCK_DB=1
check "the setting of the web interface wins: 1" started shairport
run env MOCK_DB=3
check "an unknown setting is ignored" started shairport

run env MOCK_PRETTY=
check "falls back to the hostname" passed "--name=player"
run env MOCK_PRETTY= MOCK_HOST=
check "falls back to HiFiBerry" passed "--name=HiFiBerry"

run env MOCK_MIXER='A/B & C'
check "a mixer name with special characters is kept" \
  configured 'mixer_control_name = "A/B & C";'
run env MOCK_MIXER=
check "works without a mixer" configured 'mixer_control_name = "";'
CONFIG_EDIT='/mixer_device/d' run env
check "adds the sound card when the configuration has none" \
  configured 'mixer_device = "hw:2";'

run env
sed -i 's/HiFiBerry/Changed/' /etc/shairport-sync.conf
rerun env
check "a change of the configuration is used at the next start" configured '"Changed"'

run env MOCK_NO_CARD=1
check "does not start without a sound card" not_started
check "and that is not an error" [ "$STATUS" -eq 0 ]

rm -f /etc/shairport-sync.conf "$MOCK_ARGS"
rerun env
check "does not start without a configuration" not_started
check "and that is an error" [ "$STATUS" -eq 1 ]

useradd player
chmod 777 "$WORK"
as_player() {
  rm -rf "$WORK/home" "$MOCK_ARGS"
  install -d -o player "$WORK/home"
  cp /src/shairport-sync.conf.default /etc/shairport-sync.conf
  OUTPUT=$(su player -c "env XDG_RUNTIME_DIR=/run HOME=$WORK/home \
    MOCK_ARGS=$MOCK_ARGS bash /src/start-shairport.sh" 2>&1)
}
as_player
check "does not start for a user when none is configured" not_started
echo someone > /etc/hifiberry.user
as_player
check "does not start for another user" not_started
check "and says for which user it would" logged "should run as user someone"
echo player > /etc/hifiberry.user
as_player
check "starts for the configured user" started shairport

status() { [ "$(cat /tmp/shairport-status 2>/dev/null)" = "$1" ]; }
bash /src/shairport-playpause.sh start
check "playpause start" status playing
bash /src/shairport-playpause.sh stop
check "playpause stop" status stopped
check "playpause without an argument fails" bash -c '! bash /src/shairport-playpause.sh'
ln -s /src/shairport-event.sh "$WORK/event-start"
ln -s /src/shairport-event.sh "$WORK/event-stop"
bash "$WORK/event-start"
check "event start" status playing
bash "$WORK/event-stop"
check "event stop" status stopped
check "an event script with another name fails" bash -c '! bash /src/shairport-event.sh'

rm -rf "$WORK"
if [ "$FAILURES" -ne 0 ]; then
  echo "$FAILURES failure(s)"
  exit 1
fi
echo "all passed"
