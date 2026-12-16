#!/usr/bin/env bash
# Install the native desktop app for the current user.
set -euo pipefail

project_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
install_service=false
install_game_service=false
install_permissions=false
for argument in "$@"; do
    case "$argument" in
        --service) install_service=true ;;
        --game-service) install_game_service=true ;;
        --permissions) install_permissions=true ;;
        -h|--help)
            echo "Usage: ./install.sh [--service] [--game-service] [--permissions]"
            echo "Installs the app and virtual environment in ~/.local/lib/mozaproxy/app."
            echo "Adds the mozaproxy command, desktop entry and lighting service."
            echo "Use --service for the relay and --game-service for game detection."
            echo "Installation does not start or enable services."
            echo "--permissions installs uinput and MOZA base hidraw access rules using sudo."
            exit 0 ;;
        *) echo "Unknown option: $argument" >&2; exit 2 ;;
    esac
done

cd "$project_dir"
guard_dir="$HOME/.local/lib/mozaproxy"
app_dir="$guard_dir/app"
python="$app_dir/.venv/bin/python"
python3 -m venv "$app_dir/.venv"
"$python" -m pip install -r requirements.txt

if command -v cc >/dev/null 2>&1; then
    guard_tmp=$(mktemp "$guard_dir/.menu-force-guard-XXXXXX.so")
    if cc -shared -fPIC -O2 -Wall -Wextra -Werror -Wconversion -pthread \
        tools/menu_force_guard.c -ldl -o "$guard_tmp"; then
        chmod 755 "$guard_tmp"
        mv "$guard_tmp" "$guard_dir/menu_force_guard.so"
    else
        rm -f "$guard_tmp"
        echo "Could not build the optional menu force guard." >&2
        exit 1
    fi
else
    echo "No C compiler found. Direct-game menu force protection requires building tools/menu_force_guard.c." >&2
fi

"$python" - "$project_dir" "$app_dir" "$install_service" "$install_game_service" <<'PY'
import os
import pathlib
import re
import shlex
import shutil
import sys
import tempfile
import time

source, root = map(pathlib.Path, sys.argv[1:3])
relay_requested, games_requested = sys.argv[3:]
launcher = pathlib.Path.home() / '.local/bin/mozaproxy'
applications = pathlib.Path(os.environ.get('XDG_DATA_HOME') or pathlib.Path.home() / '.local/share') / 'applications'
units = pathlib.Path(os.environ.get('XDG_CONFIG_HOME') or pathlib.Path.home() / '.config') / 'systemd/user'

if any(ord(c) < 32 for c in str(root)):
    raise ValueError('Service installation path contains control characters')

# Replace the package as a whole so removed modules and bytecode cannot linger.
with tempfile.TemporaryDirectory(dir=root) as staging:
    staged = pathlib.Path(staging)
    shutil.copytree(source / 'mozaproxy', staged / 'mozaproxy',
                    ignore=shutil.ignore_patterns('__pycache__', '*.pyc'))
    package = root / 'mozaproxy'
    if package.exists() or package.is_symlink():
        package.rename(staged / 'previous')
    (staged / 'mozaproxy').rename(package)
shutil.copy2(source / 'mozaproxy.py', root / 'mozaproxy.py')
(root / 'tools').mkdir(exist_ok=True)
for name in ('open-mozaproxy.py', 'run-game.py'):
    shutil.copy2(source / 'tools' / name, root / 'tools' / name)

def install_file(target, content, mode):
    target.parent.mkdir(parents=True, exist_ok=True)
    if target.exists() or target.is_symlink():
        if target.is_symlink() or target.read_bytes() != content.encode():
            backup = target.with_name(f'{target.name}.backup-{time.time_ns()}')
            shutil.copy2(target, backup, follow_symlinks=False)
            print(f'Previous file saved to {backup}')
            if target.is_symlink():
                target.unlink()
    target.write_text(content)
    target.chmod(mode)

def desktop_string(value):
    return str(value).replace('\\', '\\\\').replace('\n', '\\n').replace('\r', '\\r').replace('\t', '\\t')

def desktop_argument(value):
    # Exec arguments have their own quoting, followed by desktop string escaping.
    value = str(value).replace('%', '%%')
    for character in ('\\', '"', '`', '$'):
        value = value.replace(character, '\\' + character)
    return desktop_string('"' + value + '"')

def launcher_script(name):
    command = shlex.join([str(root / '.venv/bin/python'), str(root / 'tools' / name)])
    return f'#!/bin/sh\nexec {command} "$@"\n'

install_file(launcher, launcher_script('open-mozaproxy.py'), 0o755)

# Older Steam setups use this two-line wrapper. Leave custom commands alone.
game_launcher = launcher.with_name('mozaproxy-game')
if game_launcher.is_file() and not game_launcher.is_symlink():
    old_game = rb'#!/usr/bin/env bash\nexec (/\S+)/\.venv/bin/python \1/tools/run-game\.py "\$@"\n?'
    if re.fullmatch(old_game, game_launcher.read_bytes()):
        install_file(game_launcher, launcher_script('run-game.py'), 0o755)

desktop = '\n'.join([
    '[Desktop Entry]',
    'Type=Application',
    'Name=Mozaproxy',
    'Comment=MOZA wheel settings and game compatibility',
    f'Exec={desktop_argument(launcher)}',
    f'Icon={desktop_string(root / "mozaproxy/webui/wheel.svg")}',
    'Terminal=false',
    'Categories=Settings;HardwareSettings;',
    'Keywords=MOZA;wheel;racing;force feedback;',
    'StartupNotify=true',
    '',
])
install_file(applications / 'mozaproxy.desktop', desktop, 0o644)

