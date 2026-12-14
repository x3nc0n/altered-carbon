#!/usr/bin/env bash
# altered-carbon-mac.sh — Bootstrap a fresh macOS developer environment.
#
# Usage:
#   ./altered-carbon-mac.sh --personal                          # personal mode (core apps)
#   ./altered-carbon-mac.sh --work                              # work mode (core + personal + work apps)
#   ./altered-carbon-mac.sh --personal --omp-theme catppuccin   # different oh-my-posh theme
#   ./altered-carbon-mac.sh --work --nerd-font FiraCode         # different Nerd Font
#   ./altered-carbon-mac.sh --personal --skip spotify           # skip specific packages
#   ./altered-carbon-mac.sh --work --extra firefox              # add extra casks

set -uo pipefail

# ── Defaults ──────────────────────────────────────────────────────────────────

MODE=""
OMP_THEME="night-owl"
NERD_FONT="CodeNewRoman"
SKIP_PACKAGES=()
EXTRA_PACKAGES=()
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ── Colours ───────────────────────────────────────────────────────────────────

GREEN='\033[0;32m'
YELLOW='\033[0;33m'
CYAN='\033[0;36m'
RED='\033[0;31m'
NC='\033[0m' # No Colour

info()    { printf "${CYAN}%s${NC}\n" "$*"; }
ok()      { printf "${GREEN}  Done: %s${NC}\n" "$*"; }
skip()    { printf "${YELLOW}  Skipped: %s${NC}\n" "$*"; }
warn()    { printf "${YELLOW}  Warning: %s${NC}\n" "$*" >&2; }
fail()    { printf "${RED}  Error: %s${NC}\n" "$*" >&2; }

# ── Argument Parsing ──────────────────────────────────────────────────────────

print_usage() {
    cat <<EOF
Usage: $(basename "$0") --personal | --work [OPTIONS]

Modes:
  --personal, -p    Install core apps (dev tools, productivity, media)
  --work, -w        Install everything from personal + work-only apps

Options:
  --omp-theme NAME  oh-my-posh theme (default: night-owl)
  --nerd-font NAME  Nerd Font to install (default: CodeNewRoman)
  --skip PKG        Brew formula/cask to skip (repeatable)
  --extra PKG       Extra brew cask to install (repeatable)
  --help, -h        Show this help
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --personal|-p) MODE="personal"; shift ;;
        --work|-w)     MODE="work"; shift ;;
        --omp-theme)   OMP_THEME="$2"; shift 2 ;;
        --nerd-font)   NERD_FONT="$2"; shift 2 ;;
        --skip)        SKIP_PACKAGES+=("$2"); shift 2 ;;
        --extra)       EXTRA_PACKAGES+=("$2"); shift 2 ;;
        --help|-h)     print_usage; exit 0 ;;
        *)             fail "Unknown argument: $1"; print_usage; exit 1 ;;
    esac
done

if [[ -z "$MODE" ]]; then
    fail "You must specify --personal or --work."
    print_usage
    exit 1
fi

# ── Helper Functions ──────────────────────────────────────────────────────────

