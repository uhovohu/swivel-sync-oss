#!/bin/bash
# Build Swivel as a proper .app bundle.
#
# Usage:
#   ./build-app.sh                    Build into ./build/Swivel Sync.app
#   ./build-app.sh --install          Also copy into /Applications (replaces if present)
#   ./build-app.sh --notarize         Build + notarize + staple (needs NOTARY_PROFILE)
#   ./build-app.sh --release          Build [+ notarize] + zip + emit SHA-256
#
# Environment overrides:
#   MARKETING_VERSION=1.0.1           Override CFBundleShortVersionString (default: newest sync-X.Y.Z tag)
#   BUILD_NUMBER=42                   Override CFBundleVersion (default: git rev count, or 1)
#   SIGN_IDENTITY="Developer ID Application: …"
#                                     Signing identity. Auto-detected from the
#                                     keychain; falls back to ad-hoc.
#   NOTARY_PROFILE=swivel-notary      notarytool keychain profile. When set,
#                                     --release notarizes + staples before zipping.
#   NOTARY_KEYCHAIN=/path/to.keychain-db
#                                     Keychain holding that profile. Only needed
#                                     when it isn't the default keychain (CI
#                                     stores it in an ephemeral one).

set -euo pipefail
cd "$(dirname "$0")"

# Swivel Sync fork: APP_NAME stays "Swivel" (SPM executable);
# DISPLAY_NAME is the bundle / menu-bar name; own bundle ID so it
# never collides with the official Swivel.
APP_NAME="Swivel"
DISPLAY_NAME="Swivel Sync"
BUNDLE_ID="com.uhovohu.swivel-sync"
BUILD_DIR="build"
APP_DIR="$BUILD_DIR/${DISPLAY_NAME}.app"

# Version metadata. Marketing version is a human-readable semver string
# surfaced in the About dialog. Build number should monotonically increase
# per build — git rev-count is a sensible default when available.
if [[ -z "${MARKETING_VERSION:-}" ]]; then
    LATEST_TAG=$(git tag --list 'sync-*' --sort=-v:refname 2>/dev/null | head -1)
    MARKETING_VERSION="${LATEST_TAG#sync-}"
    MARKETING_VERSION="${MARKETING_VERSION:-0.0.0}"
fi
if [[ -z "${BUILD_NUMBER:-}" ]]; then
    BUILD_NUMBER="$(git rev-list --count HEAD 2>/dev/null || echo 1)"
fi

echo "==> Compiling Swivel ${MARKETING_VERSION} (build ${BUILD_NUMBER})"
# The swiftbuild engine (default since Swift 6.4) stamps the binary with the
# deployment target as its SDK version, so macOS treats the app as built
# against the macOS 13 SDK and withholds the current system look.
BUILD_FLAGS=(-c release --build-system native)
swift build "${BUILD_FLAGS[@]}" 2>&1 | { grep -v "'--build-system native' has been deprecated" || true; }

BIN_PATH="$(swift build "${BUILD_FLAGS[@]}" --show-bin-path 2>/dev/null)/${APP_NAME}"
if [[ ! -f "$BIN_PATH" ]]; then
    echo "Build failed: $BIN_PATH not found" >&2
    exit 1
fi

echo "==> Assembling ${APP_NAME}.app"
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources/bin"

cp "$BIN_PATH" "$APP_DIR/Contents/MacOS/${APP_NAME}"

# Icon Composer file: only the arrows artwork layer; macOS draws the tile, glass and
# appearance variants. actool also writes AppIcon.icns for macOS 13–15.
xcrun actool Resources/AppIcon.icon --compile "$APP_DIR/Contents/Resources" \
    --platform macosx --minimum-deployment-target 13.0 --app-icon AppIcon \
    --output-partial-info-plist "$BUILD_DIR/icon.plist" --output-format human-readable-text
test -s "$APP_DIR/Contents/Resources/Assets.car"
test -s "$APP_DIR/Contents/Resources/AppIcon.icns"

