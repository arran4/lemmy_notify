#!/usr/bin/env bash
# Verify the exact Flatpak recipe against a local Linux ZIP (including draft assets).
set -euo pipefail
archive=$(realpath "${1:?Linux ZIP path}")
manifest=${2:-}
if [[ -n "$manifest" ]]; then manifest=$(realpath "$manifest"); fi
config=$(realpath .pull-packaging.txtar)
export SNI_WATCHER="$(realpath scripts/test-status-notifier.py)"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
id=com.arran4.lemmy.notification.lemmy_notify
python3 - "$archive" "$manifest" "$config" "$work/$id.json" <<'PY'
import datetime, hashlib, json, pathlib, sys
archive, manifest, config, output = sys.argv[1:]
archive = pathlib.Path(archive)
digest = hashlib.sha256(archive.read_bytes()).hexdigest()
if manifest:
    doc = json.loads(pathlib.Path(manifest).read_text())
else:
    import yaml
    import re
    template = re.split(r"(?m)^-- .+ --\r?$", pathlib.Path(config).read_text().split("-- flatpak-binary/manifest.json.yaml.tmpl --\n", 1)[1], maxsplit=1)[0]
    doc = yaml.safe_load(template.replace("{{ json .Asset.URL }}", json.dumps("https://example.invalid/local.zip")).replace("{{ json .Asset.SHA256 }}", json.dumps(digest)).replace("{{ .Version }}", "0.0.0").replace("{{ .ReleaseDate }}", datetime.date.today().isoformat()))
source = doc["modules"][-1]["sources"][0]
assert source["type"] == "archive" and source["sha256"] == digest, "Release ZIP hash mismatch"
source.pop("url")
source["path"] = str(archive)
pathlib.Path(output).write_text(json.dumps(doc, indent=2) + "\n")
PY
cd "$work"
flatpak remote-add --user --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo
flatpak-builder --user --install-deps-from=flathub --force-clean --repo=repo build "$id.json"
flatpak build-bundle repo lemmy.flatpak "$id" master
flatpak install --user --noninteractive ./lemmy.flatpak
flatpak info --user "$id"
flatpak run --user --command=sh "$id" -ec '
  test -f /app/lib/lemmy_notify/lib/libcnativeapi.so
  for binary in /app/lib/lemmy_notify/lemmy_notify /app/lib/lemmy_notify/lib/*.so; do
    echo "Checking $binary"
    # Plugins are loaded by the Flutter runner, whose $ORIGIN/lib search path
    # is not inherited when ldd inspects a plugin as a standalone ELF.
    result=$(LD_LIBRARY_PATH="/app/lib/lemmy_notify/lib:${LD_LIBRARY_PATH:-/app/lib}" ldd "$binary")
    printf "%s\n" "$result"
    if printf "%s\n" "$result" | grep -q "not found"; then exit 1; fi
  done
'
xvfb-run -a dbus-run-session -- bash -ec '
  id=com.arran4.lemmy.notification.lemmy_notify
  printf "%s" ci-only-password | gnome-keyring-daemon --unlock
  printf "%s" ci-only-probe | secret-tool store --label="CI probe" purpose flatpak-ci
  test "$(secret-tool lookup purpose flatpak-ci)" = ci-only-probe
  secret-tool clear purpose flatpak-ci
  /usr/bin/python3 "$SNI_WATCHER" >watcher.log 2>&1 &
  watcher_pid=$!
  trap "kill $watcher_pid 2>/dev/null || true; cat watcher.log" EXIT
  for i in $(seq 1 20); do
    if gdbus call --session --dest org.kde.StatusNotifierWatcher --object-path /StatusNotifierWatcher --method org.freedesktop.DBus.Properties.Get org.kde.StatusNotifierWatcher ProtocolVersion >/dev/null 2>&1; then
      break
    fi
    kill -0 "$watcher_pid"
    sleep 1
  done
  gdbus call --session --dest org.kde.StatusNotifierWatcher --object-path /StatusNotifierWatcher --method org.freedesktop.DBus.Properties.Get org.kde.StatusNotifierWatcher ProtocolVersion
  flatpak run --user --nosocket=wayland --socket=x11 --env=LIBGL_ALWAYS_SOFTWARE=1 "$id" >gui.log 2>&1 &
  pid=$!
  trap "flatpak kill $id || true; cat gui.log; kill $pid $watcher_pid 2>/dev/null || true; cat watcher.log" EXIT
  # This is a tray app; it need not have a visible window at startup.
  for i in $(seq 1 20); do
    sleep 1
    kill -0 "$pid"
  done
  registered=$(gdbus call --session --dest org.kde.StatusNotifierWatcher --object-path /StatusNotifierWatcher --method org.freedesktop.DBus.Properties.Get org.kde.StatusNotifierWatcher RegisteredStatusNotifierItems)
  printf "%s\n" "$registered"
  grep -Eq "org.kde.StatusNotifierItem-[0-9]+-[0-9]+" <<< "$registered"
  ! grep -Ei "terminate called|error while loading shared libraries|symbol lookup error|Couldn.t resolve native function|Failed to load dynamic library|Unhandled Exception" gui.log
'
flatpak uninstall --user --noninteractive "$id"