is_skipped() {
    local pkg="$1"
    if [[ ${#SKIP_PACKAGES[@]} -gt 0 ]]; then
        for s in "${SKIP_PACKAGES[@]}"; do
            [[ "$s" == "$pkg" ]] && return 0
        done
    fi
    return 1
}

APP_EXISTS_LOCATION=""

app_exists() {
    local app_name="$1"
    local system_app="/Applications/${app_name}.app"
    local user_app="$HOME/Applications/${app_name}.app"

    APP_EXISTS_LOCATION=""

    if [[ -d "$system_app" ]]; then
        APP_EXISTS_LOCATION="/Applications"
        return 0
    fi

    if [[ -d "$user_app" ]]; then
        APP_EXISTS_LOCATION="~/Applications"
        return 0
    fi

    return 1
}

resolve_terminal_font_ps_name() {
    local font_name="$1"
    local family="${font_name} Nerd Font Mono"
    local ps_name=""

    if ! command -v fc-list &>/dev/null; then
        warn "fontconfig (fc-list) not found. Terminal.app font configuration skipped."
        return 1
    fi

    ps_name="$(fc-list ":family=${family}:style=Regular" -f '%{postscriptname}\n' 2>/dev/null | awk 'NF { print; exit }')"

    if [[ -z "$ps_name" ]]; then
        ps_name="$(fc-list ":family=${family}" -f '%{style}|%{postscriptname}\n' 2>/dev/null | awk -F'|' '
            $2 != "" && ($1 == "Regular" || $1 == "Book" || $1 == "Roman") { print $2; exit }
        ')"
    fi

    if [[ -z "$ps_name" ]]; then
        ps_name="$(fc-list ":family=${family}" -f '%{style}|%{postscriptname}\n' 2>/dev/null | awk -F'|' '
            $2 != "" && $1 !~ /(Bold|Italic|Oblique)/ { print $2; exit }
        ')"
    fi

    if [[ -z "$ps_name" ]]; then
        warn "Could not determine the PostScript name for ${family}. Terminal.app font configuration skipped."
        return 1
    fi

    printf '%s\n' "$ps_name"
}

resolve_ghostty_command() {
    local candidate

    for candidate in \
        "/Applications/Ghostty.app/Contents/MacOS/ghostty" \
        "$HOME/Applications/Ghostty.app/Contents/MacOS/ghostty"; do
        if [[ -x "$candidate" ]]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done

    if command -v ghostty &>/dev/null; then
        command -v ghostty
        return 0
    fi

    return 1
}

resolve_ghostty_theme() {
    local fallback_theme="Catppuccin Frappe"
    local ghostty_cmd=""
    local theme_list=""
    local theme_name=""
    local theme_candidates=(
        "night-owl"
        "Night Owl"
        "Night_Owl"
    )

    if ! ghostty_cmd="$(resolve_ghostty_command)"; then
        printf '%s\n' "$fallback_theme"
        return 0
    fi

    if ! theme_list="$("$ghostty_cmd" +list-themes 2>/dev/null)"; then
        printf '%s\n' "$fallback_theme"
        return 0
    fi

    for theme_name in "${theme_candidates[@]}"; do
        if echo "$theme_list" | grep -Fxq "$theme_name"; then
            printf '%s\n' "$theme_name"
            return 0
        fi
    done

    printf '%s\n' "$fallback_theme"
}

ensure_formula() {
    local formula="$1"
    local name="${2:-$formula}"

    if is_skipped "$formula"; then
        skip "$name (skipped by --skip)"
        return 0
    fi

    info "Checking $name ($formula)..."
    if brew list --formula "$formula" &>/dev/null; then
        local outdated_formulae
        outdated_formulae="$(brew outdated --quiet --formula "$formula")"
        if grep -Fxq "$formula" <<< "$outdated_formulae"; then
            brew upgrade --formula "$formula" || { warn "Failed to upgrade $name"; return 1; }
            ok "$name upgraded."
        else
            skip "$name already up to date."
        fi
    else
        brew install "$formula" || { warn "Failed to install $name"; return 1; }
        ok "$name installed."
    fi
}

ensure_cask() {
    local cask="$1"
    local name="${2:-$cask}"
    local app_name="${3:-}"
    local cask_token="${cask##*/}"

    if is_skipped "$cask" || is_skipped "$cask_token"; then
        skip "$name (skipped by --skip)"
        return 0
    fi

    info "Checking $name ($cask)..."
    if brew list --cask "$cask" &>/dev/null; then
        local outdated_casks
        outdated_casks="$(brew outdated --quiet --cask --greedy "$cask")"
        # Homebrew can report a tapped cask by its short token.
        if grep -Fxq -e "$cask" -e "$cask_token" <<< "$outdated_casks"; then
            brew upgrade --cask --greedy "$cask" || { warn "Failed to upgrade $name"; return 1; }
            ok "$name upgraded."
        else
            skip "$name already up to date."
        fi
    elif [[ -n "$app_name" ]] && app_exists "$app_name"; then
        skip "$name already installed outside Homebrew (found in ${APP_EXISTS_LOCATION})."
    else
        brew install --cask "$cask" || { warn "Failed to install $name"; return 1; }
        ok "$name installed."
    fi
}

configure_work_package_feeds() {
    if ! command -v pwsh &>/dev/null; then
        fail "PowerShell 7 is required to configure the Work-only 1ES package feeds."
        return 1
    fi
    if ! pwsh -NoProfile -NonInteractive -File "$SCRIPT_DIR/package-feed-proxy.ps1" -Configure -Scope User; then
        fail "Could not configure all 1ES package feeds. Review the per-client failures and rerun --work."
        return 1
    fi
    export COREPACK_NPM_REGISTRY="https://packagefeedproxy.microsoft.io/npm/"
}

install_agency() {
    if command -v agency &>/dev/null; then
        skip "Agency already installed."
        return 0
    fi
    info "Installing Agency with the documented Microsoft InstallTool..."
    if ! curl -sSfL https://aka.ms/InstallTool.sh | sh -s agency; then
        fail "Agency installation failed. Check corporate access/authentication and rerun --work."
        return 1
    fi
    if command -v agency &>/dev/null; then
        ok "Agency installed."
    else
        warn "Agency installer completed. Restart your terminal session to put agency on PATH before rerunning --work."
    fi
}

install_foundry_local() {
    if is_skipped foundrylocal || is_skipped microsoft/foundrylocal/foundrylocal; then
        skip "Foundry Local install/autostart (--skip foundrylocal)."
        return 0
    fi
    local major python foundry directory plist label domain generated loaded help_text
    if [[ "$(uname -m)" != arm64 ]]; then
        skip "Foundry Local requires native Apple Silicon (Intel/Rosetta unsupported)."
        return 0
    fi
    major="$(sw_vers -productVersion)"
    major="${major%%.*}"
    if [[ "$major" -lt 15 ]]; then
        skip "Foundry Local requires macOS 15+."
        return 0
    fi
    python="$(command -v python3)" || { fail "Foundry Local login supervisor requires python3 from the Xcode command line tools."; return 1; }
    if ! command -v foundry &>/dev/null; then
        brew tap microsoft/foundrylocal || { fail "Could not tap the official Foundry Local repository."; return 1; }
        brew install microsoft/foundrylocal/foundrylocal || { fail "Foundry Local installation failed."; return 1; }
    fi
    foundry="$(command -v foundry)" || { fail "Foundry Local installed but foundry is not on PATH."; return 1; }
    "$foundry" --version || { fail "Foundry Local version verification failed."; return 1; }
    help_text="$("$foundry" server start --help 2>&1)" || { fail "Upgrade Foundry Local: documented server commands are unavailable; existing servers were not stopped."; return 1; }
    if ! grep -q -- '--port' <<< "$help_text" || ! grep -q -- '--idle-timeout' <<< "$help_text"; then
        fail "Upgrade Foundry Local to support server start --port and --idle-timeout; no existing server was stopped."
        return 1
    fi
    directory="${XDG_CONFIG_HOME:-$HOME/.config}/altered-carbon/foundry-local"
    label="io.altered-carbon.foundry-local"
    plist="$HOME/Library/LaunchAgents/$label.plist"
    domain="gui/$(id -u)"
    generated="$("$python" - "$directory" "$foundry" "$python" "$plist" "$label" <<'PY'
import pathlib
import plistlib
import sys

directory, foundry, python, plist_path, label = sys.argv[1:]
root = pathlib.Path(directory)
wrapper = root / "start-foundry.py"
plist = pathlib.Path(plist_path)
owner = "altered-carbon: Foundry Local login supervisor v1"
runtime = r'''# altered-carbon: Foundry Local login supervisor v1
import datetime
import json
import socket
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

ROOT = Path(__file__).parent
OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))

def ready():
    try:
        with OPENER.open("http://127.0.0.1:39839/openai/status", timeout=2) as response:
            status = json.load(response)
        from urllib.parse import urlparse
        return bool(status.get("ModelDirPath") and status.get("PipeName") and any(
            urlparse(endpoint).hostname in ("127.0.0.1", "localhost", "::1")
            and urlparse(endpoint).port == 39839 for endpoint in status.get("Endpoints", [])))
    except Exception:
        return False

if sys.argv[1:] == ["--check"]:
    sys.exit(0 if ready() else 1)

def occupied():
    for host in ("127.0.0.1", "::1"):
        try:
            with socket.create_connection((host, 39839), timeout=1):
                return True
        except OSError:
            pass
    return False

try:
    while True:
        if not ready():
            if occupied():
                raise RuntimeError("Port 39839 is occupied but not a healthy Foundry Local endpoint. Resolve the conflict manually; nothing was stopped.")
            with (ROOT / "server-start.log").open("a") as log:
                subprocess.run([sys.argv[1], "server", "start", "--port", "39839", "--idle-timeout", "0"],
                               stdout=log, stderr=subprocess.STDOUT, timeout=45, check=True)
            for attempt in range(20):
                if ready():
                    break
                time.sleep(1)
            else:
                raise RuntimeError("Readiness timed out. An existing daemon on another port is left untouched; inspect foundry server status.")
            print(f"{datetime.datetime.now().isoformat()} Foundry Local ready at http://127.0.0.1:39839/v1 (no model downloaded).", flush=True)
        time.sleep(30)
except Exception as error:
    print(f"{datetime.datetime.now().isoformat()} ERROR: {error}", file=sys.stderr, flush=True)
    sys.exit(1)
'''
if wrapper.exists() and wrapper.read_text().splitlines()[0:1] != ["# " + owner]:
    raise SystemExit(f"Refusing to overwrite an unowned wrapper: {wrapper}")
if plist.exists() and plistlib.loads(plist.read_bytes()).get("Comment") != owner:
    raise SystemExit(f"Refusing to overwrite an unowned LaunchAgent: {plist}")
configuration = {
    "Label": label, "Comment": owner,
    "ProgramArguments": [python, str(wrapper), foundry],
    "RunAtLoad": True, "KeepAlive": True, "ThrottleInterval": 60,
    "StandardOutPath": str(root / "startup.log"),
    "StandardErrorPath": str(root / "startup-error.log"),
}
root.mkdir(parents=True, exist_ok=True)
plist.parent.mkdir(parents=True, exist_ok=True)
changed = False
for path, content in ((wrapper, runtime.encode()), (plist, plistlib.dumps(configuration))):
    if not path.exists() or path.read_bytes() != content:
        path.write_bytes(content)
        changed = True
print("changed" if changed else "current")
PY
)" || { fail "Could not create the owned Foundry Local login supervisor."; return 1; }
    loaded="$(launchctl print "$domain/$label" 2>/dev/null)" || loaded=""
    if [[ -n "$loaded" ]]; then
        if ! grep -Fq -- "$directory/start-foundry.py" <<< "$loaded"; then
            fail "LaunchAgent label $label is already used by another job; nothing was unloaded."
            return 1
        fi
        if [[ "$generated" == changed ]]; then
            launchctl bootout "$domain/$label" || { fail "Could not reload the owned Foundry supervisor."; return 1; }
            loaded=""
        fi
    fi
    launchctl enable "$domain/$label" || { fail "Could not enable Foundry Local at login."; return 1; }
    if [[ -z "$loaded" ]]; then
        launchctl bootstrap "$domain" "$plist" || { fail "Could not load Foundry LaunchAgent in this logged-in GUI session."; return 1; }
    fi
    local attempt
    for ((attempt=0; attempt<30; attempt++)); do
        if "$python" "$directory/start-foundry.py" --check; then
            loaded="$(launchctl print "$domain/$label" 2>/dev/null)"
            if grep -Eq 'pid = [0-9]+' <<< "$loaded"; then
                ok "Foundry endpoint ready: http://127.0.0.1:39839/v1; login LaunchAgent $label (not a pre-login service). Logs: $directory"
                info "MANUAL: GitHub Copilot desktop > Settings > Model providers > Add provider > Foundry Local; endpoint http://127.0.0.1:39839/v1. Explicitly choose/download a model and use its actual discovered ID. No provider, model, or credentials were configured."
                return 0
            fi
        fi
        sleep 2
    done
    fail "Foundry Local readiness timed out; inspect $directory/startup-error.log and server-start.log. No unrelated process/server was stopped."
    return 1
}

ensure_vscode_ext() {
    local editor="$1"
    local ext_id="$2"
    local ext_name="$3"

    if ! command -v "$editor" &>/dev/null; then
        return 1
    fi

    local installed
    installed=$("$editor" --list-extensions 2>/dev/null)
    if echo "$installed" | grep -qi "^${ext_id}$"; then
        skip "$ext_name already installed in $editor."
    else
        info "  Installing $ext_name in $editor..."
        "$editor" --install-extension "$ext_id" --force &>/dev/null
        ok "$ext_name installed in $editor."
    fi
}

# ── Pre-flight ────────────────────────────────────────────────────────────────

info "altered-carbon-mac: bootstrapping macOS environment (mode: $MODE)"
echo ""

# Prompt for admin password once and keep sudo credentials cached for the
# duration of the script.  Homebrew cask installs call sudo internally, so
# this prevents repeated password prompts.
info "Requesting administrator privileges (you will only be prompted once)..."
sudo -v
# Keep-alive: refresh sudo timestamp every 60 s until this script exits.
while true; do sudo -n true; sleep 60; kill -0 "$$" || exit; done 2>/dev/null &
SUDO_KEEPALIVE_PID=$!
# Ensure the keepalive loop is cleaned up on exit.
trap 'kill "$SUDO_KEEPALIVE_PID" 2>/dev/null' EXIT
ok "Administrator privileges cached."
echo ""

# ── Xcode Command Line Tools ────────────────────────────────────────────────

info "Checking Xcode Command Line Tools..."
if xcode-select -p &>/dev/null; then
    skip "Xcode Command Line Tools already installed."
else
    info "  Installing Xcode Command Line Tools..."
    xcode-select --install 2>/dev/null || true
    warn "Xcode CLT install triggered. Complete the dialog, then re-run this script."
fi
echo ""

# Ensure Homebrew is installed
if ! command -v brew &>/dev/null; then
    info "Installing Homebrew..."
    /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"

    # Add brew to PATH for this session (Apple Silicon vs Intel)
    if [[ -f /opt/homebrew/bin/brew ]]; then
        eval "$(/opt/homebrew/bin/brew shellenv)"
    elif [[ -f /usr/local/bin/brew ]]; then
        eval "$(/usr/local/bin/brew shellenv)"
    fi
    ok "Homebrew installed."
else
    skip "Homebrew already installed."
fi

export HOMEBREW_CASK_OPTS="--no-quarantine"
export HOMEBREW_NO_AUTO_UPDATE=1

info "Updating Homebrew..."
brew update --quiet
ok "Homebrew updated."

# ── Homebrew Formulae ─────────────────────────────────────────────────────────

info "Installing Homebrew formulae..."
echo ""

ensure_formula git "git"
ensure_formula git-lfs "git LFS"
ensure_formula gh "GitHub CLI"
ensure_formula node "Node.js"
ensure_formula dotnet "dotnet SDK"
ensure_formula powershell "PowerShell"
ensure_formula openjdk@17 "OpenJDK 17"
ensure_formula oh-my-posh "oh-my-posh"
ensure_formula mas "Mac App Store CLI"
ensure_formula azure-cli "Azure CLI"
ensure_formula podman "Podman"
install_foundry_local || exit 1
skip "CUDA Toolkit: modern macOS is unsupported by NVIDIA; no CUDA toolkit or driver will be installed."

# git-lfs setup (idempotent)
if command -v git-lfs &>/dev/null; then
    git lfs install --skip-repo &>/dev/null
fi

echo ""

# ── Homebrew Casks (Core) ────────────────────────────────────────────────────

info "Installing core casks..."
echo ""

ensure_cask visual-studio-code "Visual Studio Code" "Visual Studio Code"
ensure_cask visual-studio-code@insiders "Visual Studio Code Insiders" "Visual Studio Code - Insiders"
ensure_cask github "GitHub Desktop" "GitHub Desktop"
ensure_cask github-copilot-app "GitHub Copilot App" "GitHub Copilot"
ensure_cask bradygaster/squad/squad "Squad CLI"
ensure_cask podman-desktop "Podman Desktop" "Podman Desktop"
ensure_cask microsoft-edge "Microsoft Edge" "Microsoft Edge"
ensure_cask microsoft-teams "Microsoft Teams" "Microsoft Teams"
ensure_cask microsoft-outlook "Microsoft Outlook" "Microsoft Outlook"
ensure_cask microsoft-excel "Microsoft Excel" "Microsoft Excel"
ensure_cask microsoft-word "Microsoft Word" "Microsoft Word"
ensure_cask microsoft-powerpoint "Microsoft PowerPoint" "Microsoft PowerPoint"
ensure_cask microsoft-onenote "Microsoft OneNote" "Microsoft OneNote"
ensure_cask windows-app "Windows App" "Windows App"
ensure_cask logitune "Logi Tune" "Logi Tune"
ensure_cask github-copilot-for-xcode "GitHub Copilot for Xcode" "GitHub Copilot for Xcode"
ensure_cask spotify "Spotify" "Spotify"
ensure_cask rectangle "Rectangle" "Rectangle"
ensure_cask ghostty "Ghostty" "Ghostty"

echo ""

# ── Personal Casks ───────────────────────────────────────────────────────────

# Personal casks are always installed — both personal and work modes include them.
info "Installing personal casks..."
echo ""

ensure_cask steam "Steam" "Steam"
ensure_cask discord "Discord" "Discord"
ensure_cask signal "Signal" "Signal"
ensure_cask brave-browser "Brave Browser" "Brave Browser"
ensure_cask lm-studio "LM Studio" "LM Studio"
ensure_cask moonlight "Moonlight" "Moonlight"
ensure_cask comfy "ComfyUI" "ComfyUI"
ensure_cask bitwarden "Bitwarden" "Bitwarden"
ensure_cask canva "Canva" "Canva"
ensure_cask parallels "Parallels Desktop" "Parallels Desktop"
ensure_cask android-studio "Android Studio" "Android Studio"
ensure_cask wifiman "WiFiman Desktop" "WiFiman Desktop"

# Ruby toolchain
ensure_formula chruby "chruby"
ensure_formula ruby-install "ruby-install"

echo ""

# ── Work-Only Packages ───────────────────────────────────────────────────────

if [[ "$MODE" == "work" ]]; then
    info "Installing work-only packages..."
    echo ""
    configure_work_package_feeds || exit 1
    install_agency || exit 1
    echo ""
fi

# ── Extra Packages ───────────────────────────────────────────────────────────

if [[ ${#EXTRA_PACKAGES[@]} -gt 0 ]]; then
    info "Installing extra packages..."
    for pkg in "${EXTRA_PACKAGES[@]}"; do
        ensure_cask "$pkg" "$pkg"
    done
    echo ""
fi

# ── Nerd Font ────────────────────────────────────────────────────────────────

info "Installing Nerd Font '$NERD_FONT'..."
if command -v oh-my-posh &>/dev/null; then
    local_font_dir="$HOME/Library/Fonts"
    system_font_dir="/Library/Fonts"

    if find "$local_font_dir" "$system_font_dir" -iname "*${NERD_FONT}*NerdFont*" -print -quit 2>/dev/null | grep -q .; then
        skip "$NERD_FONT Nerd Font already installed."
    else
        oh-my-posh font install "$NERD_FONT" && ok "$NERD_FONT Nerd Font installed." || warn "Failed to install $NERD_FONT Nerd Font."
    fi
else
    warn "oh-my-posh not found. Nerd Font installation skipped."
fi
echo ""

# ── VS Code Extensions ──────────────────────────────────────────────────────

VSCODE_EXTENSIONS=(
    "ms-azuretools.vscode-azureresourcegroups|Azure Resources"
    "ms-azuretools.vscode-bicep|Bicep"
    "github.copilot-chat|GitHub Copilot Chat"
    "ms-azuretools.vscode-azure-github-copilot|GitHub Copilot for Azure"
    "ms-windows-ai-studio.windows-ai-studio|AI Toolkit for VS Code"
    "ms-security.ms-sentinel|Microsoft Sentinel"
)

for editor in code code-insiders; do
    if ! command -v "$editor" &>/dev/null; then
        info "Skipping $editor extensions ($editor not found on PATH)."
        continue
    fi

    info "Installing VS Code extensions ($editor)..."
    for entry in "${VSCODE_EXTENSIONS[@]}"; do
        ext_id="${entry%%|*}"
        ext_name="${entry##*|}"
        ensure_vscode_ext "$editor" "$ext_id" "$ext_name"
    done
    echo ""
done

# ── PowerShell Modules ───────────────────────────────────────────────────────

test_artifacts_credential_provider() {
    local provider="$1"
    [[ -f "$provider/CredentialProvider.Microsoft.dll" ]] || return 1
    command -v dotnet &>/dev/null || return 1
    dotnet "$provider/CredentialProvider.Microsoft.dll" -h &>/dev/null
}

install_artifacts_credential_provider() (
    local plugin_root="$HOME/.nuget/plugins/netcore"
    local destination="$plugin_root/CredentialProvider.Microsoft"
    local rid sha256 stage provider file digest
    if test_artifacts_credential_provider "$destination"; then
        return 0
    fi
    if [[ -e "$destination" || -L "$destination" ]]; then
        fail "The existing Azure Artifacts Credential Provider is unusable. Its files were preserved."
        return 1
    fi
    if ! command -v dotnet &>/dev/null; then
        fail "PSResourceGet requires an existing dotnet host to invoke its credential provider on macOS."
        return 1
    fi
    case "$(uname -m)" in
        x86_64)
            rid="osx-x64"
            sha256="969fc37eb8499b7488adffd791db1ed1e4d196c5b4291f066a5e262018f70bfd"
            ;;
        arm64)
            rid="osx-arm64"
            sha256="88c9e168dbe67d1683967e4d1fd79064038dcbdbc577f61805debc7ab0df3b5e"
            ;;
        *) fail "No supported self-contained Azure Artifacts Credential Provider exists for this macOS architecture."; return 1 ;;
    esac
    stage="$plugin_root/.altered-carbon-credprovider-$(uuidgen)" || return 1
    mkdir -p "$plugin_root" && mkdir "$stage" || return 1
    trap 'rm -rf "$stage"' EXIT
    mkdir "$stage/extracted" || return 1
    curl -fsSL "https://github.com/microsoft/artifacts-credprovider/releases/download/v2.0.6/Microsoft.$rid.NuGet.CredentialProvider.zip" -o "$stage/provider.zip" || return 1
    digest="$(shasum -a 256 "$stage/provider.zip")" || return 1
    [[ "${digest%% *}" == "$sha256" ]] || {
        fail "Azure Artifacts Credential Provider archive checksum verification failed."
        return 1
    }
    unzip -q "$stage/provider.zip" -d "$stage/extracted" || return 1
    provider="$stage/extracted/plugins/netcore/CredentialProvider.Microsoft"
    for file in CredentialProvider.Microsoft CredentialProvider.Microsoft.dll \
        CredentialProvider.Microsoft.deps.json CredentialProvider.Microsoft.runtimeconfig.json libhostfxr.dylib libcoreclr.dylib; do
        if [[ ! -f "$provider/$file" ]]; then
            fail "The Azure Artifacts Credential Provider archive is incomplete."
            return 1
        fi
    done
    chmod +x "$provider/CredentialProvider.Microsoft" || return 1
    if ! "$provider/CredentialProvider.Microsoft" -h &>/dev/null || ! test_artifacts_credential_provider "$provider"; then
        fail "The staged Azure Artifacts Credential Provider could not run through its apphost and dotnet."
        return 1
    fi
    # Refuse an existing destination, including a concurrent or partial install.
    [[ ! -e "$destination" && ! -L "$destination" ]] || return 1
    mv -n "$provider" "$plugin_root/" || return 1
    [[ ! -e "$provider" ]] && test_artifacts_credential_provider "$destination" || {
        fail "The installed Azure Artifacts Credential Provider is not discoverable or usable."
        return 1
    }
)

initialize_ps_repository() {
    ALTERED_CARBON_MODULE_MODE="$MODE" pwsh -NoProfile -NonInteractive -Command '
$ErrorActionPreference = "Stop"
if ($env:ALTERED_CARBON_MODULE_MODE -ne "work") {
    "PSGallery"
} else {
    $repositoryName = "azure-powershell"
    $sourceLocation = "https://packagefeedproxy.microsoft.io/powershell/v2"
    $resourceLocation = "https://packagefeedproxy.microsoft.io/powershell/v3/index.json"
    # Documented generic NuGet script discovery uses the same v2 feed with a
    # trailing-slash distinction, not an invented /items/psscript route.
    # https://learn.microsoft.com/powershell/gallery/how-to/working-with-local-psrepositories
    $scriptLocation = "$sourceLocation/"
    $hasPowerShellGet = [bool](Get-Command Get-PSRepository -ErrorAction SilentlyContinue)
    if ($hasPowerShellGet) {
        $allRepositories = @(Get-PSRepository -ErrorAction Stop -WarningAction SilentlyContinue)
        $repositories = @($allRepositories | Where-Object Name -EQ $repositoryName)
        if ($repositories.Count -gt 1 -or ($repositories.Count -eq 1 -and
            (([string]$repositories[0].SourceLocation).TrimEnd("/") -ne $sourceLocation -or
            ($repositories[0].ScriptSourceLocation -and
             ([string]$repositories[0].ScriptSourceLocation).TrimEnd("/") -ne $sourceLocation)))) {
            throw "The existing azure-powershell PowerShellGet registration has a different source. No settings were overwritten."
        }
    }
    $hasResourceGet = [bool](Get-Command Get-PSResourceRepository -ErrorAction SilentlyContinue)
    if ($hasResourceGet) {
        $allResourceRepositories = @(Get-PSResourceRepository -ErrorAction Stop -WarningAction SilentlyContinue)
        $resourceRepositories = @($allResourceRepositories | Where-Object Name -EQ $repositoryName)
        if ($resourceRepositories.Count -gt 1 -or ($resourceRepositories.Count -eq 1 -and
            ([string]$resourceRepositories[0].Uri).TrimEnd("/") -ne $resourceLocation)) {
            throw "The existing azure-powershell PSResourceGet registration has a different source. No settings were overwritten."
        }
        if ($resourceRepositories.Count -eq 1 -and [string]$resourceRepositories[0].CredentialProvider -notin @("", "None", "0", "AzArtifacts", "1")) {
            throw "The existing azure-powershell credential provider is unsupported. Its settings were preserved."
        }
    }
    if ($hasPowerShellGet) {
        if ($repositories.Count -eq 0) {
            Register-PSRepository -Name $repositoryName -SourceLocation $sourceLocation -ScriptSourceLocation $scriptLocation -ErrorAction Stop | Out-Null
        } elseif ([string]$repositories[0].ScriptSourceLocation -ne $scriptLocation) {
            Set-PSRepository -Name $repositoryName -ScriptSourceLocation $scriptLocation -ErrorAction Stop | Out-Null
        }
        # PSGallery is reserved; remove only its public registration with supported cmdlets.
        foreach ($gallery in @($allRepositories | Where-Object Name -EQ "PSGallery")) {
            if (@($gallery.SourceLocation, $gallery.ScriptSourceLocation | Where-Object {
                $_ -and ([uri]$_).DnsSafeHost -in @("powershellgallery.com", "www.powershellgallery.com")
            }).Count -gt 0) {
                Unregister-PSRepository -Name PSGallery -ErrorAction Stop
            }
        }
    } else {
        [Console]::Error.WriteLine("PowerShellGet is unavailable; its repository registration is unsupported in this shell.")
    }
    if ($hasResourceGet) {
        if ($resourceRepositories.Count -eq 0) {
            $registration = @{ Name = $repositoryName; Uri = $resourceLocation; Priority = 0 }
            # Resolve the dynamic parameter for this target without installing the provider.
            if ((Get-Command Register-PSResourceRepository -ArgumentList @($repositoryName, $resourceLocation) -ErrorAction Stop).Parameters.ContainsKey("CredentialProvider")) {
                $registration.CredentialProvider = "AzArtifacts"
            } else {
                [Console]::Error.WriteLine("This PSResourceGet version lacks CredentialProvider support; configure authentication with its supported credential options if needed.")
            }
            Register-PSResourceRepository @registration -ErrorAction Stop | Out-Null
        } else {
            $updates = @{}
            if ($resourceRepositories[0].Priority -ne 0) { $updates.Priority = 0 }
            if ([string]$resourceRepositories[0].CredentialProvider -notin @("AzArtifacts", "1") -and
                -not $resourceRepositories[0].CredentialInfo) {
                if ((Get-Command Set-PSResourceRepository -ArgumentList @($repositoryName) -ErrorAction Stop).Parameters.ContainsKey("CredentialProvider")) {
                    $updates.CredentialProvider = "AzArtifacts"
                } else {
                    [Console]::Error.WriteLine("This PSResourceGet version lacks CredentialProvider support; existing credentials were preserved.")
                }
            }
            if ($updates.Count -gt 0) {
                Set-PSResourceRepository -Name $repositoryName @updates -ErrorAction Stop | Out-Null
            }
        }
        foreach ($gallery in @($allResourceRepositories | Where-Object Name -EQ "PSGallery")) {
            if (([uri]$gallery.Uri).DnsSafeHost -in @("powershellgallery.com", "www.powershellgallery.com")) {
                Unregister-PSResourceRepository -Name PSGallery -ErrorAction Stop
            }
        }
    } else {
        [Console]::Error.WriteLine("PSResourceGet is unavailable; its repository registration is unsupported in this shell.")
    }
    $repositoryName
}'
}

# Only modules known to work on macOS are included.
PS_MODULES=(
    "Microsoft.Graph|Microsoft Graph"
    "Az|Azure PowerShell"
    "ExchangeOnlineManagement|Exchange Online Management"
    "MicrosoftTeams|Microsoft Teams"
    "PnP.PowerShell|PnP PowerShell (SharePoint / M365)"
    "MicrosoftPowerBIMgmt|Power BI Management"
)

if command -v pwsh &>/dev/null; then
    if [[ "$MODE" == "work" ]]; then
        install_artifacts_credential_provider || {
            fail "Azure Artifacts Credential Provider setup failed. No module discovery or installation was attempted."
            exit 1
        }
    fi
    ps_repository="$(initialize_ps_repository)" || {
        fail "PowerShell module repository selection failed. No module discovery or installation was attempted."
        exit 1
    }
    info "Installing or updating PowerShell modules..."
    for entry in "${PS_MODULES[@]}"; do
        mod_name="${entry%%|*}"
        mod_desc="${entry##*|}"
        info "  Checking $mod_desc ($mod_name)..."
        module_result="$(ALTERED_CARBON_MODULE_REPOSITORY="$ps_repository" pwsh -NoProfile -Command "\
\$ErrorActionPreference = 'Stop'
\$repository = \$env:ALTERED_CARBON_MODULE_REPOSITORY
\$installed = Get-Module -ListAvailable -Name '$mod_name' | Sort-Object Version -Descending | Select-Object -First 1
\$latest = Find-Module -Name '$mod_name' -Repository \$repository
if (\$installed -and \$installed.Version -ge \$latest.Version) {
    'current'
} else {
    Install-Module -Name '$mod_name' -Scope CurrentUser -Repository \$repository -Force -AllowClobber -AcceptLicense
    'updated'
}")" || {
            warn "Failed to install or update $mod_name."
            continue
        }

        if [[ "$module_result" == *"updated"* ]]; then
            ok "$mod_name installed or updated."
        else
            skip "$mod_name already up to date."
        fi
    done
    echo ""
else
    warn "PowerShell (pwsh) not found. Module installation skipped."
fi

# ── oh-my-posh Configuration ────────────────────────────────────────────────

MANAGED_DIR="$HOME/.config/altered-carbon"
OMP_ZSH_FILE="$MANAGED_DIR/omp.zsh"
OMP_PWSH_FILE="$MANAGED_DIR/omp-profile.ps1"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
THEME_DIR="$HOME/.config/oh-my-posh/themes"

mkdir -p "$MANAGED_DIR" "$THEME_DIR"

# Copy theme from repo if available, otherwise download it
REPO_THEME="$SCRIPT_DIR/${OMP_THEME}.omp.json"
DEST_THEME="$THEME_DIR/${OMP_THEME}.omp.json"

if [[ -f "$REPO_THEME" ]]; then
    cp "$REPO_THEME" "$DEST_THEME"
    ok "Copied $OMP_THEME theme from repo to $DEST_THEME"
elif [[ -f "$DEST_THEME" ]]; then
    skip "$OMP_THEME theme already exists at $DEST_THEME"
else
    info "Downloading $OMP_THEME theme..."
    curl -fsSL "https://raw.githubusercontent.com/JanDeDobbeleer/oh-my-posh/main/themes/${OMP_THEME}.omp.json" -o "$DEST_THEME" \
        && ok "$OMP_THEME theme downloaded." \
        || warn "Failed to download $OMP_THEME theme. oh-my-posh will use its default."
fi

# Write managed zsh config (sourced by ~/.zshrc)
info "Configuring oh-my-posh for zsh..."
cat > "$OMP_ZSH_FILE" <<'ZSHEOF'
# ── oh-my-posh (managed by altered-carbon) ───────────────────────────────────
if command -v oh-my-posh &>/dev/null; then
    _omp_theme="__THEME_DIR__/__OMP_THEME__.omp.json"
    if [[ -f "$_omp_theme" ]]; then
        eval "$(oh-my-posh init zsh --config "$_omp_theme")"
    else
        eval "$(oh-my-posh init zsh)"
    fi
    unset _omp_theme
fi
# ── end oh-my-posh ───────────────────────────────────────────────────────────
ZSHEOF
# Replace placeholders
sed -i '' "s|__THEME_DIR__|$THEME_DIR|g" "$OMP_ZSH_FILE"
sed -i '' "s|__OMP_THEME__|$OMP_THEME|g" "$OMP_ZSH_FILE"
ok "oh-my-posh zsh config written to $OMP_ZSH_FILE"

# Add source line to ~/.zshrc if not already present
ZSHRC="$HOME/.zshrc"
SOURCE_LINE="# altered-carbon: oh-my-posh"
if [[ -f "$ZSHRC" ]] && grep -qF "$SOURCE_LINE" "$ZSHRC"; then
    skip "oh-my-posh source line already in ~/.zshrc"
else
    {
        echo ""
        echo "$SOURCE_LINE"
        echo "[ -f \"$OMP_ZSH_FILE\" ] && source \"$OMP_ZSH_FILE\""
    } >> "$ZSHRC"
    ok "Added oh-my-posh source line to ~/.zshrc"
fi

# Write managed PowerShell profile config
if command -v pwsh &>/dev/null; then
    info "Configuring oh-my-posh for PowerShell..."
    cat > "$OMP_PWSH_FILE" <<PSEOF
# ── oh-my-posh (managed by altered-carbon) ───────────────────────────────────
if (Get-Command oh-my-posh -ErrorAction SilentlyContinue) {
    \$_ompConfig = '$DEST_THEME'
    if (Test-Path \$_ompConfig) {
        oh-my-posh init pwsh --config \$_ompConfig | Invoke-Expression
    } else {
        oh-my-posh init pwsh | Invoke-Expression
    }
}
# ── end oh-my-posh ───────────────────────────────────────────────────────────
PSEOF
    ok "oh-my-posh PowerShell config written to $OMP_PWSH_FILE"

    # Add source line to PowerShell profile if not already present
    PS_PROFILE=$(pwsh -NoProfile -Command 'Write-Output $PROFILE' 2>/dev/null)
    if [[ -n "$PS_PROFILE" ]]; then
        PS_PROFILE_DIR=$(dirname "$PS_PROFILE")
        mkdir -p "$PS_PROFILE_DIR"

        if [[ -f "$PS_PROFILE" ]] && grep -qF "altered-carbon" "$PS_PROFILE"; then
            skip "oh-my-posh source line already in PowerShell profile."
        else
            {
                echo ""
                echo "# altered-carbon: oh-my-posh"
                echo ". '$OMP_PWSH_FILE'"
            } >> "$PS_PROFILE"
            ok "Added oh-my-posh source line to $PS_PROFILE"
        fi
    fi
fi
echo ""

# ── Finder Configuration ────────────────────────────────────────────────────

info "Configuring Finder..."

# Show all file extensions
defaults write NSGlobalDomain AppleShowAllExtensions -bool true

# Show hidden files
defaults write com.apple.finder AppleShowAllFiles -bool true

# Show path bar at bottom of Finder
defaults write com.apple.finder ShowPathbar -bool true

# Show status bar
defaults write com.apple.finder ShowStatusBar -bool true

# Use list view by default
defaults write com.apple.finder FXPreferredViewStyle -string "Nlsv"

# Keep folders on top when sorting by name
defaults write com.apple.finder _FXSortFoldersFirst -bool true

# Restart Finder to apply
killall Finder 2>/dev/null || true
ok "Finder configured (extensions, hidden files, path bar, status bar)."
echo ""

# ── Terminal.app Font Configuration ─────────────────────────────────────────

info "Configuring Terminal.app font..."

TERMINAL_FONT_PS_NAME=""
TERMINAL_FONT_SIZE=14

if TERMINAL_FONT_PS_NAME="$(resolve_terminal_font_ps_name "$NERD_FONT")"; then
    ok "Resolved Terminal.app font PostScript name: $TERMINAL_FONT_PS_NAME"
else
    TERMINAL_FONT_PS_NAME=""
fi

if [[ -z "$TERMINAL_FONT_PS_NAME" ]]; then
    skip "Terminal.app font configuration skipped."
elif ! command -v python3 &>/dev/null; then
    warn "python3 not found. Terminal.app font configuration skipped."
elif terminal_font_result=$(python3 - "$TERMINAL_FONT_PS_NAME" "$TERMINAL_FONT_SIZE" <<'PY'
import plistlib
import subprocess
import sys
from plistlib import UID

font_name = sys.argv[1]
font_size = int(sys.argv[2])

try:
    raw = subprocess.check_output(
        ["defaults", "export", "com.apple.Terminal", "-"],
        stderr=subprocess.DEVNULL,
    )
except subprocess.CalledProcessError:
    print("missing-domain")
    sys.exit(0)

data = plistlib.loads(raw)
default_name = data.get("Default Window Settings")
window_settings = data.get("Window Settings", {})

if not default_name:
    print("missing-default")
    sys.exit(0)

profile = window_settings.get(default_name)
if not isinstance(profile, dict):
    print(f"missing-profile|{default_name}")
    sys.exit(0)

current_name = ""
current_size = None
font_blob = profile.get("Font")

if isinstance(font_blob, (bytes, bytearray)):
    try:
        font_archive = plistlib.loads(font_blob)
        objects = font_archive.get("$objects", [])
        root_uid = font_archive.get("$top", {}).get("root")
        if isinstance(root_uid, UID):
            font_object = objects[root_uid.data]
            name_uid = font_object.get("NSName")
            if isinstance(name_uid, UID):
                current_name = objects[name_uid.data]
            current_size = int(round(float(font_object.get("NSSize", 0))))
    except Exception:
        pass

if current_name == font_name and current_size == font_size:
    print(f"unchanged|{default_name}")
    sys.exit(0)

font_archive = {
    "$version": 100000,
    "$archiver": "NSKeyedArchiver",
    "$top": {"root": UID(1)},
    "$objects": [
        "$null",
        {
            "NSSize": float(font_size),
            "NSfFlags": 16,
            "NSName": UID(2),
            "$class": UID(3),
        },
        font_name,
        {"$classname": "NSFont", "$classes": ["NSFont", "NSObject"]},
    ],
}
profile["Font"] = plistlib.dumps(font_archive, fmt=plistlib.FMT_BINARY)
updated = plistlib.dumps(data, fmt=plistlib.FMT_XML, sort_keys=False)
subprocess.run(
    ["defaults", "import", "com.apple.Terminal", "-"],
    input=updated,
    check=True,
)
print(f"updated|{default_name}")
PY
); then
    terminal_font_status="${terminal_font_result%%|*}"
    terminal_font_profile="${terminal_font_result#*|}"

    case "$terminal_font_status" in
        unchanged)
            skip "Terminal.app profile '$terminal_font_profile' already uses $TERMINAL_FONT_PS_NAME at ${TERMINAL_FONT_SIZE}pt."
            ;;
        updated)
            ok "Terminal.app profile '$terminal_font_profile' set to $TERMINAL_FONT_PS_NAME at ${TERMINAL_FONT_SIZE}pt."
            ;;
        missing-domain)
            warn "Terminal.app preferences not found. Launch Terminal.app once, then re-run to set the Nerd Font."
            ;;
        missing-default)
            warn "Terminal.app default profile could not be determined."
            ;;
        missing-profile)
            warn "Terminal.app profile '$terminal_font_profile' was not found."
            ;;
        *)
            warn "Failed to configure Terminal.app font."
            ;;
    esac
