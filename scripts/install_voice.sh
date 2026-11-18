#!/usr/bin/env bash
# Installs Pearl's on-device neural voice (Kokoro-82M via mlx-audio).
#
# What it does:
#   1. Checks for Apple Silicon and a Python 3.10 or newer.
#   2. Creates (or reuses) a virtual environment at:
#        ~/Library/Application Support/Pearl/voice-venv
#   3. Installs mlx-audio, misaki[en] (Kokoro text front end), soundfile and numpy into that environment.
#   4. Runs the server's self-test, which downloads the Kokoro weights once (about 350 MB)
#      into the Hugging Face cache and synthesizes a test phrase.
#   5. Writes a marker file that tells Pearl the voice is ready.
#
# Safe to re-run. Only the Pearl voice environment is touched.
#
# Usage: bash scripts/install_voice.sh

set -euo pipefail

APP_SUPPORT="${HOME}/Library/Application Support/Pearl"
VENV_DIR="${APP_SUPPORT}/voice-venv"
VENV_PY="${VENV_DIR}/bin/python"
MARKER="${VENV_DIR}/.pearl_voice_ok"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SERVER="${SCRIPT_DIR}/pearl_tts_server.py"
MIN_MAJOR=3
MIN_MINOR=10

say()  { printf '%s\n' "$*"; }
step() { printf '\n==> %s\n' "$*"; }
fail() { printf '\nError: %s\n' "$*" >&2; exit 1; }

say "Pearl voice installer"
say "Environment: ${VENV_DIR}"
say "Size note: the Kokoro model and dependencies total about 350 MB. This is a one-time download."

# 1. Platform check.
step "Checking this Mac"
if [[ "$(uname -s)" != "Darwin" ]]; then
    fail "Pearl's neural voice runs only on macOS."
fi
if [[ "$(uname -m)" != "arm64" ]]; then
    fail "Pearl's neural voice needs Apple Silicon (arm64). This Mac reports $(uname -m)."
fi
say "Apple Silicon detected."

if [[ ! -f "${SERVER}" ]]; then
    fail "Cannot find pearl_tts_server.py next to this installer (expected ${SERVER})."
fi

# 2. Find Python 3.10 or newer.
step "Looking for Python ${MIN_MAJOR}.${MIN_MINOR} or newer"
python_ok() {
    local candidate="$1"
    [[ -x "${candidate}" ]] || return 1
    "${candidate}" -c "import sys; sys.exit(0 if sys.version_info >= (${MIN_MAJOR}, ${MIN_MINOR}) else 1)" 2>/dev/null
}

PYTHON_BIN=""
# Prefer a venv we already created, then explicit minor versions, then the generic names.
search_list=("${VENV_PY}")
for minor in 14 13 12 11 10; do
    if command -v "python3.${minor}" >/dev/null 2>&1; then
        search_list+=("$(command -v "python3.${minor}")")
    fi
    search_list+=("/opt/homebrew/bin/python3.${minor}" "/usr/local/bin/python3.${minor}")
done
if command -v python3 >/dev/null 2>&1; then
    search_list+=("$(command -v python3)")
fi
search_list+=("/opt/homebrew/bin/python3" "/usr/local/bin/python3" "/usr/bin/python3")

for candidate in "${search_list[@]}"; do
    if python_ok "${candidate}"; then
        PYTHON_BIN="${candidate}"
        break
    fi
done

if [[ -z "${PYTHON_BIN}" ]]; then
    found="$(command -v python3 2>/dev/null || echo 'none')"
    installed_version="unknown"
    if [[ "${found}" != "none" ]]; then
        installed_version="$("${found}" -c 'import sys; print("%d.%d" % sys.version_info[:2])' 2>/dev/null || echo unknown)"
    fi
    fail "Python ${MIN_MAJOR}.${MIN_MINOR} or newer is required (python3 on this Mac is ${installed_version}).
Install a current Python, for example with Homebrew:  brew install python@3.12
Then run this installer again."
fi
say "Using $("${PYTHON_BIN}" -c 'import sys; print("Python %d.%d.%d" % sys.version_info[:3])') at ${PYTHON_BIN}"

# 3. Create or reuse the virtual environment.
step "Preparing the virtual environment"
if [[ -x "${VENV_PY}" ]] && ! "${VENV_PY}" -c "import sys; sys.exit(0 if sys.version_info >= (${MIN_MAJOR}, ${MIN_MINOR}) else 1)" 2>/dev/null; then
    say "Existing environment uses an older Python. Rebuilding it."
    rm -rf "${VENV_DIR}"
fi
if [[ ! -x "${VENV_PY}" ]]; then
    mkdir -p "${APP_SUPPORT}"
    "${PYTHON_BIN}" -m venv "${VENV_DIR}" || fail "Could not create the virtual environment at ${VENV_DIR}."
    say "Created ${VENV_DIR}"
else
    say "Reusing ${VENV_DIR}"
fi
# The marker belongs to the previous install; remove it until the self-test passes again.
rm -f "${MARKER}"

# 4. Install dependencies. Kokoro's text front end (misaki, English extra) is required by mlx-audio.
step "Installing mlx-audio, misaki[en], soundfile and numpy (this can take several minutes on first run)"
"${VENV_PY}" -m pip install --upgrade pip mlx-audio "misaki[en]" soundfile numpy \
    || fail "pip could not install the voice dependencies. Check your network connection and run this installer again."

# misaki[en] needs the spaCy English model. Download it only when it is actually missing.
if ! misaki_err="$("${VENV_PY}" -c 'import misaki.en' 2>&1)"; then
    if "${VENV_PY}" -c 'import spacy' >/dev/null 2>&1 && ! "${VENV_PY}" -c 'import en_core_web_sm' >/dev/null 2>&1; then
        step "Downloading the spaCy English model used by misaki (one-time)"
        "${VENV_PY}" -m spacy download en_core_web_sm \
            || fail "Could not download the spaCy model en_core_web_sm. Check your network connection and run this installer again."
    fi
    if ! misaki_err="$("${VENV_PY}" -c 'import misaki.en' 2>&1)"; then
        printf '%s\n' "${misaki_err}" >&2
        fail "misaki.en still cannot be imported after installing its dependencies. See the message above."
    fi
fi
say "misaki text front end is ready."

# espeak-ng is optional. misaki uses it only for words its dictionary does not know.
if ! command -v espeak-ng >/dev/null 2>&1; then
    say "Hint: optional. For better pronunciation of rare words, install espeak-ng with: brew install espeak-ng"
fi

# 5. Self-test: loads the model once (downloads the weights on first run) and synthesizes a phrase.
step "Loading Kokoro and synthesizing a test phrase (the first run downloads the model)"
"${VENV_PY}" "${SERVER}" --selftest \
    || fail "The voice self-test failed. Read the messages above, fix the cause, and run this installer again."

# 6. Mark the install as ready for Pearl.
{
    printf 'pearl_tts_server=%s\n' "$(basename "${SERVER}")"
    printf 'installed_at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
} > "${MARKER}"

step "Done"
say "Pearl's neural voice is installed and ready."
say "Open Pearl > Settings > Voice and choose 'Neural (Kokoro)'."
say "After this one-time download, speech runs entirely on this Mac."
