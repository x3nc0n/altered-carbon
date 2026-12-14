#!/usr/bin/env bash
set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$TESTS_DIR/.." && pwd)"
SOURCE_SCRIPT="$REPO_ROOT/altered-carbon-mac.sh"
PYTHON="$(command -v "${PYTHON:-python3}")"
export PYTHONUTF8=1
TEST_SANDBOX_ROOT="$TESTS_DIR/.sandbox/altered-carbon-mac-tests.$$"
APP_SYSTEM_DIR="$TEST_SANDBOX_ROOT/system-applications"
APP_USER_DIR="$TEST_SANDBOX_ROOT/home/Applications"

SKIP_PACKAGES=()
APP_EXISTS_LOCATION=""
BREW_LIST_CASK_STATUS=1
BREW_OUTDATED_CASK_OUTPUT=""
BREW_INSTALL_STATUS=0
BREW_CALLS=()
EVENTS=()
CURRENT_TEST=""

cleanup() {
    rm -rf "$TEST_SANDBOX_ROOT"
}
trap cleanup EXIT

info() { EVENTS+=("info:$*"); }
skip() { EVENTS+=("skip:$*"); }
ok() { EVENTS+=("ok:$*"); }
warn() { EVENTS+=("warn:$*"); }
fail() { EVENTS+=("fail:$*"); }

brew() {
    BREW_CALLS+=("$*")

    if [[ "$1" == "list" && ( "${2:-}" == "--cask" || "${2:-}" == "--formula" ) ]]; then
        return "$BREW_LIST_CASK_STATUS"
    fi

    if [[ "$1" == "outdated" && "${2:-}" == "--quiet" && ( "${3:-}" == "--cask" || "${3:-}" == "--formula" ) ]]; then
        printf '%s' "$BREW_OUTDATED_CASK_OUTPUT"
        return 0
    fi

    if [[ "$1" == "install" || "$1" == "upgrade" ]]; then
        return "$BREW_INSTALL_STATUS"
    fi

    printf 'Unexpected brew invocation in %s: %s\n' "$CURRENT_TEST" "$*" >&2
    return 99
}

load_mac_helpers() {
    local helper_source

    helper_source="$("$PYTHON" - "$SOURCE_SCRIPT" <<'PY'
import sys
from pathlib import Path

text = Path(sys.argv[1]).read_text(encoding="utf-8")
start = text.index("is_skipped() {")
end = text.index("ensure_vscode_ext() {")
snippet = text[start:end]
snippet = snippet.replace('local system_app="/Applications/${app_name}.app"', 'local system_app="${APP_SYSTEM_DIR}/${app_name}.app"')
snippet = snippet.replace('local user_app="$HOME/Applications/${app_name}.app"', 'local user_app="${APP_USER_DIR}/${app_name}.app"')
print(snippet, end="")
PY
)"

    eval "$helper_source"
}

fail_test() {
    printf 'not ok - %s: %s\n' "$CURRENT_TEST" "$*" >&2
    exit 1
}

assert_eq() {
    local expected="$1"
    local actual="$2"
    local message="$3"

    [[ "$actual" == "$expected" ]] || fail_test "$message (expected: $expected, actual: $actual)"
}

assert_status() {
    local expected="$1"
    local actual="$2"
    local message="$3"

    [[ "$actual" -eq "$expected" ]] || fail_test "$message (expected: $expected, actual: $actual)"
}

assert_array_empty() {
    local array_name="$1"
    local message="$2"
    local count

    eval "count=\${#$array_name[@]}"
    [[ "$count" -eq 0 ]] || fail_test "$message (actual count: $count)"
}