else
    warn "Failed to configure Terminal.app font."
fi

echo ""

# ── Ghostty Configuration ───────────────────────────────────────────────────

info "Configuring Ghostty..."

FONT_FACE_MONO="${NERD_FONT} Nerd Font Mono"
GHOSTTY_CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/ghostty"
GHOSTTY_CONFIG_FILE="$GHOSTTY_CONFIG_DIR/config"
GHOSTTY_FONT_SIZE=14
GHOSTTY_THEME="$(resolve_ghostty_theme)"

mkdir -p "$GHOSTTY_CONFIG_DIR"

if ! command -v python3 &>/dev/null; then
    warn "python3 not found. Ghostty configuration skipped."
elif ghostty_config_result=$(python3 - "$GHOSTTY_CONFIG_FILE" "$FONT_FACE_MONO" "$GHOSTTY_FONT_SIZE" "$GHOSTTY_THEME" <<'PY'
import sys
from pathlib import Path

path = Path(sys.argv[1]).expanduser()
font = sys.argv[2]
size = sys.argv[3]
theme = sys.argv[4]
managed_start = "# altered-carbon: ghostty managed settings"
managed_end = "# /altered-carbon: ghostty managed settings"
desired = {
    "font-family": font,
    "font-size": size,
    "theme": theme,
}

def current_values(text):
    values = {}
    for raw_line in text.splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = [part.strip() for part in line.split("=", 1)]
        if key in desired:
            values[key] = value.strip().strip('"')
    return values


def extract_key(raw_line):
    line = raw_line.strip()
    if not line or line.startswith("#") or "=" not in line:
        return None
    return line.split("=", 1)[0].strip()


text = path.read_text() if path.exists() else ""
values = current_values(text)

if managed_start not in text and all(values.get(key) == value for key, value in desired.items()):
    print("unchanged")
    sys.exit(0)

clean_text = text
if managed_start in clean_text and managed_end in clean_text:
    before, remainder = clean_text.split(managed_start, 1)
    _, after = remainder.split(managed_end, 1)
    clean_text = before.rstrip("\n")
    after = after.lstrip("\n")
    if clean_text and after:
        clean_text = f"{clean_text}\n\n{after}"
    elif after:
        clean_text = after

block_lines = [
    managed_start,
    f'font-family = "{font}"',
    f"font-size = {size}",
    f'theme = "{theme}"',
    managed_end,
]
block = "\n".join(block_lines)
managed_keys = {
    key
    for line in block_lines
    if (key := extract_key(line))
}

new_text = clean_text.rstrip("\n")
if new_text:
    new_text = f"{new_text}\n\n{block}\n"
else:
    new_text = f"{block}\n"

filtered_lines = []
in_managed_block = False
for raw_line in new_text.splitlines():
    stripped = raw_line.strip()
    if stripped == managed_start:
        in_managed_block = True
        filtered_lines.append(raw_line)
        continue
    if stripped == managed_end:
        in_managed_block = False
        filtered_lines.append(raw_line)
        continue

    key = extract_key(raw_line)
    if not in_managed_block and key in managed_keys:
        continue

    filtered_lines.append(raw_line)

new_text = "\n".join(filtered_lines)
if new_text:
    new_text = f"{new_text}\n"

if new_text == text:
    print("unchanged")
else:
    path.write_text(new_text)
    print("updated")
PY
); then
    case "$ghostty_config_result" in
        unchanged)
            skip "Ghostty config already sets $FONT_FACE_MONO at ${GHOSTTY_FONT_SIZE}pt with theme '$GHOSTTY_THEME'."
            ;;
        updated)
            ok "Ghostty config set to $FONT_FACE_MONO at ${GHOSTTY_FONT_SIZE}pt with theme '$GHOSTTY_THEME'."
            ;;
        *)
            warn "Failed to configure Ghostty."
            ;;
    esac
