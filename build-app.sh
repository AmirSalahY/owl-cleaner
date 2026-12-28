#!/bin/bash
# Build "Owl Cleaner.app" and a distributable DMG.
#
# Uses only tools that ship with macOS + Xcode: swiftc, lipo, sips, iconutil,
# codesign, hdiutil. End users need nothing installed — the app bundles the
# Node runtime it was built with.
#
# By default this produces a UNIVERSAL app (arm64 + x86_64 in one binary):
# the Swift wrapper is compiled for both architectures and merged with lipo,
# and the bundled Node runtime is a fat binary fused from the official
# nodejs.org darwin-arm64 and darwin-x64 builds. One DMG runs natively on
# Apple Silicon and Intel Macs.
#
# Usage:
#   ./build-app.sh                 # prompts for the architecture (Enter = universal)
#   ./build-app.sh -y              # no prompt, universal (recommended for releases)
#   ./build-app.sh --arch arm64    # Apple Silicon-only (smaller download)
#   ./build-app.sh --arch x64      # Intel-only (smaller download)
#   ./build-app.sh --arch all      # universal + both single-arch DMGs
#
# The prompt only appears on a TTY: piped or scripted runs default to universal.
#
# Env overrides:
#   NODE_DIST_VERSION=v22.12.0     official Node version to bundle
#   NODE_BIN=/path/to/node         (single-arch builds only) node binary to
#                                  bundle instead of fetching from nodejs.org
#   SIGN_ID="Developer ID Application: …"   codesign identity (default: ad-hoc "-")
#   TEAM_ID=ABCDE12345             Apple Developer Team ID. Restricts identity
#                                  selection to that team, verifies the signed
#                                  app carries it, and is passed to notarytool.
#                                  Also settable as --team-id.
#   NOTARY_PROFILE=profile         notarytool keychain profile; when set together
#                                  with SIGN_ID, DMGs are notarized and stapled.
#   APPLE_ID / APP_PASSWORD        alternative to NOTARY_PROFILE; needs TEAM_ID.
set -euo pipefail
cd "$(dirname "$0")"

VERSION="$(tr -d '[:space:]' < VERSION)"

# Pick a signing identity automatically when SIGN_ID wasn't set.
#
# This matters far more than "is it signed": macOS records TCC grants (Full
# Disk Access, Automation, Shortcuts) against the app's DESIGNATED REQUIREMENT.
# Ad-hoc signing leaves nothing stable to name, so the requirement degrades to
# a bare cdhash — which changes on every single build. macOS then sees each
# update as an app it has never met and re-prompts for everything.
#
# With a certificate the requirement is `identifier <bundle id> and ... leaf
# subject.CN = <cert name>`, which is byte-identical across rebuilds, so grants
# survive updates. Certificates sharing a CN (Xcode happily makes several) all
# produce the same requirement, so any of them will do.
#
# Preference order is Developer ID (works on other people's Macs) then Apple
# Development (this Mac only). Identities are matched by SHA-1 hash, not name,
# because duplicate CNs make `-s "<name>"` ambiguous and codesign refuses it.
#
# TEAM_ID narrows that search. It can't be matched against the identity name:
# for "Developer ID Application: Company (ABCDE12345)" the parenthetical IS the
# team, but for "Apple Development: name (XXXXXXXXXX)" it is the certificate's
# subject ID and has nothing to do with the team. The team lives in the
# certificate's OU field, so read it from there.
identity_team() { # $1 = SHA-1 hash of an identity → prints its Team ID
  security find-certificate -a -Z -p 2>/dev/null | awk -v want="$1" '
    /^SHA-1 hash: / { h = $3; next }
    /^-----BEGIN CERTIFICATE-----/ { pem = $0 "\n"; inpem = 1; next }
    inpem {
      pem = pem $0 "\n"
      if ($0 ~ /^-----END CERTIFICATE-----/) {
        inpem = 0
        if (h == want) { printf "%s", pem; exit }
      }
    }' \
  | openssl x509 -noout -subject -nameopt multiline 2>/dev/null \
  | awk -F' = ' '/organizationalUnitName/ { print $2; exit }'
}