assert_array_contains() {
    local expected="$1"
    local array_name="$2"
    local message="$3"
    local item

    eval "for item in \"\${$array_name[@]}\"; do
        if [[ \"\$item\" == \"$expected\" ]]; then
            return 0
        fi
    done"

    fail_test "$message (missing: $expected)"
}

assert_array_not_contains() {
    local unexpected="$1"
    local array_name="$2"
    local message="$3"
    local item

    eval "for item in \"\${$array_name[@]}\"; do
        if [[ \"\$item\" == \"$unexpected\" ]]; then
            fail_test \"$message (found: $unexpected)\"
        fi
    done"
}

reset_test_state() {
    rm -rf "$TEST_SANDBOX_ROOT"
    mkdir -p "$APP_SYSTEM_DIR" "$APP_USER_DIR"

    SKIP_PACKAGES=()
    APP_EXISTS_LOCATION=""
    BREW_LIST_CASK_STATUS=1
    BREW_OUTDATED_CASK_OUTPUT=""
    BREW_INSTALL_STATUS=0
    BREW_CALLS=()
    EVENTS=()

    load_mac_helpers
}

test_app_exists_detects_system_application() {
    mkdir -p "$APP_SYSTEM_DIR/Orbit.app"

    app_exists "Orbit"
    local status=$?

    assert_status 0 "$status" "app_exists should succeed for apps in /Applications"
    assert_eq "/Applications" "$APP_EXISTS_LOCATION" "app_exists should report the system Applications location"
}

test_app_exists_detects_user_application() {
    mkdir -p "$APP_USER_DIR/Orbit.app"

    app_exists "Orbit"
    local status=$?

    assert_status 0 "$status" "app_exists should succeed for apps in ~/Applications"
    assert_eq "~/Applications" "$APP_EXISTS_LOCATION" "app_exists should report the user Applications location"
}

test_app_exists_clears_location_when_missing() {
    APP_EXISTS_LOCATION="stale"

    if app_exists "Missing App"; then
        local status=0
    else
        local status=$?
    fi

    assert_status 1 "$status" "app_exists should fail when the bundle does not exist"
    assert_eq "" "$APP_EXISTS_LOCATION" "app_exists should clear APP_EXISTS_LOCATION when the bundle is missing"
}

test_app_exists_resets_stale_state_between_calls() {
    mkdir -p "$APP_SYSTEM_DIR/Orbit.app"
    app_exists "Orbit"
    assert_eq "/Applications" "$APP_EXISTS_LOCATION" "app_exists should set the location on success"

    if app_exists "Missing App"; then
        local status=0
    else
        local status=$?
    fi

    assert_status 1 "$status" "app_exists should fail for a missing bundle after a successful lookup"
    assert_eq "" "$APP_EXISTS_LOCATION" "app_exists should reset stale APP_EXISTS_LOCATION values on each call"
}

test_ensure_cask_skips_install_when_app_bundle_exists() {
    mkdir -p "$APP_SYSTEM_DIR/Firefox.app"

    ensure_cask "firefox" "Firefox" "Firefox"

    assert_eq "1" "${#BREW_CALLS[@]}" "ensure_cask should check Homebrew ownership before app bundle detection"
    assert_eq "list --cask firefox" "${BREW_CALLS[0]}" "ensure_cask should check whether Homebrew manages the app"
    assert_array_contains "skip:Firefox already installed outside Homebrew (found in /Applications)." EVENTS "ensure_cask should report the app bundle location when skipping"
}

test_ensure_cask_checks_brew_when_app_name_is_empty() {
    local app_exists_called=0
    BREW_LIST_CASK_STATUS=0

    app_exists() {
        app_exists_called=1
        return 0
    }

    ensure_cask "firefox" "Firefox" ""

    assert_eq "0" "$app_exists_called" "ensure_cask should not call app_exists when app_name is empty"
    assert_eq "1" "${#BREW_CALLS[@]}" "ensure_cask should query Homebrew for an installed cask"
    assert_eq "list --cask firefox" "${BREW_CALLS[0]}" "ensure_cask should check brew list when app_name is empty"
}

test_ensure_cask_checks_brew_when_bundle_is_missing() {
    BREW_LIST_CASK_STATUS=0

    ensure_cask "google-chrome" "Google Chrome" "Google Chrome"

    assert_eq "1" "${#BREW_CALLS[@]}" "ensure_cask should query Homebrew for an installed cask"
    assert_eq "list --cask google-chrome" "${BREW_CALLS[0]}" "ensure_cask should query brew before app bundle detection"
    assert_eq "" "$APP_EXISTS_LOCATION" "ensure_cask should leave APP_EXISTS_LOCATION empty after a miss"
}

test_ensure_cask_respects_skip_before_app_detection() {
    local app_exists_called=0
    SKIP_PACKAGES=("firefox")

    app_exists() {
        app_exists_called=1
        return 0
    }

    ensure_cask "firefox" "Firefox" "Firefox"

    assert_eq "0" "$app_exists_called" "ensure_cask should honor --skip before calling app_exists"
    assert_array_empty BREW_CALLS "ensure_cask should not invoke brew for skipped casks"
    assert_array_contains "skip:Firefox (skipped by --skip)" EVENTS "ensure_cask should report skipped casks"
}

test_ensure_cask_upgrades_outdated_homebrew_owned_app() {
    BREW_LIST_CASK_STATUS=0
    BREW_OUTDATED_CASK_OUTPUT="firefox"
    mkdir -p "$APP_SYSTEM_DIR/Firefox.app"

    ensure_cask "firefox" "Firefox" "Firefox"

    assert_array_contains "upgrade --cask --greedy firefox" BREW_CALLS "Homebrew-owned apps must be upgraded even when their bundle exists"
    assert_array_contains "ok:Firefox upgraded." EVENTS "Successful cask upgrade must be reported"
}

test_ensure_formula_upgrades_outdated_package() {
    BREW_LIST_CASK_STATUS=0
    BREW_OUTDATED_CASK_OUTPUT="gh"

    ensure_formula "gh" "GitHub CLI"

    assert_array_contains "upgrade --formula gh" BREW_CALLS "Outdated formulae must be upgraded"
    assert_array_contains "ok:GitHub CLI upgraded." EVENTS "Successful formula upgrade must be reported"
}

test_tapped_cask_upgrades_when_outdated_uses_short_or_full_token() {
    local token
    BREW_LIST_CASK_STATUS=0
    for token in squad bradygaster/squad/squad; do
        BREW_CALLS=()
        EVENTS=()
        BREW_OUTDATED_CASK_OUTPUT="$token"

        ensure_cask "bradygaster/squad/squad" "Squad CLI"

        assert_array_contains "upgrade --cask --greedy bradygaster/squad/squad" BREW_CALLS "Tapped cask upgrades must preserve the official tap"
        assert_array_contains "ok:Squad CLI upgraded." EVENTS "Outdated short or fully-qualified token must trigger upgrade"
        assert_array_not_contains "skip:Squad CLI already up to date." EVENTS "Outdated tapped casks must not be skipped"
    done
}

test_tapped_cask_current_and_similar_tokens_do_not_trigger_install_or_upgrade() {
    local outdated
    BREW_LIST_CASK_STATUS=0
    for outdated in "" squad-tools other-squad bradygaster/squad/squad-extra; do
        BREW_CALLS=()
        EVENTS=()
        BREW_OUTDATED_CASK_OUTPUT="$outdated"

        ensure_cask "bradygaster/squad/squad" "Squad CLI"

        assert_eq "1" "${#BREW_CALLS[@]}" "Current tapped cask must not be installed or upgraded"
        assert_eq "list --cask bradygaster/squad/squad" "${BREW_CALLS[0]}" "Installed lookup must preserve official tap identity"
        assert_array_contains "skip:Squad CLI already up to date." EVENTS "Only exact outdated tokens should cause upgrade"
    done
}

test_tapped_cask_respects_short_and_full_skip_tokens() {
    local token
    for token in squad bradygaster/squad/squad; do
        SKIP_PACKAGES=("$token")
        BREW_CALLS=()
        EVENTS=()

        ensure_cask "bradygaster/squad/squad" "Squad CLI"

        assert_array_empty BREW_CALLS "Either Squad skip spelling must prevent all package operations"
        assert_array_contains "skip:Squad CLI (skipped by --skip)" EVENTS "Either Squad skip spelling must be reported"
    done
}

test_new_desktop_bundles_skip_external_installs_but_upgrade_homebrew_owned_apps() {
    local entry cask app
    for entry in "github-copilot-app|GitHub Copilot" "podman-desktop|Podman Desktop"; do
        cask="${entry%%|*}"
        app="${entry#*|}"
        mkdir -p "$APP_USER_DIR/$app.app"
        BREW_LIST_CASK_STATUS=1
        BREW_CALLS=()
        EVENTS=()

        ensure_cask "$cask" "$app" "$app"

        assert_eq "1" "${#BREW_CALLS[@]}" "External desktop app must not be reinstalled"
        assert_array_contains "skip:$app already installed outside Homebrew (found in ~/Applications)." EVENTS "External desktop app location must be reported"

        BREW_LIST_CASK_STATUS=0
        BREW_OUTDATED_CASK_OUTPUT="$cask"
        BREW_CALLS=()

        ensure_cask "$cask" "$app" "$app"

        assert_array_contains "upgrade --cask --greedy $cask" BREW_CALLS "Homebrew-owned desktop app must be upgraded despite existing bundle"
    done
}

test_foundry_skips_unsupported_hosts_and_explicit_exclusions() {
    local token
    sw_vers() { printf '14.7\n'; }
    uname() { printf 'arm64\n'; }
    install_foundry_local
    assert_array_empty BREW_CALLS "Unsupported macOS must not install Foundry"
    assert_array_contains "skip:Foundry Local requires macOS 15+." EVENTS "Old macOS must be explained"

    EVENTS=()
    sw_vers() { printf '15.0\n'; }
    uname() { printf 'x86_64\n'; }
    install_foundry_local
    assert_array_empty BREW_CALLS "Intel or Rosetta must not install Foundry"

    for token in foundrylocal microsoft/foundrylocal/foundrylocal; do
        SKIP_PACKAGES=("$token")
        sw_vers() { fail_test "Explicit skip must precede OS probes"; }
        install_foundry_local
        assert_array_contains "skip:Foundry Local install/autostart (--skip foundrylocal)." EVENTS "Both Foundry skip spellings must work"
        assert_array_empty BREW_CALLS "Explicit skip must prevent package operations"
    done
}

test_foundry_generated_artifacts_and_supervisor_without_starting_services() {
    "$PYTHON" - "$SOURCE_SCRIPT" "$TEST_SANDBOX_ROOT" <<'PY' || fail_test "Generated Foundry artifacts or supervisor violated its contract"
import ast
import contextlib
import io
import json
import pathlib
import plistlib
import sys
import urllib.request
from unittest import mock

source = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
start = source.index("import pathlib\nimport plistlib", source.index("install_foundry_local() {"))
generator = compile(source[start:source.index("\nPY\n", start)], "Foundry artifact generator", "exec")
root = pathlib.Path(sys.argv[2]) / "Foundry & user's fixtures"
directory = root / "configuration"
plist = root / "Library" / "LaunchAgents" / "foundry.plist"
foundry = str(root / "tool's & binary")
python = sys.executable
label = "io.altered-carbon.foundry-local"

def generate():
    output = io.StringIO()
    with mock.patch.object(sys, "argv", ["generator", str(directory), foundry, python, str(plist), label]), contextlib.redirect_stdout(output):
        exec(generator, {})
    return output.getvalue().strip()

assert generate() == "changed", "First run must create the persistent artifacts"
wrapper = directory / "start-foundry.py"
configuration = plistlib.loads(plist.read_bytes())
assert configuration["ProgramArguments"] == [python, str(wrapper), foundry], "Paths with spaces, apostrophes and XML metacharacters must round-trip"
assert configuration["Label"] == label
assert configuration["RunAtLoad"] is True and configuration["KeepAlive"] is True
assert configuration["ThrottleInterval"] == 60
assert configuration["StandardOutPath"] == str(directory / "startup.log")
assert b"&amp;" in plist.read_bytes(), "LaunchAgent XML must escape metacharacters in paths"
original = (wrapper.read_bytes(), plist.read_bytes())
timestamps = (wrapper.stat().st_mtime_ns, plist.stat().st_mtime_ns)
assert generate() == "current", "Second run must be idempotent"
assert timestamps == (wrapper.stat().st_mtime_ns, plist.stat().st_mtime_ns), "Current artifacts must not be rewritten"

tree = ast.parse(wrapper.read_text())
definitions = [node for node in tree.body if isinstance(node, ast.FunctionDef)]
namespace = {
    "json": json, "socket": mock.Mock(), "OPENER": mock.Mock(),
}
exec(compile(ast.Module(body=definitions, type_ignores=[]), str(wrapper), "exec"), namespace)
healthy = {"ModelDirPath": "models", "PipeName": "foundry", "Endpoints": ["http://127.0.0.1:39839"]}
for status, expected in (
    (healthy, True),
    ({**healthy, "Endpoints": ["http://[::1]:39839"]}, True),
    ({**healthy, "ModelDirPath": ""}, False),
    ({**healthy, "PipeName": ""}, False),
    ({**healthy, "Endpoints": ["http://example.invalid:39839"]}, False),
    ({**healthy, "Endpoints": ["http://localhost:39840"]}, False),
):
    namespace["OPENER"].open.return_value = io.BytesIO(json.dumps(status).encode())
    assert namespace["ready"]() is expected, f"Incorrect readiness result for {status}"
    namespace["OPENER"].open.assert_called_with("http://127.0.0.1:39839/openai/status", timeout=2)
namespace["OPENER"].open.side_effect = OSError("connection refused")
assert namespace["ready"]() is False, "HTTP failures are not readiness"

class EndIteration(BaseException):
    pass

def run_supervisor(statuses, occupied=False):
    opener = mock.Mock()
    opener.open.side_effect = [
        io.StringIO(json.dumps(status)) if status is not None else OSError("not listening")
        for status in statuses
    ]
    connect = mock.MagicMock()
    if not occupied:
        connect.side_effect = OSError("not listening")
    process = mock.Mock()
    errors, output = io.StringIO(), io.StringIO()
    def sleep(seconds):
        if seconds == 30:
            raise EndIteration()
    code = None
    with mock.patch.object(sys, "argv", [str(wrapper), foundry]), \
         mock.patch("urllib.request.build_opener", return_value=opener), \
         mock.patch("socket.create_connection", connect), \
         mock.patch("subprocess.run", process), \
         mock.patch("time.sleep", side_effect=sleep), \
         contextlib.redirect_stderr(errors), contextlib.redirect_stdout(output):
        try:
            exec(compile(wrapper.read_text(), str(wrapper), "exec"), {"__file__": str(wrapper)})
        except EndIteration:
            pass
        except SystemExit as error:
            code = error.code
    return process, connect, code, errors.getvalue(), output.getvalue()

process, connect, code, errors, _ = run_supervisor([healthy])
process.assert_not_called()
connect.assert_not_called()
assert code is None and not errors

process, _, code, errors, _ = run_supervisor([None, healthy])
process.assert_called_once()
assert process.call_args.args[0] == [foundry, "server", "start", "--port", "39839", "--idle-timeout", "0"]
assert process.call_args.kwargs["check"] is True and process.call_args.kwargs["timeout"] == 45
assert code is None and not errors

process, _, code, errors, output = run_supervisor([None], occupied=True)
process.assert_not_called()
assert code == 1 and "nothing was stopped" in errors and "ready at" not in output

process, _, code, errors, output = run_supervisor([None] * 21)
process.assert_called_once()
assert code == 1 and "Readiness timed out" in errors and "ready at" not in output

wrapper.write_text("# foreign wrapper\n", encoding="utf-8")
try:
    generate()
except SystemExit as error:
    assert "unowned wrapper" in str(error)
else:
    raise AssertionError("Foreign wrapper must not be overwritten")
assert wrapper.read_text() == "# foreign wrapper\n"
wrapper.write_bytes(original[0])
configuration["Comment"] = "foreign owner"
plist.write_bytes(plistlib.dumps(configuration))
try:
    generate()
except SystemExit as error:
    assert "unowned LaunchAgent" in str(error)
else:
    raise AssertionError("Foreign LaunchAgent must not be overwritten")
assert plistlib.loads(plist.read_bytes())["Comment"] == "foreign owner"
PY
}

test_install_stages_keep_github_cli_and_editor_copilot_without_standalone_cli() {
    local install_source call

    install_source="$("$PYTHON" - "$SOURCE_SCRIPT" <<'PY'
import sys
from pathlib import Path

text = Path(sys.argv[1]).read_text(encoding="utf-8")
start = text.index('info "Installing Homebrew formulae..."')
end = text.index("# ── Work-Only Packages", start)
print(text[start:end], end="")
PY
)"
    git() { EVENTS+=("git:$*"); }
    gh() { fail_test "installation must not invoke gh subcommands: $*"; }
    npm() { fail_test "core installation must not install npm packages: $*"; }
    copilot() { fail_test "installation must not invoke standalone Copilot: $*"; }
    install_foundry_local() { EVENTS+=("foundry:install"); }

    eval "$install_source" >"$TEST_SANDBOX_ROOT/install-output"

    assert_array_contains "install gh" BREW_CALLS "GitHub CLI must still be installed"
    assert_array_contains "install --cask github-copilot-for-xcode" BREW_CALLS "Xcode Copilot must remain installed"
    assert_array_contains "install --cask visual-studio-code" BREW_CALLS "VS Code must remain installed"
    assert_array_contains "install --cask github-copilot-app" BREW_CALLS "Copilot desktop app must be installed separately from CLI"
    assert_array_contains "install --cask bradygaster/squad/squad" BREW_CALLS "Squad must use the official tap"
    assert_array_contains "install podman" BREW_CALLS "Podman CLI must be installed"
    assert_array_contains "install --cask podman-desktop" BREW_CALLS "Podman Desktop must be installed separately from CLI"
    for call in "${BREW_CALLS[@]}"; do
        case "$call" in
            *" github-copilot-for-xcode"|*" github-copilot-app") ;;
            *copilot*) fail_test "standalone Copilot package operation: $call" ;;
        esac
    done

    BREW_LIST_CASK_STATUS=0
    BREW_CALLS=()
    EVENTS=()
    eval "$install_source" >"$TEST_SANDBOX_ROOT/current-install-output"
    for call in "${BREW_CALLS[@]}"; do
        case "$call" in
            install*|upgrade*) fail_test "current package must not be reinstalled or upgraded: $call" ;;
        esac
    done
    assert_array_contains "skip:Squad CLI already up to date." EVENTS "Core-stage Squad must remain idempotent"
    assert_array_contains "skip:GitHub Copilot App already up to date." EVENTS "Core-stage Copilot desktop must remain idempotent"
    assert_array_contains "skip:Podman already up to date." EVENTS "Core-stage Podman CLI must remain idempotent"
    assert_array_contains "skip:Podman Desktop already up to date." EVENTS "Core-stage Podman desktop must remain idempotent"

    BREW_CALLS=()
    BREW_OUTDATED_CASK_OUTPUT="squad"
    eval "$install_source" >"$TEST_SANDBOX_ROOT/outdated-install-output"
    assert_array_contains "upgrade --cask --greedy bradygaster/squad/squad" BREW_CALLS "Core-stage tapped Squad must upgrade on Homebrew short-token output"
}

