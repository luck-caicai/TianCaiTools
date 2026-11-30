#!/usr/bin/env python3
"""Explicit, one-time local signing setup. Never called by build or CI."""
from pathlib import Path
import argparse
import hashlib
import os
import re
import secrets
import subprocess
import tempfile
import uuid


def command(args, label):
    result = subprocess.run(args, capture_output=True, text=True)
    if result.returncode:
        # Never include command arguments: import/export arguments contain a temporary password.
        raise RuntimeError(f"{label} failed (exit {result.returncode})")
    return result.stdout


def create():
    os.umask(0o077)
    if os.environ.get('GITHUB_ACTIONS') == 'true':
        raise RuntimeError('One-time local identity setup is not available in GitHub Actions')
    folder = Path.home() / 'Library/Application Support/TianCaiTools/Signing'
    profile = folder / 'ctrl-switch-identity.txt'
    keychain = Path.home() / 'Library/Keychains/login.keychain-db'
    if not keychain.exists():
        keychain = Path.home() / 'Library/Keychains/login.keychain'
    if not keychain.exists():
        raise RuntimeError('Login keychain was not found; nothing created')
    identities = command(['/usr/bin/security', 'find-identity', '-p', 'codesigning', str(keychain)], 'Read signing identities')
    if profile.exists():
        identity = profile.read_text().strip()
        if not re.fullmatch(r'[0-9a-fA-F]{40}', identity) or identity.lower() not in identities.lower():
            raise RuntimeError('The existing signing profile is unavailable; it was preserved, not replaced')
        print('Existing fixed signing identity reused; no new key created')
        return
    if 'TianCai CtrlSwitch Local Signing' in identities:
        raise RuntimeError('An existing project identity needs its profile restored; refusing to create a duplicate')

    folder.mkdir(parents=True, exist_ok=True, mode=0o700)
    folder.chmod(0o700)
    fingerprint = None
    imported = False
    committed = False
    with tempfile.TemporaryDirectory(prefix='ctrlswitch-signing-') as directory:
        root = Path(directory)
        name = 'TianCai CtrlSwitch Local Signing ' + uuid.uuid4().hex[:10]
        config = ('[req]\nprompt=no\ndistinguished_name=dn\nx509_extensions=ext\n[dn]\nCN=' + name
                  + '\n[ext]\nbasicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\n'
                    'extendedKeyUsage=codeSigning\nsubjectKeyIdentifier=hash\n')
        (root / 'certificate.cnf').write_text(config)
        password = secrets.token_hex(32)
        (root / 'export-password').write_text(password)
        try:
            command(['/usr/bin/openssl', 'req', '-x509', '-newkey', 'rsa:3072', '-nodes', '-sha256', '-days', '3650',
                     '-config', str(root / 'certificate.cnf'), '-keyout', str(root / 'private.pem'),
                     '-out', str(root / 'certificate.pem')], 'Create dedicated local certificate')
            der = subprocess.run(['/usr/bin/openssl', 'x509', '-in', str(root / 'certificate.pem'), '-outform', 'DER'],
                                 capture_output=True, check=True).stdout
            fingerprint = hashlib.sha1(der).hexdigest().upper()
            command(['/usr/bin/openssl', 'pkcs12', '-export', '-inkey', str(root / 'private.pem'),
                     '-in', str(root / 'certificate.pem'), '-out', str(root / 'identity.p12'),
                     '-passout', 'file:' + str(root / 'export-password')], 'Prepare temporary import')
            # Private key is non-extractable; only Apple's codesign is pre-authorized.
            # No trust settings, system keychains, or existing key ACLs are modified.
            command(['/usr/bin/security', 'import', str(root / 'identity.p12'), '-k', str(keychain),
                     '-P', password, '-x', '-T', '/usr/bin/codesign'], 'Import dedicated identity into login keychain')
            imported = True
            current = command(['/usr/bin/security', 'find-identity', '-p', 'codesigning', str(keychain)], 'Verify imported identity')
            if fingerprint.lower() not in current.lower():
                raise RuntimeError('Imported signing identity could not be verified')
            # Exclusive creation preserves a profile another setup might have created meanwhile.
            with profile.open('x') as target:
                target.write(fingerprint + '\n')
            profile.chmod(0o600)
            committed = True
        finally:
            if imported and not committed and fingerprint:
                subprocess.run(['/usr/bin/security', 'delete-identity', '-Z', fingerprint, str(keychain)],
                               capture_output=True, text=True)
    print('Local fixed signing identity created in login keychain')
    print('Private key is non-extractable; no key or password was uploaded')
    print('Public fingerprint profile: ' + str(profile))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--create', action='store_true', help='Create a persistent local identity only after explicit approval')
    arguments = parser.parse_args()
    if not arguments.create:
        parser.error('Use --create only after approving a persistent local certificate and private key')
    try:
        create()
    except Exception as error:
        raise SystemExit(str(error)) from None