# Swivel Sync: monochrome icons (template images): menu bar, Settings tabs.
for icon in MenuBarIcon.png MenuBarSync.png Settings{General,Claude,CLI,CPA,API}.pdf; do
    if [[ -f "Resources/$icon" ]]; then
        cp "Resources/$icon" "$APP_DIR/Contents/Resources/$icon"
    fi
done

# Swivel Sync: the command-line quota queries ship inside the app, so the
# commands come and update with it. ~/.local/bin links point here.
for f in claude-usage cli-usage cpa-usage api-usage agy-account _quota_usage.py; do
    cp "scripts/$f" "$APP_DIR/Contents/Resources/bin/$f"
done
chmod 755 "$APP_DIR/Contents/Resources/bin/"{claude-usage,cli-usage,cpa-usage,api-usage,agy-account}
ln -sf agy-account "$APP_DIR/Contents/Resources/bin/agy-auto"

YEAR="$(date +%Y)"
cat > "$APP_DIR/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>${DISPLAY_NAME}</string>
    <key>CFBundleDisplayName</key>
    <string>${DISPLAY_NAME}</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUMBER}</string>
    <key>CFBundleShortVersionString</key>
    <string>${MARKETING_VERSION}</string>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.productivity</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSHumanReadableCopyright</key>
    <string>Copyright © ${YEAR} Swivel contributors. MIT License.</string>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
</dict>
</plist>
PLIST
/usr/libexec/PlistBuddy -c "Merge $BUILD_DIR/icon.plist" "$APP_DIR/Contents/Info.plist"

# ---------------------------------------------------------------------------
# Code signing
#
# Two modes:
#   Developer ID  — when SIGN_IDENTITY is set (or a Developer ID Application
#                   identity is found in the keychain). Adds the hardened
#                   runtime + secure timestamp, which notarization REQUIRES.
#   Ad-hoc        — fallback. The signature changes on every build, so
#                   Keychain asks again after each update.
#
# The bundle contains one executable and resources, with no nested code.
# Signing the app covers the executable and seals the bundle resources.
# ---------------------------------------------------------------------------
if [[ -z "${SIGN_IDENTITY:-}" ]]; then
    # Auto-detect a Developer ID Application identity; empty if none.
    SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
        | sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p' | head -1)"
fi

if [[ -n "$SIGN_IDENTITY" ]]; then
    echo "==> Signing with: $SIGN_IDENTITY"
    codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$APP_DIR"

    codesign --verify --strict --verbose=2 "$APP_DIR" 2>&1 | sed 's/^/    /'
else
    # Ad-hoc signing satisfies the local loader.
    echo "==> Signing ad-hoc (no Developer ID identity found)"
    echo "    Set SIGN_IDENTITY, or install a Developer ID Application cert,"
    echo "    to produce a distributable build."
    codesign --force --sign - "$APP_DIR" >/dev/null
fi

echo "==> Built: $APP_DIR"