test_verification_executes_github_cli_and_editor_checks_without_standalone_copilot() {
    local verification_source output
    local GREEN="" YELLOW="" NC=""
    local VSCODE_EXTENSIONS=("github.copilot-chat|GitHub Copilot Chat" "ms-azuretools.vscode-azure-github-copilot|GitHub Copilot for Azure")
    local calls_file="$TEST_SANDBOX_ROOT/verification-calls"
    : >"$calls_file"

    verification_source="$("$PYTHON" - "$SOURCE_SCRIPT" <<'PY'
import sys
from pathlib import Path

text = Path(sys.argv[1]).read_text(encoding="utf-8")
print(text[text.index("verify() {"):], end="")
PY
)"
    mock_version() { printf '%s\n' "$*" >>"$calls_file"; printf '1.2.3\n'; }
    git() { mock_version "git $*"; }
    git-lfs() { mock_version "git-lfs $*"; }
    gh() { mock_version "gh $*"; }
    node() { mock_version "node $*"; }
    npm() { mock_version "npm $*"; }
    dotnet() { mock_version "dotnet $*"; }
    pwsh() { mock_version "pwsh $*"; }
    java() { mock_version "java $*"; }
    oh-my-posh() { mock_version "oh-my-posh $*"; }
    docker() { mock_version "docker $*"; }
    podman() { mock_version "podman $*"; }
    squad() { mock_version "squad $*"; }
    az() { mock_version "az $*"; }
    ruby() { mock_version "ruby $*"; }
    copilot() { mock_version "copilot $*"; }
    code() { printf 'code %s\n' "$*" >>"$calls_file"; printf 'github.copilot-chat\nms-azuretools.vscode-azure-github-copilot\n'; }
    code-insiders() { printf 'code-insiders %s\n' "$*" >>"$calls_file"; printf 'github.copilot-chat\nms-azuretools.vscode-azure-github-copilot\n'; }

    eval "$verification_source" >"$TEST_SANDBOX_ROOT/verification-output"
    output="$(cat "$TEST_SANDBOX_ROOT/verification-output")"
    grep -qx 'gh --version' "$calls_file" || fail_test "GitHub CLI must be version-checked"
    grep -qx 'code --list-extensions' "$calls_file" || fail_test "VS Code must be checked"
    grep -qx 'code-insiders --list-extensions' "$calls_file" || fail_test "VS Code Insiders must be checked"
    if grep -Eq '^(copilot |gh (copilot|extension))' "$calls_file"; then
        fail_test "verification invoked standalone Copilot or legacy gh extension"
    fi
    [[ "$output" == *"GitHub CLI"*"1.2.3"* ]] || fail_test "GitHub CLI result must be reported"
    [[ "$output" == *"GitHub Copilot Chat"*"github.copilot-chat"* ]] || fail_test "current editor Copilot extension must be reported"
    [[ "$output" != *"built-in"* ]] || fail_test "editor verification must not claim synthetic built-in Copilot"
    [[ "$output" != *"Copilot CLI"* ]] || fail_test "standalone Copilot must not be reported"
    grep -qx 'podman --version' "$calls_file" || fail_test "Podman CLI must be checked independently of its desktop app"
    grep -qx 'squad --version' "$calls_file" || fail_test "Squad CLI must be checked"
    [[ "$output" == *"[MISSING]"*"GitHub Copilot (desktop)"* ]] || fail_test "CLI presence must not imply Copilot desktop presence"
    [[ "$output" == *"[MISSING]"*"Podman Desktop (desktop)"* ]] || fail_test "Podman CLI presence must not imply desktop presence"
}

