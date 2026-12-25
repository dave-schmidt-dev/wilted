#!/usr/bin/env bash
# Names the Linux container runtime, for keys of results that depend on it. An OrbStack
# update on 2026-12-24 changed the emulated processor's maths, and with it one word of a
# pinned transcript, while the Docker version stayed the same.
set -uo pipefail
engine="$(docker info --format '{{.ServerVersion}}/{{.KernelVersion}}/{{.Architecture}}' 2>/dev/null)" || engine=""
app="$(plutil -extract CFBundleVersion raw /Applications/OrbStack.app/Contents/Info.plist 2>/dev/null)" || app=""
printf '%s/%s\n' "${engine:-unavailable}" "${app:-no-orbstack}" | tr -c 'A-Za-z0-9._/\n-' '_'