pick_sign_id() {
  local list; list="$(security find-identity -v -p codesigning 2>/dev/null)" || return
  local hash
  for pattern in "Developer ID Application" "Apple Development"; do
    while read -r hash; do
      [ -n "$hash" ] || continue
      # No team requested: first match wins, as before.
      [ -z "${TEAM_ID:-}" ] && { echo "$hash"; return; }
      [ "$(identity_team "$hash")" = "$TEAM_ID" ] && { echo "$hash"; return; }
    done <<< "$(echo "$list" | grep -F "$pattern" | awk '{print $2}')"
  done
}
NODE_DIST_VERSION="${NODE_DIST_VERSION:-v22.12.0}"
MACOS_MIN=12

ARCH=universal
ARCH_GIVEN=
while [ $# -gt 0 ]; do
  case "$1" in
    --arch) ARCH="$2"; ARCH_GIVEN=1; shift 2 ;;
    --team-id) TEAM_ID="$2"; shift 2 ;;
    -y|--yes) ARCH_GIVEN=1; shift ;;
    *) echo "unknown arg: $1"; exit 1 ;;
  esac
done

# Resolved after the arg loop so --team-id can steer the identity search.
if [ -z "${SIGN_ID:-}" ]; then
  # || true: "no match" leaves the search loop with a non-zero status, and
  # under `set -e` a bare assignment from it would kill the script silently —
  # taking both the ad-hoc fallback and the error message below with it.
  SIGN_ID="$(pick_sign_id || true)"
  if [ -z "$SIGN_ID" ] && [ -n "${TEAM_ID:-}" ]; then
    echo "error: no codesigning identity found for team $TEAM_ID" >&2
    echo "       identities in this keychain:" >&2
    security find-identity -v -p codesigning 2>/dev/null | sed 's/^/       /' >&2
    exit 1
  fi
  SIGN_ID="${SIGN_ID:--}"
fi

# Interactive picker when no --arch was passed. Guarded on a TTY so CI, cron
# and `| tee` pipelines still get the universal default instead of blocking
# forever on a read that no one is there to answer; -y forces that path too.
if [ -z "$ARCH_GIVEN" ] && [ -t 0 ]; then
  echo "Which architecture?"
  echo "  1) universal  — arm64 + x86_64 in one app  (default, for releases)"
  echo "  2) arm64      — Apple Silicon only, smaller download"
  echo "  3) x64        — Intel only, smaller download"
  echo "  4) all        — universal plus both single-arch DMGs"
  printf 'Choice [1-4, Enter = 1]: '
  read -r reply || reply=
  case "${reply:-1}" in
    1|universal|"") ARCH=universal ;;
    2|arm64|arm)    ARCH=arm64 ;;
    3|x64|x86_64|intel) ARCH=x64 ;;
    4|all)          ARCH=all ;;
    *) echo "error: '$reply' is not one of 1-4"; exit 1 ;;
  esac
  echo
fi

case "$ARCH" in universal|arm64|x64|all) ;; *) echo "error: --arch must be universal, arm64, x64 or all"; exit 1 ;; esac

# ---------------------------------------------------------------- node fetch
# Official standalone builds from nodejs.org are fully portable (no Homebrew
# dylibs). Cached in .node-cache/.
fetch_node() { # $1 = darwin-arm64 | darwin-x64  → prints path to node binary
  local dist_arch="$1"
  local cache=".node-cache/node-$NODE_DIST_VERSION-$dist_arch"
  if [ ! -x "$cache/bin/node" ]; then
    echo "==> fetching official Node $NODE_DIST_VERSION ($dist_arch) from nodejs.org" >&2
    mkdir -p .node-cache
    curl -fL --proto '=https' "https://nodejs.org/dist/$NODE_DIST_VERSION/node-$NODE_DIST_VERSION-$dist_arch.tar.xz" \
      | tar -xJ -C .node-cache
  fi
  echo "$cache/bin/node"
}

# A user-supplied NODE_BIN is only usable if self-contained (Homebrew's node
# links dylibs from the Cellar that don't exist on end-user machines).
portable_node_or_empty() {
  local bin="${NODE_BIN:-}"
  [ -n "$bin" ] && [ -x "$bin" ] || { echo ""; return; }
  local resolved; resolved="$(readlink -f "$bin")"
  if otool -L "$resolved" | tail -n +2 | grep -qE '@rpath|/opt/homebrew|/usr/local/(Cellar|opt)'; then
    echo ""
  else
    echo "$bin"
  fi
}