test_no_standalone_copilot_management_anywhere_in_script() {
    "$PYTHON" - "$SOURCE_SCRIPT" <<'PY' || fail_test "standalone Copilot installation or presence probe remains"
import re
import sys
from pathlib import Path

text = Path(sys.argv[1]).read_text(encoding="utf-8")
patterns = (
    r"@github/copilot\b",
    r"\bgh\s+(?:copilot|extension)\b",
    r"\bcommand\s+-v\s+['\"]?copilot\b",
    r"\bensure_(?:formula|cask)\s+['\"]?(?:github-)?copilot(?:['\"\s]|$)",
    r"(?m)^\s*verify\s+.*(?:Copilot CLI|['\"]?copilot(?:['\"\s]|$))",
)
for pattern in patterns:
    if re.search(pattern, text, re.IGNORECASE):
        raise SystemExit("Forbidden standalone CLI pattern: " + pattern)
PY
}

mock_work_tools() {
    PWSH_AVAILABLE=1
    FEED_STATUS=0
    SCRIPT_DIR="$REPO_ROOT"
    AGENCY_AVAILABLE=0
    AGENCY_INSTALL_VISIBLE=0
    CURL_STATUS=0
    INSTALLER_STATUS=0
    WORK_CALLS_FILE="$TEST_SANDBOX_ROOT/work-calls"
    AGENCY_MARKER="$TEST_SANDBOX_ROOT/agency-installed"
    : >"$WORK_CALLS_FILE"

    command() {
        if [[ "${1:-}" == "-v" ]]; then
            case "${2:-}" in
                pwsh) [[ "$PWSH_AVAILABLE" -eq 1 ]] ;;
                agency) [[ "$AGENCY_AVAILABLE" -eq 1 || -f "$AGENCY_MARKER" ]] ;;
                *) fail_test "Unexpected command probe: $*" ;;
            esac
        else
            fail_test "Unexpected command invocation: $*"
        fi
    }
    pwsh() {
        [[ "$*" == "-NoProfile -NonInteractive -File $REPO_ROOT/package-feed-proxy.ps1 -Configure -Scope User" ]] || fail_test "Unexpected feed configuration invocation"
        printf 'feeds\n' >>"$WORK_CALLS_FILE"
        return "$FEED_STATUS"
    }
    curl() {
        printf 'curl %s\n' "$*" >>"$WORK_CALLS_FILE"
        [[ "$*" == "-sSfL https://aka.ms/InstallTool.sh" ]] || fail_test "Unexpected installer URL: $*"
        return "$CURL_STATUS"
    }
    sh() {
        printf 'sh %s\n' "$*" >>"$WORK_CALLS_FILE"
        [[ "$*" == "-s agency" ]] || fail_test "Unexpected installer arguments: $*"
        if [[ "$INSTALLER_STATUS" -eq 0 && "$AGENCY_INSTALL_VISIBLE" -eq 1 ]]; then
            : >"$AGENCY_MARKER"
        fi
        return "$INSTALLER_STATUS"
    }
}

