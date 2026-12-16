#!/bin/bash

# shellcheck source=scripts/functions.sh
source "/home/steam/server/functions.sh"

SERVER_FILES="/home/steam/enshrouded"
SERVER_EXEC="$SERVER_FILES/enshrouded_server.exe"
SERVER_CONFIG="$SERVER_FILES/enshrouded_server.json"

LogAction "Starting Enshrouded Dedicated Server"

if [ ! -f "$SERVER_EXEC" ]; then
    LogError "Could not find server executable at: $SERVER_EXEC"
    LogError "Directory contents:"
    ls -laR "$SERVER_FILES/" 2>/dev/null
    exit 1
fi

if [ "${GENERATE_SETTINGS:-true}" != "false" ]; then
    # If the config file doesn't exist yet (first boot)
    if [ ! -f "$SERVER_CONFIG" ]; then
        LogInfo "Creating default server configuration..."
        echo '{"userGroups":[{"name":"Default","password":"","canKickBan":false,"canAccessInventories":true,"canEditWorld":true,"canEditBase":true,"canExtendBase":true,"reservedSlots":0}]}' > "$SERVER_CONFIG"
    fi

    LogAction "Patching server config"

    tr -d '\r' < "$SERVER_CONFIG" | jq \
        --arg   name     "${SERVER_NAME}" \
        --arg   password "${SERVER_PASSWORD:-}" \
        --argjson qport  "${QUERY_PORT:-15637}" \
        --argjson slots  "${MAX_PLAYERS:-12}" \
        '
        .name = $name |
        (if $password != "" then .password = $password else del(.password) end) |
        .queryPort = $qport |
        .slotCount = $slots |
        .saveDirectory = "/home/steam/enshrouded/saves" |
        (if .userGroups then .userGroups |= map(if .name == "Default" then .password = $password else . end) else . end)
        ' > "${SERVER_CONFIG}.tmp" && mv "${SERVER_CONFIG}.tmp" "$SERVER_CONFIG"

    LogSuccess "Server config patched"
fi

CheckUserGroupPasswords "$SERVER_CONFIG" || exit 1

LogInfo "Server is starting..."

LOG_FILE="$SERVER_FILES/logs/enshrouded_server.log"
ENGINE_LOG="$SERVER_FILES/logs/engine.log"

mkdir -p "$SERVER_FILES/logs"

for f in "$LOG_FILE" "$ENGINE_LOG"; do
    if [ -f "$f" ]; then
        mv -f "$f" "${f}.prev"
    fi
done

# Mod loaders need to be here
cd "$SERVER_FILES" || exit 1

read -ra extra_args <<< "${EXTRA_ARGS:-}"

if [ "${ENGINE:-wine}" = "proton" ]; then
    LogInfo "Engine: Proton GE"

    export STEAM_COMPAT_DATA_PATH="/home/steam/proton-prefix"
    export STEAM_COMPAT_CLIENT_INSTALL_PATH="/home/steam/steamworks"
    export STEAM_COMPAT_APP_ID="2278520"
    export PROTON_USE_XALIA=0
    export WINEDEBUG="${WINEDEBUG:-fixme-all}"
    export WINEDLLOVERRIDES="${WINEDLLOVERRIDES:-mscoree,mshtml=;dbghelp,dbgcore,iphlpapi,powrprof,version,winmm,winhttp,dinput8,dsound=n,b}"
    export DISPLAY=:99

    rm -f /tmp/.X99-lock /tmp/.X11-unix/X99

    Xvfb :99 -screen 0 1024x768x24 -nolisten tcp &
    sleep 2

    mkdir -p "$STEAM_COMPAT_DATA_PATH"

    python3 /opt/proton/proton run "$SERVER_EXEC" "${extra_args[@]}" >"$ENGINE_LOG" 2>&1 &
    server_pid="$!"
else
    LogInfo "Engine: Wine"

    export WINEPREFIX="${WINEPREFIX:-$HOME/.wine}"
    export WINEARCH="${WINEARCH:-win64}"
    export WINEDEBUG="${WINEDEBUG:-fixme-all}"
    export WINEDLLOVERRIDES="${WINEDLLOVERRIDES:-mscoree,mshtml=;dbghelp,dbgcore,iphlpapi,powrprof,version,winmm,winhttp,dinput8,dsound=n,b}"

    xvfb-run --auto-servernum wine "$SERVER_EXEC" "${extra_args[@]}" >"$ENGINE_LOG" 2>&1 &
    server_pid="$!"
fi

LogInfo "Waiting for server log..."
timeout=30
while [ ! -f "$LOG_FILE" ] && [ "$timeout" -gt 0 ] && kill -0 "$server_pid" 2>/dev/null; do
    sleep 1
    timeout=$((timeout - 1))
done

tail_pid=""
following=""
if [ -f "$LOG_FILE" ]; then
    tail -n +1 -f "$LOG_FILE" &
    tail_pid="$!"
    following="$LOG_FILE"
elif kill -0 "$server_pid" 2>/dev/null; then
    LogWarn "Server log not found after 30s, showing ${ENGINE:-wine} output until it appears:"
    tail -n +1 -f "$ENGINE_LOG" &
    tail_pid="$!"
fi

while kill -0 "$server_pid" 2>/dev/null; do
    if [ -f "$LOG_FILE" ] && [ "$following" != "$LOG_FILE" ]; then
        [ -n "$tail_pid" ] && kill "$tail_pid" 2>/dev/null
        LogInfo "Server log found, switching to server output"
        tail -n +1 -f "$LOG_FILE" &
        tail_pid="$!"
        following="$LOG_FILE"
    fi
    sleep 5
done

wait "$server_pid"
exit_code="$?"
[ -n "$tail_pid" ] && kill "$tail_pid" 2>/dev/null

LogError "Server process exited with code $exit_code"

if [ ! -f "$LOG_FILE" ]; then
    LogError "The server exited without writing a log. Last ${ENGINE:-wine} output:"
    tail -n 50 "$ENGINE_LOG" 2>/dev/null
fi