else
    warn "Failed to configure Ghostty."
fi

skip "macOS default terminal remains unchanged. Set Ghostty manually if desired."

echo ""

# ── VS Code Font Configuration ──────────────────────────────────────────────

info "Configuring VS Code editor font..."

# VS Code uses the family name, not the PostScript name used by Terminal.app.

for settings_dir in \
    "$HOME/Library/Application Support/Code/User" \
    "$HOME/Library/Application Support/Code - Insiders/User"; do

    label="VS Code"
    [[ "$settings_dir" == *"Insiders"* ]] && label="VS Code Insiders"
    settings_file="$settings_dir/settings.json"

    if [[ ! -d "$settings_dir" ]]; then
        skip "$label settings directory not found."
        continue
    fi

    if [[ ! -f "$settings_file" ]]; then
        mkdir -p "$settings_dir"
        echo '{}' > "$settings_file"
    fi

    # Use python to safely update JSON (available on macOS by default)
    python3 -c "
import json, sys
path = sys.argv[1]
font = sys.argv[2]
with open(path, 'r') as f:
    data = json.load(f)
data['editor.fontFamily'] = f\"'{font}', Menlo, Monaco, 'Courier New', monospace\"
with open(path, 'w') as f:
    json.dump(data, f, indent=4)
" "$settings_file" "$FONT_FACE_MONO" \
        && ok "$label font set to $FONT_FACE_MONO." \
        || warn "Failed to configure $label font."