assert_work_calls() {
    local expected="$1" actual
    actual="$(cat "$WORK_CALLS_FILE")"
    assert_eq "$expected" "$actual" "Work tooling command trace must match"
}

load_work_stage() {
    WORK_STAGE="$("$PYTHON" - "$SOURCE_SCRIPT" <<'PY'
import re
import sys
from pathlib import Path

text = Path(sys.argv[1]).read_text(encoding="utf-8")
start = text.index("# ── Work-Only Packages")
end = text.index("# ── Extra Packages", start)
for name in ("configure_work_package_feeds", "install_agency"):
    calls = re.findall(r"(?m)^[ \t]*" + name + r"(?=\s|$)[^\n]*", text)
    assert len(calls) == 1, name + " must have exactly one invocation"
    assert re.search(r"\|\|\s+exit 1\s*$", calls[0]), name + " must propagate failure"
    assert calls[0] in text[start:end], name + " must remain in the Work-only stage"
print(text[start:end], end="")
PY
)" || fail_test "Could not isolate Work-only orchestration"
}

test_work_stage_skips_personal_and_runs_work_in_order() {
    mock_work_tools
    load_work_stage
    configure_work_package_feeds() { printf 'feeds\n' >>"$WORK_CALLS_FILE"; }
    install_agency() { printf 'agency\n' >>"$WORK_CALLS_FILE"; }
    local MODE="personal"
    eval "$WORK_STAGE" >"$TEST_SANDBOX_ROOT/work-output"
    assert_work_calls ""
    MODE="work"
    eval "$WORK_STAGE" >"$TEST_SANDBOX_ROOT/work-output"
    assert_work_calls $'feeds\nagency'
}

test_work_stage_stops_before_agency_when_feed_configuration_fails() {
    mock_work_tools
    load_work_stage
    local MODE="work" status
    FEED_STATUS=17
    if ( eval "$WORK_STAGE" ) >"$TEST_SANDBOX_ROOT/work-output"; then status=0; else status=$?; fi
    assert_status 1 "$status" "Work stage must propagate package-feed configuration failure"
    assert_work_calls "feeds"
}

test_work_stage_propagates_agency_failure() {
    mock_work_tools
    load_work_stage
    local MODE="work" status
    INSTALLER_STATUS=23
    if ( eval "$WORK_STAGE" ) >"$TEST_SANDBOX_ROOT/work-output"; then status=0; else status=$?; fi
    assert_status 1 "$status" "Work stage must propagate installer failure"
}

test_work_feeds_require_pwsh_and_propagate_configuration_failure() {
    mock_work_tools
    PWSH_AVAILABLE=0
    local status
    if configure_work_package_feeds; then status=0; else status=$?; fi
    assert_status 1 "$status" "Missing PowerShell must explain the configuration prerequisite"
    assert_work_calls ""
    PWSH_AVAILABLE=1
    FEED_STATUS=17
    if configure_work_package_feeds; then status=0; else status=$?; fi
    assert_status 1 "$status" "Individual feed failures must stop Work setup"
    assert_work_calls "feeds"
}