# ---------------------------------------------------------------- build one app
build_app() { # $1 = universal | arm64 | x64
  local arch="$1"
  local app="dist/Owl Cleaner.app"
  local dmg
  case "$arch" in
    universal) dmg="dist/Owl.Cleaner.dmg" ;;
    arm64)     dmg="dist/Owl.Cleaner-AppleSilicon.dmg" ;;
    x64)       dmg="dist/Owl.Cleaner-Intel.dmg" ;;
  esac

  local sign_label="$SIGN_ID"
  if [ "$SIGN_ID" != "-" ]; then
    sign_label="$(security find-identity -v -p codesigning 2>/dev/null \
      | grep -F "$SIGN_ID" | head -1 | sed 's/.*"\(.*\)"/\1/')"
    sign_label="${sign_label:-$SIGN_ID}"
  else
    sign_label="ad-hoc (permissions reset on every update)"
  fi
  echo "==> Owl Cleaner v$VERSION [$arch] (sign: $sign_label)"
  rm -rf "$app"
  mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources/server"

  # App Intents need macOS 13+; the rest of the app targets $MACOS_MIN (12).
  # Keeping the intents in the same binary means one deployment target for the
  # whole wrapper, so the intents are @available-gated rather than split out.
  INTENTS_MIN=13.0
  # NB: the App Intents metadata step below compiles intents.swift + logging.swift
  # *alone*, so those two must not reference anything declared in the files added
  # here — that step fails silently and the Shortcuts actions just disappear.
  WRAPPER_SRC="app/main.swift app/intents.swift app/logging.swift \
app/ui.swift app/settings.swift app/hotkey.swift \
app/native_design.swift app/native_dashboard.swift app/native_panes.swift app/native_care.swift app/menu_popup.swift app/running_apps.swift \
app/clipstore.swift app/clippanel.swift app/clipmanager.swift \
app/quotes.swift app/breaks.swift"

  echo "==> compiling Swift wrapper ($arch)"
  case "$arch" in
    universal)
      swiftc -O -module-name OwlCleaner -target "arm64-apple-macos$INTENTS_MIN"  -o dist/.wrapper-arm64 $WRAPPER_SRC
      swiftc -O -module-name OwlCleaner -target "x86_64-apple-macos$INTENTS_MIN" -o dist/.wrapper-x64   $WRAPPER_SRC
      lipo -create dist/.wrapper-arm64 dist/.wrapper-x64 -output "$app/Contents/MacOS/Owl Cleaner"
      rm -f dist/.wrapper-arm64 dist/.wrapper-x64
      ;;
    arm64) swiftc -O -module-name OwlCleaner -target "arm64-apple-macos$INTENTS_MIN"  -o "$app/Contents/MacOS/Owl Cleaner" $WRAPPER_SRC ;;
    x64)   swiftc -O -module-name OwlCleaner -target "x86_64-apple-macos$INTENTS_MIN" -o "$app/Contents/MacOS/Owl Cleaner" $WRAPPER_SRC ;;
  esac

  # Shortcuts discovers our actions from this bundle. Xcode normally generates
  # it; we drive the same toolchain binary by hand, which needs the Swift
  # compiler's const-value metadata (-const-gather-protocols-file) as input.
  echo "==> App Intents metadata (Shortcuts actions)"
  intents_tmp="dist/.intents"
  rm -rf "$intents_tmp"; mkdir -p "$intents_tmp"
  cat > "$intents_tmp/protocols.json" <<'PROTO'
