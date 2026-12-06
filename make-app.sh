#!/bin/zsh
# Packages ToshLLM as a native .app bundle.
# TOSH_ARCH=x86_64 ./make-app.sh  -> cross-compile (CI on Apple Silicon runners)
set -e
cd "$(dirname "$0")"

# Version: the VERSION file is the single source of truth. Each packaging
# build bumps the last component automatically (0.81.1 -> 0.81.2). For a
# minor/major release set it explicitly: TOSH_VERSION=0.82 ./make-app.sh
# CI builds (CI=true) and TOSH_NO_BUMP=1 use the committed version as-is.
if [ -n "$TOSH_VERSION" ]; then
    VERSION="$TOSH_VERSION"
    echo "$VERSION" > VERSION
elif [ -z "$CI" ] && [ "$TOSH_NO_BUMP" != "1" ]; then
    VERSION=$(<VERSION)
    # a two-component version opens its patch series (0.86 -> 0.86.1) instead of
    # bumping the minor, which is what incrementing its last component would do
    if [ "${VERSION//[^.]/}" = "." ]; then
        VERSION="$VERSION.1"
    else
        VERSION="${VERSION%.*}.$(( ${VERSION##*.} + 1 ))"
    fi
    echo "$VERSION" > VERSION
else
    VERSION=$(<VERSION)
fi
sed -i '' -E "s/static let version = \"[^\"]*\"/static let version = \"$VERSION\"/" Sources/App/AboutTab.swift
echo "version: $VERSION"

# Stamp the no-AVX2 variant so the updater keeps it on its own channel (an AVX2 DMG
# would SIGILL on those CPUs). Set via TOSH_NO_AVX2=1 alongside build-engines.sh.
NOAVX2=$([ "$TOSH_NO_AVX2" = "1" ] && echo true || echo false)
echo "no-AVX2 variant: $NOAVX2"

if [ "$TOSH_ARCH" = "universal" ]; then
    swift build -c release --arch x86_64 --arch arm64
    SWIFT_BIN=".build/apple/Products/Release/ToshLLM"
elif [ -n "$TOSH_ARCH" ]; then
    swift build -c release --arch "$TOSH_ARCH"
    SWIFT_BIN=".build/$TOSH_ARCH-apple-macosx/release/ToshLLM"
else
    swift build -c release
    SWIFT_BIN=".build/release/ToshLLM"
fi

# Another product can be packaged from this tree without editing it: these set its name, bundle id,
# data folder, version, icon, updater and defaults (TOSH_APP_DEFAULTS), and a plain build keeps ToshLLM's.
APP_NAME="${TOSH_APP_NAME:-ToshLLM}"
BUNDLE_ID="${TOSH_BUNDLE_ID:-dev.engel.toshllm}"
PRODUCT_VERSION="${TOSH_PRODUCT_VERSION:-$VERSION}"
APP_ICON="${TOSH_APP_ICON:-AppIcon.icon}"

APP="dist/$APP_NAME.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cp "$SWIFT_BIN" "$APP/Contents/MacOS/ToshLLM"
[ -f AppIcon.icns ] && cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# llama.cpp binaries (static build = portable): vendor/ first (reproducible,
# produced by scripts/build-engines.sh), then the local development checkout.
LLAMA_STATIC="vendor/llama.cpp/build-static/bin"
[ -x "$LLAMA_STATIC/llama-server" ] || LLAMA_STATIC="$HOME/dev/repositorios/llama.cpp/build-static/bin"
if [ -x "$LLAMA_STATIC/llama-server" ]; then
    if [ ! -d "$LLAMA_STATIC/kernels" ]; then
        echo "ERROR: the precompiled kernels/ metal libraries are required; rebuild the engines" >&2
        exit 1
    fi
    mkdir -p "$APP/Contents/Resources/bin"
    # llama-perplexity ships so testers can run numeric A/Bs without building
    cp "$LLAMA_STATIC/llama-server" "$LLAMA_STATIC/llama-bench" "$LLAMA_STATIC/llama-perplexity" "$APP/Contents/Resources/bin/"
    # Drives the engine check in the Logs tab. Optional: an external engine may not
    # have it, and the button disables itself when it is missing.
    if [ -f "$LLAMA_STATIC/test-backend-ops" ]; then
        cp "$LLAMA_STATIC/test-backend-ops" "$APP/Contents/Resources/bin/"
    fi
    cp -R "$LLAMA_STATIC/kernels" "$APP/Contents/Resources/bin/"
    echo "bundled static llama-server/llama-bench from $LLAMA_STATIC"