test_mac_feed_files_are_valid_preserved_and_idempotent_without_clients() {
    if ! command -v pwsh >/dev/null; then
        printf 'skip - shared configuration integration requires pwsh\n'
        return 0
    fi
    "$PYTHON" - "$REPO_ROOT" <<'PY'
import atexit
import configparser
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET
try:
    import tomllib
except ImportError:
    tomllib = None

repo = Path(sys.argv[1])
temporary = tempfile.TemporaryDirectory(prefix="altered-carbon-feed-test-")
atexit.register(temporary.cleanup)
home = Path(temporary.name)
xdg = home / ".config"
engine_cache = home / ".cache/powershell"
(xdg / "pip").mkdir(parents=True)
(xdg / "pip/pip.conf").write_text("[global]\ntimeout = 41\nindex-url = https://pypi.org/simple/\n")
(xdg / ".bunfig.toml").write_text('[install.scopes]\nprivate = "https://private.example/npm/"\n')
(home / ".cargo").mkdir()
(home / ".cargo/config.toml").write_text('[source.azure]\nregistry = "https://private.example/cargo/"\n')
(xdg / "uv").mkdir()
(xdg / "uv/uv.toml").write_text('[[index]]\nname = "private"\nurl = "https://private.example/simple/"\nexplicit = true\n[[index]]\nurl = "https://pypi.org/simple/"\ndefault = true\n')
environment = {
    key: value for key, value in os.environ.items()
    if not key.startswith(("NPM_CONFIG_", "PIP_", "UV_", "PNPM_", "PDM_", "CARGO_", "COREPACK_"))
}
environment.update(HOME=str(home), XDG_CONFIG_HOME=str(xdg), CARGO_HOME=str(home / ".cargo"),
                   POWERSHELL_TELEMETRY_OPTOUT="1")
environment.pop("OS", None)
command = r'''
$ErrorActionPreference = 'Stop'
if ($HOME -ne $env:HOME) { throw 'Test HOME was not isolated.' }
. (Join-Path $env:FEED_TEST_REPOSITORY 'package-feed-proxy.ps1')
function Get-Command { param($Name, $ErrorAction) }
$null = Set-1ESPackageFeedProxyConfiguration -Scope User
'''
environment["FEED_TEST_REPOSITORY"] = str(repo)
for attempt in range(2):
    result = subprocess.run(["pwsh", "-NoProfile", "-NonInteractive", "-Command", command],
                            env=environment, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    assert result.returncode == 0, result.stdout + result.stderr
    if attempt == 0:
        contents = {path: path.read_bytes() for path in home.rglob("*") if path.is_file() and engine_cache not in path.parents}
    else:
        # PowerShell updates its engine caches on every launch.
        current = {path: path.read_bytes() for path in home.rglob("*") if path.is_file() and engine_cache not in path.parents}
        changed = [str(path.relative_to(home)) for path in set(contents) | set(current) if contents.get(path) != current.get(path)]
        assert not changed, "Second run changed files or created backups: " + ", ".join(sorted(changed))

pip = configparser.ConfigParser()
pip.read(xdg / "pip/pip.conf")
assert pip["global"]["index-url"] == "https://packagefeedproxy.microsoft.io/pypi/simple/"
assert pip["global"]["timeout"] == "41"
assert "npmRegistryServer:" in (home / ".yarnrc.yml").read_text()
assert "COREPACK_NPM_REGISTRY" in (home / ".zshenv").read_text()
assert "COREPACK_NPM_REGISTRY" in (xdg / "powershell/profile.ps1").read_text()
assert "sparse+https://packagefeedproxy.microsoft.io/cargo/index/" in (home / ".cargo/config.toml").read_text()
assert 'private = "https://private.example/npm/"' in (xdg / ".bunfig.toml").read_text()
for path in home.rglob("*.Config"):
    ET.parse(path)
if tomllib:
    for path in home.rglob("*.toml"):
        with path.open("rb") as stream:
            tomllib.load(stream)
for path in current:
    assert path.stat().st_mode & 0o077 == 0, "Generated config/backup permissions are too broad: " + str(path.relative_to(home))
PY
}

test_agency_skips_existing_command() {
    mock_work_tools
    AGENCY_AVAILABLE=1
    install_agency
    assert_work_calls ""
    assert_array_contains "skip:Agency already installed." EVENTS "Existing Agency must skip installation"
}

test_agency_reports_success_when_new_command_is_visible() {
    mock_work_tools
    AGENCY_INSTALL_VISIBLE=1
    install_agency
    grep -qx 'curl -sSfL https://aka.ms/InstallTool.sh' "$WORK_CALLS_FILE" || fail_test "Must download documented InstallTool"
    grep -qx 'sh -s agency' "$WORK_CALLS_FILE" || fail_test "Must request the Agency tool"
    assert_eq "2" "${#EVENTS[@]}" "Successful install must report only start and success"
    assert_array_contains "ok:Agency installed." EVENTS "New Agency command must report success"
}

test_agency_warns_to_restart_terminal_when_installed_command_is_not_on_path() {
    mock_work_tools
    local status
    if install_agency; then status=0; else status=$?; fi
    assert_status 0 "$status" "Successful installer with stale PATH must not fail"
    assert_array_contains "warn:Agency installer completed. Restart your terminal session to put agency on PATH before rerunning --work." EVENTS "Stale PATH must explain terminal restart"
    assert_eq "2" "${#EVENTS[@]}" "Missing command must report only start and terminal restart guidance"
}

test_agency_download_failure_is_not_masked_by_successful_installer() {
    mock_work_tools
    CURL_STATUS=22
    local status
    if install_agency; then status=0; else status=$?; fi
    assert_status 1 "$status" "pipefail must preserve download failure"
    assert_array_contains "fail:Agency installation failed. Check corporate access/authentication and rerun --work." EVENTS "Download failure must give actionable guidance"
    assert_eq "2" "${#EVENTS[@]}" "Failed download must not report success or terminal restart"
}

test_agency_installer_failure_does_not_report_success_or_restart() {
    mock_work_tools
    INSTALLER_STATUS=31
    local status
    if install_agency; then status=0; else status=$?; fi
    assert_status 1 "$status" "Nonzero installer must fail"
    assert_array_contains "fail:Agency installation failed. Check corporate access/authentication and rerun --work." EVENTS "Installer failure must give actionable guidance"
    assert_eq "2" "${#EVENTS[@]}" "Failed installer must not report success or terminal restart"
}

test_mac_never_attempts_cuda_installation() {
    "$PYTHON" - "$SOURCE_SCRIPT" <<'PY' || fail_test "macOS must not attempt CUDA installation"
import re
import sys
from pathlib import Path
source = Path(sys.argv[1]).read_text(encoding="utf-8")
assert not re.search(r"(?im)^\s*(?:ensure_(?:formula|cask)|brew\s+install|install_[a-z_]*)[^\n]*(?:cuda|nvidia)", source)
PY
}

load_module_stage() {
    eval "$("$PYTHON" - "$SOURCE_SCRIPT" <<'PY'
import shlex
import sys
from pathlib import Path

text = Path(sys.argv[1]).read_text(encoding="utf-8")
start = text.index("test_artifacts_credential_provider()")
initialize = text.index("initialize_ps_repository()", start)
end = text.index("# ── oh-my-posh Configuration", start)
print("MODULE_PROVIDER_HELPERS=" + shlex.quote(text[start:initialize]))
print("MODULE_STAGE=" + shlex.quote(text[initialize:end]))
PY
)" || fail_test "Could not isolate PowerShell module orchestration"
    MODULE_CALLS_FILE="$TEST_SANDBOX_ROOT/module-calls"
    MODULE_INIT_STATUS=0
    MODULE_INSTALL_STATUS=0
    MODULE_PWSH_AVAILABLE=1
    MODULE_PROVIDER_STATUS=0
    : >"$MODULE_CALLS_FILE"

    command() {
        if [[ "$*" == "-v pwsh" ]]; then
            [[ "$MODULE_PWSH_AVAILABLE" -eq 1 ]]
        else
            fail_test "Unexpected module command probe: $*"
        fi
    }
    install_artifacts_credential_provider() {
        printf 'provider\n' >>"$MODULE_CALLS_FILE"
        return "$MODULE_PROVIDER_STATUS"
    }
    pwsh() {
        if [[ "$2" == "-NonInteractive" ]]; then
            printf 'initialize:%s\n' "$ALTERED_CARBON_MODULE_MODE" >>"$MODULE_CALLS_FILE"
            printf '%s' "$4" >"$TEST_SANDBOX_ROOT/repository-program"
            if [[ "$MODULE_INIT_STATUS" -ne 0 ]]; then
                printf 'mock repository configuration failed\n' >&2
                return "$MODULE_INIT_STATUS"
            fi
            if [[ "$ALTERED_CARBON_MODULE_MODE" == "work" ]]; then
                printf 'azure-powershell\n'
            else
                printf 'PSGallery\n'
            fi
        else
            printf 'module:%s\n' "$ALTERED_CARBON_MODULE_REPOSITORY" >>"$MODULE_CALLS_FILE"
            printf '%s' "$3" >"$TEST_SANDBOX_ROOT/module-program"
            if [[ "$MODULE_INSTALL_STATUS" -ne 0 ]]; then
                printf 'mock module download failed\n' >&2
                return "$MODULE_INSTALL_STATUS"
            fi
            printf 'updated\n'
        fi
    }
}

