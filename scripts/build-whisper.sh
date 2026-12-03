#!/bin/bash
# Build the pinned, self-contained whisper.cpp command-line engine for LocalScribe.
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SOURCE_DIR="$PROJECT_ROOT/.vendor/whisper.cpp"
TOOLS_DIR="$PROJECT_ROOT/.build-tools"
BUILD_DIR="$TOOLS_DIR/whisper-arm64"
RUNTIME_DIR="$PROJECT_ROOT/.runtime"
WHISPER_TAG="v1.8.2"
WHISPER_COMMIT="4979e04f5dcaccb36057e059bbaed8a2f5288315"
CMAKE_VERSION="3.31.6"

if [[ "$(uname -s)" != "Darwin" || "$(uname -m)" != "arm64" ]]; then
    echo "LocalScribe's bundled engine must be built on an Apple Silicon Mac." >&2
    exit 1
fi
xcrun --find clang >/dev/null
mkdir -p "$PROJECT_ROOT/.vendor" "$TOOLS_DIR" "$RUNTIME_DIR" "$PROJECT_ROOT/licenses"

if [[ ! -d "$SOURCE_DIR/.git" ]]; then
    git clone --depth 1 --branch "$WHISPER_TAG" \
        https://github.com/ggml-org/whisper.cpp.git "$SOURCE_DIR"
fi
if [[ "$(git -C "$SOURCE_DIR" rev-parse HEAD)" != "$WHISPER_COMMIT" ]]; then
    echo "Unexpected whisper.cpp revision. Expected $WHISPER_COMMIT ($WHISPER_TAG)." >&2
    exit 1
fi
if [[ -n "$(git -C "$SOURCE_DIR" status --porcelain --untracked-files=no)" ]]; then
    echo "The pinned whisper.cpp source contains changes; refusing to build an unverified engine." >&2
    exit 1
fi

# Keep the build dependency local; no Homebrew or global Python installation changes.
if [[ ! -x "$TOOLS_DIR/venv/bin/python" ]]; then
    /usr/bin/python3 -m venv "$TOOLS_DIR/venv"
fi
if ! "$TOOLS_DIR/venv/bin/python" -c \
    "import importlib.metadata; assert importlib.metadata.version('cmake') == '$CMAKE_VERSION'" \
    >/dev/null 2>&1; then
    "$TOOLS_DIR/venv/bin/python" -m pip install --disable-pip-version-check "cmake==$CMAKE_VERSION"
fi
CMAKE="$TOOLS_DIR/venv/bin/cmake"

"$CMAKE" -S "$SOURCE_DIR" -B "$BUILD_DIR" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=13.0 \
    -DBUILD_SHARED_LIBS=OFF \
    -DGGML_BACKEND_DL=OFF \
    -DGGML_NATIVE=OFF \
    -DGGML_METAL=ON \
    -DGGML_METAL_EMBED_LIBRARY=ON \
    -DGGML_ACCELERATE=ON \
    -DGGML_BLAS=OFF \
    -DGGML_OPENMP=OFF \
    -DWHISPER_BUILD_TESTS=OFF \
    -DWHISPER_BUILD_EXAMPLES=ON \
    -DWHISPER_BUILD_SERVER=OFF \
    -DWHISPER_CURL=OFF \
    -DWHISPER_SDL2=OFF
"$CMAKE" --build "$BUILD_DIR" --config Release --target whisper-cli --parallel 2

install -m 755 "$BUILD_DIR/bin/whisper-cli" "$RUNTIME_DIR/whisper-cli"
cp "$SOURCE_DIR/LICENSE" "$PROJECT_ROOT/licenses/whisper-LICENSE"
cp "$SOURCE_DIR/LICENSE" "$RUNTIME_DIR/whisper-LICENSE"
cat > "$RUNTIME_DIR/whisper-version.json" <<EOF
{
  "engine": "whisper.cpp",
  "version": "$WHISPER_TAG",
  "commit": "$WHISPER_COMMIT",
  "architecture": "arm64",
  "minimumMacOS": "13.0",
  "metal": true,
  "embeddedMetalLibrary": true,
  "accelerate": true,
  "sharedWhisperLibraries": false
}
EOF

# Reject accidental build-machine dependencies before the engine is bundled.
otool -L "$RUNTIME_DIR/whisper-cli"
if otool -L "$RUNTIME_DIR/whisper-cli" | tail -n +2 | \
    awk '{print $1}' | grep -Ev '^(/System/Library/|/usr/lib/)' >/dev/null; then
    echo "Engine unexpectedly links a library outside macOS system locations." >&2
    exit 1
fi
"$RUNTIME_DIR/whisper-cli" --help >/dev/null 2>&1
echo "Built $RUNTIME_DIR/whisper-cli ($WHISPER_TAG, $WHISPER_COMMIT)"
