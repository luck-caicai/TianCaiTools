#!/usr/bin/env python3
"""Install a verified CtrlSwitch bundle using the configured local signing identity."""
from pathlib import Path
import argparse
import hashlib
import json
import os
import plistlib
import re
import shutil
import signal
import subprocess
import time
import uuid


def run(args):
    subprocess.run(args, check=True)


def info(app):
    value = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
    if value.get('CFBundleIdentifier') != 'local.ctrlswitch.mac' or value.get('CFBundleExecutable') != 'CtrlSwitch':
        raise RuntimeError('Unexpected app identity; installation stopped')
    return value


def requirement(app):
    value = subprocess.run(['/usr/bin/codesign', '-d', '-r-', str(app)], capture_output=True, text=True, check=True)
    for line in (value.stdout + value.stderr).splitlines():
        if 'designated => ' in line:
            return line.split('designated => ', 1)[1]
    raise RuntimeError('Missing designated requirement')


def satisfies(app, other):
    return subprocess.run(['/usr/bin/codesign', '--verify', '--strict', '-R=' + other, str(app)],
                          capture_output=True).returncode == 0


def install(source, allow_migration):
    tool = Path(__file__).resolve().parents[1]
    destination = Path('/Applications/CtrlSwitch.app')
    profile = Path(os.environ.get('CTRLSWITCH_SIGNING_PROFILE',
                   str(Path.home() / 'Library/Application Support/TianCaiTools/Signing/ctrl-switch-identity.txt')))
    identity = os.environ.get('CTRLSWITCH_SIGNING_IDENTITY', profile.read_text().strip() if profile.exists() else '')
    if not re.fullmatch(r'[0-9a-fA-F]{40}', identity):
        raise RuntimeError('A fixed local signing identity is required; nothing installed')
    source_info = info(source)
    run(['/usr/bin/codesign', '--verify', '--deep', '--strict', str(source)])
    current_info = info(destination) if destination.exists() else None
    nonce = uuid.uuid4().hex[:12]
    stage = Path('/Applications/.CtrlSwitch-stage-' + nonce + '.app')
    previous = Path('/Applications/.CtrlSwitch-previous-' + nonce + '.app')
    executable = destination / 'Contents/MacOS/CtrlSwitch'
    try:
        run(['/usr/bin/ditto', str(source), str(stage)])
        helper = stage / 'Contents/Helpers/CtrlSwitchClipboardUI.app'
        if helper.exists():
            helper_info = plistlib.loads((helper / 'Contents/Info.plist').read_bytes())
            if helper_info.get('CFBundleIdentifier') != 'local.ctrlswitch.clipboard-ui':
                raise RuntimeError('Unexpected clipboard UI identity; existing app unchanged')
            run(['/bin/zsh', str(tool / 'scripts/sign-app.sh'), str(helper)])
        run(['/bin/zsh', str(tool / 'scripts/sign-app.sh'), str(stage)])
        new_requirement = requirement(stage)
        if 'cdhash' in new_requirement or not ('certificate' in new_requirement or 'anchor' in new_requirement):
            raise RuntimeError('Staged identity is not certificate-bound; existing app unchanged')
        if current_info:
            old_requirement = requirement(destination)
            compatible = satisfies(stage, old_requirement) and satisfies(destination, new_requirement)
            if not compatible and not allow_migration:
                raise RuntimeError('Signing identity would change; use explicit --allow-identity-migration only for an approved migration')
        expected_hash = hashlib.sha256((stage / 'Contents/MacOS/CtrlSwitch').read_bytes()).hexdigest()
        rows = subprocess.check_output(['/bin/ps', '-ax', '-o', 'pid=,comm='], text=True)
        pids = []
        for row in rows.splitlines():
            parts = row.strip().split(None, 1)
            if len(parts) == 2 and parts[1] == str(executable):
                pids.append(int(parts[0]))
        if len(pids) > 1:
            raise RuntimeError('Multiple installed residents found; nothing stopped')
        if pids:
            for _ in range(3):
                status = json.loads(subprocess.check_output([str(executable), '--live-status'], text=True))
                if (status.get('panelVisible') or status.get('clipboardPanelVisible')
                        or status.get('clipboardUIProcessIDs') or status.get('captureInFlight')):
                    raise RuntimeError('A panel/capture is active; installation deferred')
                time.sleep(0.4)
            os.kill(pids[0], signal.SIGTERM)
            for _ in range(100):
                try:
                    os.kill(pids[0], 0)
                except ProcessLookupError:
                    break
                time.sleep(0.1)
            else:
                raise RuntimeError('Resident did not exit; installed bundle unchanged')
        if destination.exists():
            destination.rename(previous)
        try:
            stage.rename(destination)
        except BaseException:
            if previous.exists():
                previous.rename(destination)
            raise
        run(['/usr/bin/codesign', '--verify', '--deep', '--strict', str(destination)])
        if hashlib.sha256(executable.read_bytes()).hexdigest() != expected_hash:
            raise RuntimeError('Installed binary differs from the verified stage')
        backup = None
        if previous.exists():
            name = 'replaced-' + current_info['CFBundleShortVersionString'] + '-build' + current_info['CFBundleVersion'] + '-' + nonce
            backup = tool / 'artifacts' / name / 'CtrlSwitch.app'
            backup.parent.mkdir(parents=True)
            shutil.move(str(previous), str(backup))
        run(['/usr/bin/open', str(destination)])
        print(json.dumps({'installedVersion': source_info['CFBundleShortVersionString'],
                          'installedBuild': source_info['CFBundleVersion'], 'fixedIdentity': True,
                          'identityMigration': bool(current_info and not compatible),
                          'backup': str(backup) if backup else None}))
    finally:
        if stage.exists():
            shutil.rmtree(stage)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('app', nargs='?', type=Path)
    parser.add_argument('--allow-identity-migration', action='store_true')
    arguments = parser.parse_args()
    source = (arguments.app or Path(__file__).resolve().parents[1] / 'release/CtrlSwitch.app').resolve()
    try:
        install(source, arguments.allow_identity_migration)
    except Exception as error:
        raise SystemExit(str(error)) from None