case "${1:-}" in
    --install)
        DEST="/Applications/${DISPLAY_NAME}.app"
        if [[ -e "$DEST" ]]; then
            echo "==> Replacing $DEST"
            rm -rf "$DEST"
        fi
        cp -R "$APP_DIR" "$DEST"
        # Only the installed copy should be registered under the bundle ID.
        /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
            -u "$APP_DIR" 2>/dev/null || true
        echo "==> Installed to $DEST"
        echo "Launch with: open \"$DEST\""
        ;;

    --notarize | --release)
        # Notarize + staple BEFORE zipping, when a notary profile is
        # configured. Order matters: stapling rewrites the .app, so a zip
        # made beforehand would ship an unstapled bundle.
        #
        #   Build → codesign → notarize → staple → zip
        #
        # Set up credentials once with:
        #   xcrun notarytool store-credentials "swivel-notary" \
        #       --apple-id <email> --team-id <TEAMID> --password <app-specific>
        if [[ -n "${NOTARY_PROFILE:-}" ]]; then
            if [[ -z "$SIGN_IDENTITY" ]]; then
                echo "Refusing to notarize an ad-hoc signed app — set SIGN_IDENTITY." >&2
                exit 1
            fi
            NOTARIZE_ZIP="$BUILD_DIR/${APP_NAME}-notarize.zip"
            echo "==> Submitting to Apple notary service (this can take a few minutes)"
            ditto -c -k --keepParent "$APP_DIR" "$NOTARIZE_ZIP"
            NOTARY_ARGS=(--keychain-profile "$NOTARY_PROFILE")
            [[ -n "${NOTARY_KEYCHAIN:-}" ]] && NOTARY_ARGS+=(--keychain "$NOTARY_KEYCHAIN")
            xcrun notarytool submit "$NOTARIZE_ZIP" "${NOTARY_ARGS[@]}" --wait
            rm -f "$NOTARIZE_ZIP"
            echo "==> Stapling ticket"
            xcrun stapler staple "$APP_DIR"
            spctl -a -vvv -t install "$APP_DIR" 2>&1 | sed 's/^/    /'
        elif [[ "${1:-}" == "--notarize" ]]; then
            echo "NOTARY_PROFILE is not set — nothing to submit." >&2
            echo "See the comment above this block for the one-time setup." >&2
            exit 1
        fi

        # --notarize stops here; --release continues on to package the zip.
        [[ "${1:-}" == "--notarize" ]] && exit 0

        # Produce a distributable zip + SHA-256 suitable for attaching
        # to a GitHub release.
        ZIP_NAME="${APP_NAME}-${MARKETING_VERSION}.zip"
        ZIP_PATH="$BUILD_DIR/$ZIP_NAME"
        (cd "$BUILD_DIR" && ditto -c -k --keepParent "${DISPLAY_NAME}.app" "$ZIP_NAME")
        SHA="$(shasum -a 256 "$ZIP_PATH" | awk '{print $1}')"

        # A .dmg alongside it — the nicer human download: mounts to a window
        # with the app and a drag-target alias to /Applications. Built from
        # the already-stapled .app, so the copy the user drags out carries its
        # own notarization ticket.
        DMG_NAME="${APP_NAME}-${MARKETING_VERSION}.dmg"
        DMG_PATH="$BUILD_DIR/$DMG_NAME"
        rm -f "$DMG_PATH"
        scripts/make-dmg.sh "$APP_DIR" "$DMG_PATH" "${APP_NAME}"

        # The disk image is a separate signable/notarizable artifact from the
        # app inside it. Sign + notarize it too, or downloading the .dmg
        # itself trips Gatekeeper even though the app within is clean.
        if [[ -n "$SIGN_IDENTITY" ]]; then
            codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG_PATH"
        fi
        if [[ -n "${NOTARY_PROFILE:-}" && -n "$SIGN_IDENTITY" ]]; then
            echo "==> Notarizing $DMG_NAME"
            xcrun notarytool submit "$DMG_PATH" "${NOTARY_ARGS[@]}" --wait
            xcrun stapler staple "$DMG_PATH"
        fi
        DMG_SHA="$(shasum -a 256 "$DMG_PATH" | awk '{print $1}')"
        echo ""
        echo "==> Release artifacts"
        echo "     Zip:    $ZIP_PATH"
        echo "     SHA256: $SHA"
        echo "     DMG:    $DMG_PATH"
        echo "     SHA256: $DMG_SHA"
        echo ""
        echo "Attach the zip to your GitHub release and paste the SHA-256"
        echo "into the release notes so users can verify the download."
        ;;

    "")
        echo "To install: ./build-app.sh --install"
        echo "To run locally: open \"$APP_DIR\""
        echo "To make a release zip: ./build-app.sh --release"
        ;;

    *)
        echo "Unknown option: $1" >&2
        echo "Usage: $0 [--install | --release]" >&2
        exit 2
        ;;
esac