test_work_modules_configure_before_discovery_and_pass_selected_repository_safely() {
    load_module_stage
    local MODE="work" actual expected
    eval "$MODULE_STAGE" >"$TEST_SANDBOX_ROOT/module-output"
    actual="$(cat "$MODULE_CALLS_FILE")"
    expected=$'provider\ninitialize:work'
    for ((i=0; i<6; i++)); do expected+=$'\nmodule:azure-powershell'; done
    assert_eq "$expected" "$actual" "Work must configure sources once before any module operation"
    grep -Fq '$repository = $env:ALTERED_CARBON_MODULE_REPOSITORY' "$TEST_SANDBOX_ROOT/module-program" ||
        fail_test "Selected repository must be read as data inside PowerShell"
    if grep -Fq 'azure-powershell' "$TEST_SANDBOX_ROOT/module-program"; then
        fail_test "Repository output must not be interpolated into PowerShell code"
    fi
}

test_personal_modules_keep_public_source() {
    load_module_stage
    local MODE="personal" actual expected
    eval "$MODULE_STAGE" >"$TEST_SANDBOX_ROOT/module-output"
    actual="$(cat "$MODULE_CALLS_FILE")"
    expected="initialize:personal"
    for ((i=0; i<6; i++)); do expected+=$'\nmodule:PSGallery'; done
    assert_eq "$expected" "$actual" "Personal module operations must retain PSGallery"
}

test_repository_configuration_failure_stops_module_stage_with_visible_error() {
    load_module_stage
    local MODE="work" status
    MODULE_INIT_STATUS=23
    if ( eval "$MODULE_STAGE" ) >"$TEST_SANDBOX_ROOT/module-output" 2>"$TEST_SANDBOX_ROOT/module-errors"; then status=0; else status=$?; fi
    assert_status 1 "$status" "Repository configuration failure must stop setup"
    assert_eq $'provider\ninitialize:work' "$(cat "$MODULE_CALLS_FILE")" "Configuration failure must prevent all module discovery and downloads"
    grep -q 'mock repository configuration failed' "$TEST_SANDBOX_ROOT/module-errors" ||
        fail_test "PowerShell configuration errors must remain visible"
}

test_module_download_errors_remain_visible_without_false_success() {
    load_module_stage
    local MODE="work" event expected
    MODULE_INSTALL_STATUS=31
    eval "$MODULE_STAGE" >"$TEST_SANDBOX_ROOT/module-output" 2>"$TEST_SANDBOX_ROOT/module-errors"
    grep -q 'mock module download failed' "$TEST_SANDBOX_ROOT/module-errors" ||
        fail_test "PowerShell module errors must remain visible"
    assert_array_contains "warn:Failed to install or update Az." EVENTS "Module download failure must warn and continue"
    expected=$'provider\ninitialize:work'
    for ((i=0; i<6; i++)); do expected+=$'\nmodule:azure-powershell'; done
    assert_eq "$expected" "$(cat "$MODULE_CALLS_FILE")" "Work module errors must retain per-module continuation on the selected source"
    for event in "${EVENTS[@]}"; do
        [[ "$event" != ok:* && "$event" != skip:* ]] || fail_test "Failed modules must not report success or already-current status"
    done
}

test_module_stage_preserves_skip_when_pwsh_is_unavailable() {
    load_module_stage
    local MODE="work"
    MODULE_PWSH_AVAILABLE=0
    eval "$MODULE_STAGE" >"$TEST_SANDBOX_ROOT/module-output"
    assert_eq "" "$(cat "$MODULE_CALLS_FILE")" "Missing pwsh must skip all module configuration and installation"
    assert_array_contains "warn:PowerShell (pwsh) not found. Module installation skipped." EVENTS "Missing pwsh must retain the existing skip"
}

test_provider_failure_prevents_work_repository_configuration() {
    load_module_stage
    local MODE="work" status
    MODULE_PROVIDER_STATUS=23
    if ( eval "$MODULE_STAGE" ) >"$TEST_SANDBOX_ROOT/module-output"; then status=0; else status=$?; fi
    assert_status 1 "$status" "Provider failure must stop Work setup"
    assert_eq "provider" "$(cat "$MODULE_CALLS_FILE")" "Provider failure must prevent repository and module operations"
}

mock_provider_tools() {
    load_module_stage
    eval "$MODULE_PROVIDER_HELPERS"
    PROVIDER_ARCH="x86_64"
    PROVIDER_DOTNET_AVAILABLE=1
    PROVIDER_FAILURE=""
    PROVIDER_CALLS="$TEST_SANDBOX_ROOT/provider-calls"
    : >"$PROVIDER_CALLS"
    command() {
        [[ "$*" == "-v dotnet" ]] || fail_test "Unexpected provider command probe: $*"
        [[ "$PROVIDER_DOTNET_AVAILABLE" -eq 1 ]]
    }
    uname() { printf '%s\n' "$PROVIDER_ARCH"; }
    uuidgen() { printf 'fixture-stage\n'; }
    dotnet() {
        printf 'dotnet:%s:%s\n' "$1" "$2" >>"$PROVIDER_CALLS"
        [[ "$2" == "-h" && -f "$1" && "$PROVIDER_FAILURE" != "dotnet" ]]
    }
    curl() {
        printf 'download:%s\n' "$2" >>"$PROVIDER_CALLS"
        [[ "$PROVIDER_FAILURE" != "download" ]] || return 23
        printf 'fictional archive\n' >"$4"
    }
    shasum() {
        if [[ "$PROVIDER_FAILURE" == "checksum" ]]; then
            printf 'mismatch\n'
        elif [[ "$PROVIDER_ARCH" == "arm64" ]]; then
            printf '88c9e168dbe67d1683967e4d1fd79064038dcbdbc577f61805debc7ab0df3b5e\n'
        else
            printf '969fc37eb8499b7488adffd791db1ed1e4d196c5b4291f066a5e262018f70bfd\n'
        fi
    }
    unzip() {
        [[ "$1" == "-q" && "$3" == "-d" ]] || fail_test "Archive extraction must explicitly use unzip"
        [[ "$PROVIDER_FAILURE" != "extraction" ]] || return 31
        local provider="$4/plugins/netcore/CredentialProvider.Microsoft" file
        mkdir -p "$provider"
        for file in CredentialProvider.Microsoft.dll CredentialProvider.Microsoft.deps.json \
            CredentialProvider.Microsoft.runtimeconfig.json libhostfxr.dylib libcoreclr.dylib; do
            [[ "$PROVIDER_FAILURE" != "partial" || "$file" != "libcoreclr.dylib" ]] || continue
            printf 'fixture\n' >"$provider/$file"
        done
        printf '#!/usr/bin/env bash\n[[ "$*" == "-h" ]]\n' >"$provider/CredentialProvider.Microsoft"
    }
    chmod() {
        printf 'chmod:%s\n' "$*" >>"$PROVIDER_CALLS"
        builtin command chmod "$@"
    }
}

test_mac_provider_reuses_working_default_dll_with_dotnet_without_download() {
    mock_provider_tools
    local HOME="$TEST_SANDBOX_ROOT/provider-home"
    local provider="$HOME/.nuget/plugins/netcore/CredentialProvider.Microsoft"
    mkdir -p "$provider"
    printf 'existing provider\n' >"$provider/CredentialProvider.Microsoft.dll"
    install_artifacts_credential_provider
    assert_eq "dotnet:$provider/CredentialProvider.Microsoft.dll:-h" "$(cat "$PROVIDER_CALLS")" "Existing provider must be checked through the PSResourceGet invocation path"
    assert_eq "existing provider" "$(cat "$provider/CredentialProvider.Microsoft.dll")" "Usable provider must remain unchanged"
}