else
    echo "WARNING: engines not built; run ./scripts/build-engines.sh first"
fi

# Math runtime: CPython with SymPy, NumPy and SciPy (scripts/build-sympy.sh; optional).
# The app only offers the settings when it is here.
SYMPY_RUNTIME="vendor/tosh-sympy"
if [ -x "$SYMPY_RUNTIME/python/bin/python3" ]; then
    SYMPY_ARCH="${TOSH_ARCH:-$(uname -m)}"
    if [ "$(awk '{print $NF}' "$SYMPY_RUNTIME/VERSION")" != "$SYMPY_ARCH" ]; then
        echo "ERROR: vendor/tosh-sympy is not built for $SYMPY_ARCH; run ARCH=$SYMPY_ARCH ./scripts/build-sympy.sh" >&2
        exit 1
    fi
    cp -R "$SYMPY_RUNTIME" "$APP/Contents/Resources/tosh-sympy"
    # The helpers come from helpers/, not from the runtime's copy, which only build-sympy.sh
    # refreshes; checked-hash bytecode is ignored if it ever disagrees with its source.
    BUNDLED_SYMPY="$APP/Contents/Resources/tosh-sympy"
    rm -rf "$BUNDLED_SYMPY/tosh_sympy" "$BUNDLED_SYMPY/tosh_scientific"
    mkdir -p "$BUNDLED_SYMPY/tosh_sympy" "$BUNDLED_SYMPY/tosh_scientific"
    cp helpers/tosh-sympy/tosh_sympy/*.py "$BUNDLED_SYMPY/tosh_sympy/"
    cp helpers/tosh-scientific/tosh_scientific/*.py "$BUNDLED_SYMPY/tosh_scientific/"
    if "$BUNDLED_SYMPY/python/bin/python3" -I -c pass 2>/dev/null; then
        "$BUNDLED_SYMPY/python/bin/python3" -I -m compileall -q -j 0 --invalidation-mode checked-hash \
            "$BUNDLED_SYMPY/tosh_sympy" "$BUNDLED_SYMPY/tosh_scientific"
    fi
    # which helper modules this runtime carries, for anyone who runs it to check
    (cd "$BUNDLED_SYMPY" && shasum -a 256 tosh_sympy/*.py tosh_scientific/*.py) > "$BUNDLED_SYMPY/HELPERS.sha256"
    echo "bundled math runtime ($(<"$SYMPY_RUNTIME/VERSION"), helpers $(shasum -a 256 < "$BUNDLED_SYMPY/HELPERS.sha256" | cut -c1-12))"
else
    echo "WARNING: math runtime not built; run ./scripts/build-sympy.sh to include it"
fi

# Web chat UI (served via llama-server --path). web-ui is the rebranded llama.cpp UI
# built by scripts/rebrand-webui.sh; test-ui is the fallback console.
mkdir -p "$APP/Contents/Resources/test-ui"
cp Assets/test-ui/index.html "$APP/Contents/Resources/test-ui/"
if [ -f Assets/web-ui/index.html ]; then
    mkdir -p "$APP/Contents/Resources/web-ui"
    (cd Assets/web-ui && tar cf - .) | (cd "$APP/Contents/Resources/web-ui" && tar xf -)
else
    echo "WARNING: Assets/web-ui missing; falling back to the basic console"
fi

mkdir -p "$APP/Contents/Resources/rich-content/mermaid/dist" \
         "$APP/Contents/Resources/rich-content/katex/dist/fonts" \
         "$APP/Contents/Resources/rich-content/marked/lib"
cp Assets/rich-content/mermaid/dist/mermaid.min.js \
   "$APP/Contents/Resources/rich-content/mermaid/dist/"
cp Assets/rich-content/katex/dist/katex.min.js \
   Assets/rich-content/katex/dist/katex.min.css \
   "$APP/Contents/Resources/rich-content/katex/dist/"
cp Assets/rich-content/katex/dist/fonts/* \
   "$APP/Contents/Resources/rich-content/katex/dist/fonts/"
cp Assets/rich-content/marked/lib/marked.umd.js \
   "$APP/Contents/Resources/rich-content/marked/lib/"
mkdir -p "$APP/Contents/Resources/rich-content/maplibre/licenses"
cp Assets/rich-content/maplibre/map.html Assets/rich-content/maplibre/toshmap.js Assets/rich-content/maplibre/maplibre-gl.css \
   "$APP/Contents/Resources/rich-content/maplibre/"
cp Assets/rich-content/maplibre/licenses/* "$APP/Contents/Resources/rich-content/maplibre/licenses/"

# Community translation overlays (English-string -> translation). Optional:
# es/en are built in; missing keys fall back to English. Copied both for the
# native app (Resources/lang) and for the web console to fetch (test-ui/lang).
if ls Assets/lang/*.json >/dev/null 2>&1; then
    mkdir -p "$APP/Contents/Resources/lang" "$APP/Contents/Resources/test-ui/lang"
    for f in Assets/lang/*.json; do
        [[ "$(basename "$f")" == _* ]] && continue   # skip _template.json
        cp "$f" "$APP/Contents/Resources/lang/"
        cp "$f" "$APP/Contents/Resources/test-ui/lang/"
    done
fi

# Local provider icons: no network requests while rendering the UI.
mkdir -p "$APP/Contents/Resources/model-icons"
cp Assets/model-icons/*.webp Assets/model-icons/sources.json "$APP/Contents/Resources/model-icons/"

# Binance Pay QR (cropped) for the donations popup
[ -f Assets/binance-qr.png ] && cp Assets/binance-qr.png "$APP/Contents/Resources/binance-qr.png"
[ -f Assets/model-hero.jpg ] && cp Assets/model-hero.jpg "$APP/Contents/Resources/model-hero.jpg"
[ -f Assets/model-hero-light.jpg ] && cp Assets/model-hero-light.jpg "$APP/Contents/Resources/model-hero-light.jpg"
[ -f Assets/settings-guide.jpg ] && cp Assets/settings-guide.jpg "$APP/Contents/Resources/settings-guide.jpg"
[ -f Assets/settings-guide-light.jpg ] && cp Assets/settings-guide-light.jpg "$APP/Contents/Resources/settings-guide-light.jpg"


# Image generation engine (stable-diffusion.cpp; optional).
# Prefer the dual Metal+CUDA engine (bin-image-mc) when present; fall back to Metal-only (bin-image).
IMAGE_MC="vendor/stable-diffusion.cpp/build-cuda/bin"
IMAGE_STATIC="vendor/stable-diffusion.cpp/build-static/bin"
if [ -x "$IMAGE_MC/sd-cli" ]; then
    mkdir -p "$APP/Contents/Resources/bin-image-mc"
    cp "$IMAGE_MC/sd-cli" "$APP/Contents/Resources/bin-image-mc/"
    for f in default.metallib ggml-metal.metal ggml-common.h ggml-metal-impl.h; do
        [ -f "$IMAGE_MC/$f" ] && cp "$IMAGE_MC/$f" "$APP/Contents/Resources/bin-image-mc/"
    done
    echo "bundled Metal+CUDA image generation engine"
elif [ -x "$IMAGE_STATIC/sd-cli" ]; then
    if [ ! -f "$IMAGE_STATIC/default.metallib" ]; then
        echo "ERROR: image-engine default.metallib is required; rebuild the engines" >&2
        exit 1
    fi
    mkdir -p "$APP/Contents/Resources/bin-image"
    cp "$IMAGE_STATIC/sd-cli" "$APP/Contents/Resources/bin-image/"
    cp "$IMAGE_STATIC/default.metallib" "$APP/Contents/Resources/bin-image/"
    echo "bundled image generation engine"
fi

# Speech-to-text engine (whisper.cpp; optional).
# Prefer the dual Metal+CUDA pair (bin-audio-mc) when both halves are present; fall back to Metal-only (bin-audio).
WHISPER_MC="vendor/whisper.cpp/build-cuda/bin"
WHISPER_STATIC="vendor/whisper.cpp/build-static/bin"
if [ -x "$WHISPER_MC/whisper-cli" ] && [ -x "$WHISPER_MC/whisper-server" ]; then
    mkdir -p "$APP/Contents/Resources/bin-audio-mc"
    cp "$WHISPER_MC/whisper-cli" "$WHISPER_MC/whisper-server" \
       "$APP/Contents/Resources/bin-audio-mc/"
    [ -f "$WHISPER_MC/default.metallib" ] && cp "$WHISPER_MC/default.metallib" "$APP/Contents/Resources/bin-audio-mc/"
    echo "bundled Metal+CUDA Whisper.cpp speech-to-text engine"
elif [ -x "$WHISPER_STATIC/whisper-cli" ]; then
    if [ ! -x "$WHISPER_STATIC/whisper-server" ]; then
        echo "ERROR: whisper-server is required for the always-loaded speech mode; rebuild the engines" >&2
        exit 1
    fi
    if [ ! -f "$WHISPER_STATIC/default.metallib" ]; then
        echo "ERROR: Whisper.cpp default.metallib is required; rebuild the engines" >&2
        exit 1
    fi
    mkdir -p "$APP/Contents/Resources/bin-audio"
    cp "$WHISPER_STATIC/whisper-cli" "$WHISPER_STATIC/whisper-server" \
       "$APP/Contents/Resources/bin-audio/"
    cp "$WHISPER_STATIC/default.metallib" "$APP/Contents/Resources/bin-audio/"
    echo "bundled Whisper.cpp speech-to-text engine"
fi

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>            <string>$APP_NAME</string>
    <key>CFBundleDisplayName</key>     <string>$APP_NAME</string>
    <key>CFBundleIdentifier</key>      <string>$BUNDLE_ID</string>
    <key>CFBundleExecutable</key>      <string>ToshLLM</string>
    <key>CFBundleVersion</key>         <string>$PRODUCT_VERSION</string>
    <key>CFBundleShortVersionString</key> <string>$PRODUCT_VERSION</string>
    <key>TOSHNoAVX2</key>              <$NOAVX2/>
    <key>CFBundlePackageType</key>     <string>APPL</string>
    <key>LSMinimumSystemVersion</key>  <string>14.0</string>
    <key>NSHighResolutionCapable</key> <true/>
    <key>CFBundleIconFile</key>        <string>AppIcon</string>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsLocalNetworking</key> <true/>
    </dict>
    <key>NSLocalNetworkUsageDescription</key>
    <string>$APP_NAME can expose and advertise its local OpenAI-compatible API to devices on your trusted local network.</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>$APP_NAME records audio only when you press the microphone button, for local Whisper transcription or an audio-capable model.</string>
    <key>NSSpeechRecognitionUsageDescription</key>
    <string>$APP_NAME uses Apple's on-device speech recognition only when you select Apple Dictation and press the microphone button.</string>
    <key>NSBonjourServices</key>
    <array>
        <string>_http._tcp.</string>
    </array>
</dict>
</plist>
EOF

# the app reads its identity from these keys; a plain build has none of them
PLIST="$APP/Contents/Info.plist"
if [ "$APP_NAME" != ToshLLM ]; then
    /usr/libexec/PlistBuddy -c "Add :TOSHProductName string $APP_NAME" \
        -c "Add :TOSHIdentifier string $BUNDLE_ID" \
        -c "Add :TOSHDataFolder string ${TOSH_DATA_FOLDER:-$APP_NAME}" \
        -c "Add :TOSHProductVersion string $PRODUCT_VERSION" "$PLIST"
    echo "identity: $APP_NAME ($BUNDLE_ID) $PRODUCT_VERSION, built on ToshLLM $VERSION"
fi
if [ "$TOSH_UPDATES" = 0 ]; then
    /usr/libexec/PlistBuddy -c "Add :TOSHUpdatesDisabled bool true" "$PLIST"
    echo "in-app updates: off"
fi
# a plist of settings keys whose defaults this product sets differently; what the user changes still wins
if [ -n "${TOSH_APP_DEFAULTS:-}" ]; then
    plutil -lint -s "$TOSH_APP_DEFAULTS"
    cp "$TOSH_APP_DEFAULTS" "$APP/Contents/Resources/AppDefaults.plist"
    echo "defaults from $TOSH_APP_DEFAULTS"
fi
# a folder of extensions in the format of docs/extensions.md, on by default inside the app
if [ -n "$TOSH_APP_EXTENSIONS" ]; then
    cp -R "$TOSH_APP_EXTENSIONS" "$APP/Contents/Resources/extensions"
    echo "bundled extensions from $TOSH_APP_EXTENSIONS"
fi

# macOS 26 Liquid Glass icon: compile the layered AppIcon.icon when the
# toolchain has actool 26+; ships Assets.car plus a freshly rendered legacy
# icns. Without it the repo icns above remains the icon.
# CLT-only setups need Xcode.app spelled out (same story as scripts/test.sh).
ACTOOL=$(xcrun --find actool 2>/dev/null || true)
if [ -z "$ACTOOL" ] && [ -x /Applications/Xcode.app/Contents/Developer/usr/bin/actool ]; then
    ACTOOL=/Applications/Xcode.app/Contents/Developer/usr/bin/actool
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
if [ -d "$APP_ICON" ] && [ -n "$ACTOOL" ]; then
    ICONTMP=$(mktemp -d)
    if "$ACTOOL" "$APP_ICON" --compile "$ICONTMP" --platform macosx \
        --minimum-deployment-target 14.0 --app-icon AppIcon \
        --output-partial-info-plist "$ICONTMP/icon.plist" > /dev/null 2>&1 \
        && [ -f "$ICONTMP/Assets.car" ]; then
        cp "$ICONTMP/Assets.car" "$APP/Contents/Resources/"
        [ -f "$ICONTMP/AppIcon.icns" ] && cp "$ICONTMP/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
        /usr/libexec/PlistBuddy -c "Add :CFBundleIconName string AppIcon" "$APP/Contents/Info.plist" 2>/dev/null || true
        echo "bundled Liquid Glass icon (Assets.car + rendered icns)"
    fi
    rm -rf "$ICONTMP"
fi

# a binary built for a newer macOS than the app's floor fails to launch on the testers'
# systems with a dyld symbol error, and only there, so refuse to package it
for exe in "$APP/Contents/Resources/bin/"**/*(.N) \
           "$APP/Contents/Resources/bin-image/"*(.N) "$APP/Contents/Resources/bin-audio/"*(.N) \
           "$APP/Contents/Resources/bin-image-mc/"*(.N) "$APP/Contents/Resources/bin-audio-mc/"*(.N) \
           "$APP/Contents/Resources/tosh-sympy/python/bin/python3"(.N) \
           "$APP/Contents/Resources/tosh-sympy/"**/*.(so|dylib)(.N); do
    [ -f "$exe" ] || continue
    # shader sources and headers ship next to the MC sd-cli; not binaries
    case "$exe" in *.metallib|*.metal|*.h) continue;; esac
    minos=$(otool -l "$exe" 2>/dev/null | awk '/LC_BUILD_VERSION/{f=1} f&&/^ *minos/{print $2; exit}')
    [ -z "$minos" ] && continue
    if [ "${minos%%.*}" -gt 14 ]; then
        echo "ERROR: $(basename "$exe") targets macOS $minos but the app runs on 14.0+; rebuild with ./scripts/build-engines.sh" >&2
        exit 1
    fi
done

[ -x "$APP/Contents/Resources/bin/llama-server" ] && codesign --force -s - "$APP/Contents/Resources/bin/"*(.)
[ -x "$APP/Contents/Resources/bin-image/sd-cli" ] && codesign --force -s - "$APP/Contents/Resources/bin-image/"*
[ -x "$APP/Contents/Resources/bin-audio/whisper-cli" ] && codesign --force -s - "$APP/Contents/Resources/bin-audio/"*
# Sign the MC executables; the image directory also contains shader sources and headers.
if [ -x "$APP/Contents/Resources/bin-image-mc/sd-cli" ]; then
    codesign --force -s - "$APP/Contents/Resources/bin-image-mc/sd-cli"
fi
for tool in whisper-cli whisper-server; do
    if [ -x "$APP/Contents/Resources/bin-audio-mc/$tool" ]; then
        codesign --force -s - "$APP/Contents/Resources/bin-audio-mc/$tool"
    fi
done
if [ -x "$APP/Contents/Resources/tosh-sympy/python/bin/python3" ]; then
    # NumPy and SciPy are made of extension modules and libraries: each is a Mach-O that needs its own signature
    codesign --force -s - "$APP/Contents/Resources/tosh-sympy/"**/*.(so|dylib)(.N) \
                          "$APP/Contents/Resources/tosh-sympy/python/bin/python3"
fi
codesign --force --entitlements ToshLLM.entitlements -s - "$APP"
echo "Done: $APP"