done
echo ""

# ── Verification Summary ────────────────────────────────────────────────────

info "Post-install verification summary..."
echo ""

verify() {
    local label="$1"
    local cmd="$2"
    shift 2
    local version_args=("$@")
    [[ ${#version_args[@]} -eq 0 ]] && version_args=("--version")

    if command -v "$cmd" &>/dev/null; then
        local ver
        ver=$("$cmd" "${version_args[@]}" 2>/dev/null | head -1)
        printf "${GREEN}  [OK]${NC} %-30s %s\n" "$label" "$ver"
    else
        printf "${YELLOW}  [MISSING]${NC} %-30s\n" "$label"
    fi
}

verify "git" git
verify "git LFS" git-lfs
verify "GitHub CLI" gh
verify "Squad CLI" squad
verify "Node.js" node
verify "npm" npm
verify "dotnet" dotnet
verify "PowerShell" pwsh
verify "Java" java "-version"
verify "oh-my-posh" oh-my-posh
verify "Podman CLI" podman
verify "Azure CLI" az "--version"
verify "Ruby" ruby "--version"

for desktop_app in "GitHub Copilot" "Podman Desktop"; do
    if app_exists "$desktop_app"; then
        printf "${GREEN}  [OK]${NC} %-30s %s\n" "$desktop_app (desktop)" "Installed (${APP_EXISTS_LOCATION})"
    else
        printf "${YELLOW}  [MISSING]${NC} %-30s\n" "$desktop_app (desktop)"
    fi
done

if app_exists "Ghostty"; then
    printf "${GREEN}  [OK]${NC} %-30s %s\n" "Ghostty" "Installed (${APP_EXISTS_LOCATION})"
else
    printf "${YELLOW}  [MISSING]${NC} %-30s\n" "Ghostty"
fi

# VS Code extensions
for editor in code code-insiders; do
    if command -v "$editor" &>/dev/null; then
        label="VS Code"
        [[ "$editor" == "code-insiders" ]] && label="VS Code Insiders"
        printf "${GREEN}  [OK]${NC} %-30s %s\n" "$label" "CLI available"

        installed=$("$editor" --list-extensions 2>/dev/null)
        for ext_entry in "${VSCODE_EXTENSIONS[@]}"; do
            ext_id="${ext_entry%%|*}"
            ext_name="${ext_entry##*|}"
            if echo "$installed" | grep -qi "^${ext_id}$"; then
                printf "${GREEN}  [OK]${NC}   %-28s %s\n" "$ext_name" "$ext_id"
            else
                printf "${YELLOW}  [MISSING]${NC}   %-28s %s\n" "$ext_name" "$ext_id"
            fi
        done
    fi
done

echo ""
printf "${GREEN}Setup complete.${NC}\n"