["AppIntent","AppEntity","AppEnum","EntityQuery","EntityPropertyQuery","EnumerableEntityQuery","AppShortcutsProvider","TransientAppEntity","PersistentAppEntity","IntentValueQuery","UnionValue","AssistantIntent","AssistantEntity","AssistantEnum","AssistantSchemaIntent"]
PROTO
  sdk_root="$(xcrun --show-sdk-path --sdk macosx)"
  toolchain="$(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain"
  metaproc="$toolchain/usr/bin/appintentsmetadataprocessor"
  if [ -x "$metaproc" ]; then
    swiftc -c -wmo -module-name OwlCleaner -target "arm64-apple-macos$INTENTS_MIN" -sdk "$sdk_root" \
      -emit-const-values-path "$intents_tmp/intents.swiftconstvalues" \
      -Xfrontend -const-gather-protocols-file -Xfrontend "$intents_tmp/protocols.json" \
      -o "$intents_tmp/intents.o" app/intents.swift app/logging.swift
    echo "$PWD/app/intents.swift" > "$intents_tmp/sources.txt"
    echo "$PWD/$intents_tmp/intents.swiftconstvalues" > "$intents_tmp/constvals.txt"
    "$metaproc" --output "$app/Contents/Resources" --toolchain-dir "$toolchain" \
      --module-name OwlCleaner --sdk-root "$sdk_root" \
      --xcode-version "$(xcodebuild -version 2>/dev/null | tail -1 | awk '{print $3}')" \
      --platform-family macOS --deployment-target "$INTENTS_MIN" \
      --target-triple "arm64-apple-macos$INTENTS_MIN" \
      --source-file-list "$intents_tmp/sources.txt" \
      --swift-const-vals-list "$intents_tmp/constvals.txt" --force --quiet-warnings >/dev/null 2>&1 \
      && echo "    actions: $(grep -o 'Intent' "$app/Contents/Resources/Metadata.appintents/extract.actionsdata" 2>/dev/null | wc -l | tr -d ' ') refs"
  else
    echo "    skipped — appintentsmetadataprocessor not found (Xcode required)"
  fi
  rm -rf "$intents_tmp"

  # owl-battery: the charge-control helper. Ships beside the node binary in
  # Resources; the app never runs it directly for anything privileged — it
  # installs a copy to a root-owned path and drives that via a LaunchDaemon.
  echo "==> compiling charge helper ($arch)"
  helper_src="app/smc.swift app/helper/main.swift"
  case "$arch" in
    universal)
      swiftc -O -target "arm64-apple-macos$MACOS_MIN"  -o dist/.helper-arm64 $helper_src
      swiftc -O -target "x86_64-apple-macos$MACOS_MIN" -o dist/.helper-x64   $helper_src
      lipo -create dist/.helper-arm64 dist/.helper-x64 -output "$app/Contents/Resources/owl-battery"
      rm -f dist/.helper-arm64 dist/.helper-x64
      ;;
    arm64) swiftc -O -target "arm64-apple-macos$MACOS_MIN"  -o "$app/Contents/Resources/owl-battery" $helper_src ;;
    x64)   swiftc -O -target "x86_64-apple-macos$MACOS_MIN" -o "$app/Contents/Resources/owl-battery" $helper_src ;;
  esac
  chmod 755 "$app/Contents/Resources/owl-battery"

  echo "==> Info.plist"
  sed "s/@VERSION@/$VERSION/g" app/Info.plist.in > "$app/Contents/Info.plist"

  echo "==> icon"
  local iconset="dist/AppIcon.iconset"
  mkdir -p "$iconset"
  for s in 16 32 64 128 256 512 1024; do
    sips -z "$s" "$s" app/icon.png --out "$iconset/icon_${s}x${s}.png" >/dev/null
  done
  mv "$iconset/icon_1024x1024.png" "$iconset/icon_512x512@2x.png"
  cp "$iconset/icon_64x64.png"  "$iconset/icon_32x32@2x.png"
  cp "$iconset/icon_256x256.png" "$iconset/icon_128x128@2x.png"
  cp "$iconset/icon_512x512.png" "$iconset/icon_256x256@2x.png"
  cp "$iconset/icon_32x32.png"  "$iconset/icon_16x16@2x.png"
  rm "$iconset/icon_64x64.png"
  iconutil -c icns "$iconset" -o "$app/Contents/Resources/AppIcon.icns"
  rm -rf "$iconset"

  echo "==> server files"
  cp server.js package.json VERSION "$app/Contents/Resources/server/"
  # public/ is no longer bundled: the server serves no HTML and the native app is