def unit_path(value):
    return str(value).replace('\\', '\\\\').replace('"', '\\"').replace('%', '%%')

def unit_template(content):
    # Compare older generated units without depending on their checkout path.
    content = re.sub(r'^# install\.sh --service replaces .*\n', '', content, flags=re.MULTILINE)
    content = re.sub(r'^WorkingDirectory=.+', 'WorkingDirectory=@APP_DIR@', content, flags=re.MULTILINE)
    return re.sub(r'".+?(/\.venv/bin/python|/mozaproxy\.py)"', r'"@APP_DIR@\1"', content)

def install_unit(name, content, requested=True):
    target = units / name
    if target.is_symlink() and target.resolve() == pathlib.Path('/dev/null'):
        print(f'Leaving masked service unchanged: {target}')
        return
    if not requested:
        # Upgrade only optional units generated by earlier installs.
        if not target.is_file() or target.is_symlink():
            return
        if unit_template(target.read_text()) != unit_template(content):
            print(f'Leaving custom service unchanged: {target}')
            return
    install_file(target, content, 0o644)
    print(f'Installed {target}')

def watcher_unit(description, module, extra=()):
    return '\n'.join([
        '[Unit]',
        'Description=' + description,
        '',
        '[Service]',
        'Type=simple',
        f'ExecStart="{unit_python}" -m mozaproxy.{module}',
        'WorkingDirectory=' + str(root).replace('%', '%%'),
        *extra,
        'Restart=on-failure',
        'RestartSec=5',
        '',
        '[Install]',
        'WantedBy=default.target',
        '',
    ])

unit_python = unit_path(root / '.venv/bin/python')
install_unit('mozaproxy-lighting.service', watcher_unit('Mozaproxy managed game lighting', 'lighting_service', [
    'Environment=PYTHONUNBUFFERED=1',
    # Wine may share its server with the game. Only stop our Python process;
    # the owned reader exits when its heartbeat lease expires.
    'KillMode=process',
    'TimeoutStopSec=30',
]))
install_unit('mozaproxy-games.service', watcher_unit('Mozaproxy game profile detection', 'game_service'),
             games_requested == 'true')
# systemd expands environment variables in arguments but leaves the executable path alone.
relay_script = unit_path(root / 'mozaproxy.py').replace('$', '$$')
template = (source / 'systemd/mozaproxy.service').read_text()
relay_unit = template.replace('@PYTHON@', unit_python).replace('@SCRIPT@', relay_script)
install_unit('mozaproxy.service', relay_unit, relay_requested == 'true')

# Retire only launchers generated for this checkout; preserve custom commands.
for old_name, script in [('mozaproxy-app', 'open-desktop.py'), ('mozaproxy-protect', 'protect-game.py')]:
    old = launcher.with_name(old_name)
    expected = f'#!/bin/sh\nexec {shlex.quote(str(source / ".venv/bin/python"))} {shlex.quote(str(source / "tools" / script))} "$@"\n'
    if old.is_file() and not old.is_symlink() and old.read_bytes() == expected.encode():
        backup = old.with_name(f'{old.name}.backup-{time.time_ns()}')
        old.rename(backup)
        print(f'Retired {old}; previous file saved to {backup}')
    elif old.exists() or old.is_symlink():
        print(f'Custom or other-checkout launcher left unchanged: {old}')
print(f'App launcher installed at {launcher}')
print(f'Desktop entry installed at {applications / "mozaproxy.desktop"}')
print(f'App installed at {root}')
PY

if command -v systemctl >/dev/null 2>&1; then
    systemctl --user daemon-reload || echo "Reload user services when a user systemd session is available." >&2
fi

if command -v update-desktop-database >/dev/null 2>&1; then
    update-desktop-database "${XDG_DATA_HOME:-$HOME/.local/share}/applications"
fi

if "$install_permissions"; then
    sudo modprobe uinput
    sudo install -m 0644 udev/70-mozaproxy-access.rules /etc/udev/rules.d/70-mozaproxy-access.rules
    sudo udevadm control --reload-rules
    sudo udevadm trigger --subsystem-match=misc --sysname-match=uinput
    sudo udevadm trigger --action=change --subsystem-match=hidraw
    sudo udevadm settle
fi

if "$install_service"; then
    echo "Start the relay manually with: systemctl --user start mozaproxy"
fi
if "$install_game_service"; then
    echo "Enable detection in Games, then run: systemctl --user enable --now mozaproxy-games.service"
fi

printf 'Ready. Inspect the wheel with: %q %q --diagnose\n' "$python" "$app_dir/mozaproxy.py"
echo "Open Mozaproxy from your desktop application menu."
echo "Or run: mozaproxy"
echo "Steam launch options: mozaproxy -- %command%"
printf 'Run the compact profile with: %q %q --profile compact -v\n' "$python" "$app_dir/mozaproxy.py"
echo "Installation does not hide the physical wheel or enable the service."
if [[ -f /etc/udev/rules.d/99-mozaproxy.rules ]]; then
    echo "Legacy hiding rule detected: /etc/udev/rules.d/99-mozaproxy.rules"
    echo "See README.md for removal and restoration of direct wheel access."
fi