test_mac_provider_installs_correct_verified_self_contained_rids_per_user() {
    mock_provider_tools
    local HOME="$TEST_SANDBOX_ROOT/provider-home" rid provider
    provider="$HOME/.nuget/plugins/netcore/CredentialProvider.Microsoft"
    for PROVIDER_ARCH in x86_64 arm64; do
        rm -rf "$HOME"
        : >"$PROVIDER_CALLS"
        if [[ "$PROVIDER_ARCH" == "arm64" ]]; then rid="osx-arm64"; else rid="osx-x64"; fi
        mkdir -p "$HOME/.nuget/plugins/netcore/Contoso.Plugin"
        printf 'untouched\n' >"$HOME/.nuget/plugins/netcore/Contoso.Plugin/keep"
        install_artifacts_credential_provider || fail_test "Provider installation failed for $rid"
        grep -Fxq "download:https://github.com/microsoft/artifacts-credprovider/releases/download/v2.0.6/Microsoft.$rid.NuGet.CredentialProvider.zip" "$PROVIDER_CALLS" ||
            fail_test "Provider must download the correct self-contained RID"
        [[ -x "$provider/CredentialProvider.Microsoft" ]] || fail_test "Native apphost must be executable"
        grep -Fq "dotnet:$provider/CredentialProvider.Microsoft.dll:-h" "$PROVIDER_CALLS" ||
            fail_test "Published provider must work through PSResourceGet's dotnet discovery"
        [[ ! -e "$HOME/.nuget/plugins/netcore/.altered-carbon-credprovider-fixture-stage" ]] || fail_test "Own stage must be cleaned"
        assert_eq "untouched" "$(cat "$HOME/.nuget/plugins/netcore/Contoso.Plugin/keep")" "Unrelated plugin must remain untouched"
    done
}

test_mac_provider_failures_leave_no_published_provider_or_stage() {
    mock_provider_tools
    local HOME="$TEST_SANDBOX_ROOT/provider-home" status
    for PROVIDER_FAILURE in download checksum extraction partial dotnet; do
        rm -rf "$HOME"
        if install_artifacts_credential_provider; then status=0; else status=$?; fi
        assert_status 1 "$status" "Provider $PROVIDER_FAILURE failure must fail closed"
        [[ ! -e "$HOME/.nuget/plugins/netcore/CredentialProvider.Microsoft" ]] || fail_test "Failed archive must not become discoverable"
        [[ ! -e "$HOME/.nuget/plugins/netcore/.altered-carbon-credprovider-fixture-stage" ]] || fail_test "Failed installation must clean only its stage"
    done
}

test_mac_provider_preserves_incomplete_existing_directory() {
    mock_provider_tools
    local HOME="$TEST_SANDBOX_ROOT/provider-home" status
    local provider="$HOME/.nuget/plugins/netcore/CredentialProvider.Microsoft"
    mkdir -p "$provider"
    printf 'existing incomplete provider\n' >"$provider/keep"
    if install_artifacts_credential_provider; then status=0; else status=$?; fi
    assert_status 1 "$status" "Incomplete existing directory must fail without replacement"
    assert_eq "existing incomplete provider" "$(cat "$provider/keep")" "Existing provider files must never be deleted"
    assert_eq "" "$(cat "$PROVIDER_CALLS")" "Incomplete existing provider must not trigger download"
}

test_mac_provider_requires_dotnet_host_before_downloading() {
    mock_provider_tools
    local HOME="$TEST_SANDBOX_ROOT/provider-home" status
    PROVIDER_DOTNET_AVAILABLE=0
    if install_artifacts_credential_provider; then status=0; else status=$?; fi
    assert_status 1 "$status" "Missing dotnet must not claim PSResourceGet readiness"
    assert_eq "" "$(cat "$PROVIDER_CALLS")" "Missing dotnet must not trigger download or new tooling installation"
}

main() {
    local tests=(
        test_app_exists_detects_system_application
        test_app_exists_detects_user_application
        test_app_exists_clears_location_when_missing
        test_app_exists_resets_stale_state_between_calls
        test_ensure_cask_skips_install_when_app_bundle_exists
        test_ensure_cask_checks_brew_when_app_name_is_empty
        test_ensure_cask_checks_brew_when_bundle_is_missing
        test_ensure_cask_respects_skip_before_app_detection
        test_ensure_cask_upgrades_outdated_homebrew_owned_app
        test_ensure_formula_upgrades_outdated_package
        test_tapped_cask_upgrades_when_outdated_uses_short_or_full_token
        test_tapped_cask_current_and_similar_tokens_do_not_trigger_install_or_upgrade
        test_tapped_cask_respects_short_and_full_skip_tokens
        test_new_desktop_bundles_skip_external_installs_but_upgrade_homebrew_owned_apps
        test_foundry_skips_unsupported_hosts_and_explicit_exclusions
        test_foundry_generated_artifacts_and_supervisor_without_starting_services
        test_install_stages_keep_github_cli_and_editor_copilot_without_standalone_cli
        test_verification_executes_github_cli_and_editor_checks_without_standalone_copilot
        test_no_standalone_copilot_management_anywhere_in_script
        test_work_stage_skips_personal_and_runs_work_in_order
        test_work_stage_stops_before_agency_when_feed_configuration_fails
        test_work_stage_propagates_agency_failure
        test_work_feeds_require_pwsh_and_propagate_configuration_failure
        test_mac_feed_files_are_valid_preserved_and_idempotent_without_clients
        test_agency_skips_existing_command
        test_agency_reports_success_when_new_command_is_visible
        test_agency_warns_to_restart_terminal_when_installed_command_is_not_on_path
        test_agency_download_failure_is_not_masked_by_successful_installer
        test_agency_installer_failure_does_not_report_success_or_restart
        test_mac_never_attempts_cuda_installation
        test_work_modules_configure_before_discovery_and_pass_selected_repository_safely
        test_personal_modules_keep_public_source
        test_repository_configuration_failure_stops_module_stage_with_visible_error
        test_module_download_errors_remain_visible_without_false_success
        test_module_stage_preserves_skip_when_pwsh_is_unavailable
        test_provider_failure_prevents_work_repository_configuration
        test_mac_provider_reuses_working_default_dll_with_dotnet_without_download
        test_mac_provider_installs_correct_verified_self_contained_rids_per_user
        test_mac_provider_failures_leave_no_published_provider_or_stage
        test_mac_provider_preserves_incomplete_existing_directory
        test_mac_provider_requires_dotnet_host_before_downloading
    )
    local test_name

    for test_name in "${tests[@]}"; do
        CURRENT_TEST="$test_name"
        reset_test_state
        ( "$test_name" )
        printf 'ok - %s\n' "$test_name"
    done

    printf '\n%d tests passed\n' "${#tests[@]}"
}

main "$@"