# the only client. See DESIGN.md ("Avoid WKWebView in the packaged app").
cp -R lib "$app/Contents/Resources/server/"

  echo "==> bundling node runtime ($arch)"
  local n_arm="" n_x64="" node_bin=""
  case "$arch" in
    universal)
      n_arm="$(fetch_node darwin-arm64)"
      n_x64="$(fetch_node darwin-x64)"
      lipo -create "$n_arm" "$n_x64" -output "$app/Contents/Resources/node"
      ;;
    arm64|x64)
      node_bin="$(portable_node_or_empty)"
      if [ -z "$node_bin" ]; then
        [ "$arch" = arm64 ] && node_bin="$(fetch_node darwin-arm64)" || node_bin="$(fetch_node darwin-x64)"
      fi
      cp "$node_bin" "$app/Contents/Resources/node"
      ;;
  esac
  chmod 755 "$app/Contents/Resources/node"
  # Node's license has to travel with every copy of the runtime.
  local node_license="$(dirname "${n_arm:-$node_bin}")/../LICENSE"
  if [ ! -f "$node_license" ]; then
    echo "error: no Node.js LICENSE next to the bundled runtime ($node_license)" >&2
    exit 1
  fi
  cp "$node_license" "$app/Contents/Resources/node-LICENSE.txt"
  echo "    node slices: $(lipo -archs "$app/Contents/Resources/node")"
  echo "    app  slices: $(lipo -archs "$app/Contents/MacOS/Owl Cleaner")"

  echo "==> codesign"
  codesign --force --deep --options runtime -s "$SIGN_ID" "$app" 2>/dev/null \
    || codesign --force --deep -s "$SIGN_ID" "$app"
  codesign --verify --deep "$app" && echo "    signature ok"

  # Catch a build signed by the wrong team before it ships, rather than after
  # someone's Gatekeeper or notarization rejects it.
  local signed_team
  signed_team="$(codesign -dv --verbose=4 "$app" 2>&1 | awk -F= '/^TeamIdentifier=/ {print $2}')"
  if [ -n "${TEAM_ID:-}" ] && [ "$signed_team" != "$TEAM_ID" ]; then
    echo "error: signed with team '$signed_team' but --team-id said '$TEAM_ID'" >&2
    exit 1
  fi
  [ -n "$signed_team" ] && [ "$signed_team" != "not set" ] && echo "    team $signed_team"

  echo "==> DMG ($dmg)"
  local stage="dist/dmg-stage"
  mkdir -p "$stage"
  cp -R "$app" "$stage/"
  ln -s /Applications "$stage/Applications"
  # Explicit -size, because hdiutil's auto-sizing under-provisions the volume
  # and dies with a misleading "No space left on device" while copying the
  # ~116MB bundled node (~230MB universal). UDZO compresses afterwards, so
  # over-allocating here costs nothing in the shipped DMG.
  local size_mb=$(( $(du -sm "$stage" | cut -f1) * 2 + 100 ))
  hdiutil create -volname "Owl Cleaner" -srcfolder "$stage" -ov -format UDZO \
    -size "${size_mb}m" "$dmg" >/dev/null
  rm -rf "$stage"

  # Two ways to authenticate notarytool: a stored keychain profile (which
  # already carries the team), or an Apple ID + app-specific password, which
  # needs TEAM_ID spelled out because one Apple ID can belong to several teams.
  if [ "$SIGN_ID" != "-" ] && [ -n "${NOTARY_PROFILE:-}" ]; then
    echo "==> notarizing (keychain profile $NOTARY_PROFILE)"
    xcrun notarytool submit "$dmg" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$dmg"
  elif [ "$SIGN_ID" != "-" ] && [ -n "${APPLE_ID:-}" ] && [ -n "${APP_PASSWORD:-}" ] && [ -n "${TEAM_ID:-}" ]; then
    echo "==> notarizing (Apple ID $APPLE_ID, team $TEAM_ID)"
    xcrun notarytool submit "$dmg" --apple-id "$APPLE_ID" --password "$APP_PASSWORD" \
      --team-id "$TEAM_ID" --wait
    xcrun stapler staple "$dmg"
  fi

  du -sh "$app" "$dmg"
}

rm -rf dist
mkdir -p dist

case "$ARCH" in
  all)
    build_app x64
    build_app arm64
    build_app universal   # last, so dist/Owl Cleaner.app ends up universal
    ;;
  *) build_app "$ARCH" ;;
esac

echo "==> done"
ls -lh dist/*.dmg
if [ "$SIGN_ID" = "-" ]; then
  echo "warning: ad-hoc signed (no codesigning identity found in the keychain)."
  echo "         Downloaders must right-click -> Open on first launch, AND macOS"
  echo "         will re-ask for Full Disk Access / Automation / Shortcuts access"
  echo "         after every update, because TCC pins grants to the code hash."
fi
