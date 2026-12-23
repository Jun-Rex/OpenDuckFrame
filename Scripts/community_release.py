#!/usr/bin/env python3
"""Prepare a website distribution of a self-signed Mac build with signed Sparkle updates.

Every community build is signed with the same self-signed code-signing
certificate (Distribution/community-signing.json). macOS privacy permissions
such as Screen Recording follow that certificate, so they survive updates; an
ad-hoc signature would change with every build. This lane never represents its
package as Developer ID signed or notarized. The private update key stays in the
login Keychain and the code-signing identity in a separate Keychain supplied with
--signing-keychain. Run --help before publishing.
"""
from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile
import xml.etree.ElementTree as ET

if __package__:
    from .lib.verify_app_bundle import BundleError, activity_diagnostics, verify_activity_source
else:
    from lib.verify_app_bundle import BundleError, activity_diagnostics, verify_activity_source

ROOT = Path(__file__).resolve().parents[1]
SPARKLE = '{http://www.andymatuschak.org/xml-namespaces/sparkle}'
APP_ID = 'app.openduckframe.OpenDuckFrame'
EXTENSION = 'OpenDuckFrameQuickLook.appex'
EXTENSION_ID = APP_ID + '.QuickLook'
COMMAND = 'Contents/MacOS/odf'
COMMAND_ID = APP_ID + '.CLI'
EXTENSION_ENTITLEMENTS = ('com.apple.security.app-sandbox', 'com.apple.security.files.user-selected.read-only')


def run(args, **kwargs):
    return subprocess.check_output([str(x) for x in args], text=True, **kwargs).strip()


def digest(path):
    return hashlib.file_digest(path.open('rb'), 'sha256').hexdigest()


def plist(path):
    return plistlib.loads(path.read_bytes())


def write_plist(path, value):
    path.write_bytes(plistlib.dumps(value))


def configure_activity(staged, info, enabled):
    """Only the staged main app gets the opt-out setting and collection declarations."""
    inherited = info.pop('ODFAppActivityEnabled', False)
    if not enabled and not inherited and not info.get('SPUpdateUsageEnabled'):
        return
    path = staged / 'Contents/Resources/PrivacyInfo.xcprivacy'
    manifest = plist(path)
    declarations = []
    if enabled:
        info['ODFAppActivityEnabled'] = True
        diagnostics = activity_diagnostics(info)
        for category in ('DeviceID', 'ProductInteraction', 'OtherDataTypes', *diagnostics):
            usage = category not in diagnostics
            purpose = 'Analytics' if usage else 'AppFunctionality'
            declarations.append({
                'NSPrivacyCollectedDataType': 'NSPrivacyCollectedDataType' + category,
                'NSPrivacyCollectedDataTypeLinked': usage,
                'NSPrivacyCollectedDataTypeTracking': False,
                'NSPrivacyCollectedDataTypePurposes': ['NSPrivacyCollectedDataTypePurpose' + purpose],
            })
    manifest['NSPrivacyCollectedDataTypes'] = declarations
    write_plist(path, manifest)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--app', type=Path, required=True, help='existing verified Release app; never modified')
    parser.add_argument('--verification-root', type=Path, default=ROOT, help='source checkout holding the matching dependency stamps and Sparkle tools')
    parser.add_argument('--sparkle-tools', type=Path, help='existing Sparkle helper directory; bundle verification still uses verification-root')
    parser.add_argument('--version', required=True)
    parser.add_argument('--build-number', required=True, type=int)
    parser.add_argument('--binary-source-commit', required=True, help='full commit used to compile the supplied app')
    parser.add_argument('--notes', type=Path, required=True, help='HTML release notes, embedded in the signed feed')
    parser.add_argument('--output', type=Path, required=True, help='new output directory')
    parser.add_argument('--previous-feed', type=Path, help='existing signed appcast, to preserve earlier releases')
    parser.add_argument('--signing-keychain', type=Path, required=True,
                        help='unlocked Keychain holding the community code-signing identity')
    parser.add_argument('--app-activity', action='store_true',
                        help='enable opt-out usage statistics and manual diagnostic reports in official community builds (0.13.0+)')
    args = parser.parse_args()
    if not re.fullmatch(r'\d+\.\d+\.\d+', args.version) or args.build_number < 1:
        parser.error('use a semantic version and a positive build number')
    if not re.fullmatch(r'[0-9a-f]{40}', args.binary_source_commit):
        parser.error('binary source commit must be a full commit ID')
    app, verification, output = args.app.resolve(), args.verification_root.resolve(), args.output.resolve()
    notes = args.notes.resolve()
    if output.exists() or not notes.is_file():
        parser.error('output must not exist and release notes must be an existing file')
    config = json.loads((ROOT / 'Distribution/sparkle.json').read_text())
    repo, feed, key, account = (config[k] for k in ('repository', 'feedUrl', 'publicKey', 'keychainAccount'))
    if not re.fullmatch(r'[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+', repo) or not feed.startswith('https://') or not key:
        parser.error('configure a repository, HTTPS appcast and public key first')
    identity = json.loads((ROOT / 'Distribution/community-signing.json').read_text())['certificateSHA1'].upper()
    keychain = args.signing_keychain.resolve()
    if not re.fullmatch(r'[0-9A-F]{40}', identity):
        parser.error('configure the community signing certificate SHA-1 first')
    if identity not in run(['security', 'find-identity', '-p', 'codesigning', keychain]):
        raise SystemExit('the signing Keychain lacks the configured community certificate; restore it, never replace it')

    def designated(bundle_id):
        # Written explicitly, never left to codesign: macOS privacy permissions
        # follow this exact requirement, so it must not change between releases.
        return f'identifier "{bundle_id}" and certificate root = H"{identity.lower()}"'

    def sign(bundle, bundle_id, *options):
        run(['codesign', '--force', '--sign', identity, '--keychain', keychain,
             '--requirements', '=designated => ' + designated(bundle_id), *options, bundle])

    def check_signed(bundle):
        extensions = sorted(x.name for x in (bundle / 'Contents/PlugIns').glob('*.appex'))
        if extensions != [EXTENSION]:
            raise SystemExit(f'expected exactly {EXTENSION} in PlugIns, found {extensions}')
        extension = bundle / 'Contents/PlugIns' / EXTENSION
        for code, bundle_id in ((bundle, APP_ID), (extension, EXTENSION_ID), (bundle / COMMAND, COMMAND_ID)):
            if code.is_dir() and plist(code / 'Contents/Info.plist').get('CFBundleIdentifier') != bundle_id:
                raise SystemExit(f'unexpected bundle identifier in {code.name}')
            actual = [line for line in run(['codesign', '-d', '-r-', code]).splitlines() if line.startswith('designated => ')]
            if actual != ['designated => ' + designated(bundle_id)]:
                raise SystemExit(f'{code.name} designated requirement changed: {actual}')
            run(['codesign', '--verify', '--strict', '-R=' + designated(bundle_id), code])
        text = run(['codesign', '-d', '--entitlements', '-', '--xml', extension])
        granted = plistlib.loads(text.encode()) if text else {}
        missing = [k for k in EXTENSION_ENTITLEMENTS if granted.get(k) is not True]
        if missing:
            raise SystemExit(f'Quick Look extension signature lacks {missing}')

    tools = args.sparkle_tools.resolve() if args.sparkle_tools else verification / 'ThirdParty/sparkle-min/bin'
    if run([tools / 'generate_keys', '--account', account, '-p']) != key:
        raise SystemExit('Keychain public key does not match the release configuration')
    source = plist(app / 'Contents/Info.plist')
    if source.get('CFBundleIdentifier') != APP_ID:
        raise SystemExit('unexpected source application identity')
    if source.get('CFBundleShortVersionString') != args.version:
        raise SystemExit('source app version differs from requested release; compile that version first')
    if args.app_activity:
        # Validate the input before replacing any custom updater configuration.
        try:
            verify_activity_source(source)
        except BundleError as exc:
            parser.error(str(exc))
    run([verification / 'Scripts/verify_app_bundle.sh', app])
    run(['git', '-C', ROOT, 'cat-file', '-e', args.binary_source_commit + '^{commit}'])
    if not args.previous_feed:
        parser.error('provide the currently published signed appcast with --previous-feed')
    if feed != 'https://openduckframe.cn/updates/appcast.xml':
        parser.error('expected the official website update channel')
    output.mkdir(parents=True)
    stage = output / 'staging'
    stage.mkdir()
    staged = stage / 'OpenDuckFrame.app'
    run(['ditto', app, staged])
    info = staged / 'Contents/Info.plist'
    value = plist(info)
    configure_activity(staged, value, args.app_activity)
    for k in list(value):
        if k.startswith('SU') or k == 'SPUpdateUsageEnabled':
            del value[k]
    value.update(CFBundleVersion=str(args.build_number), SUFeedURL=feed,
                 SUPublicEDKey=key, SUEnableAutomaticChecks=True,
                 SUEnableSystemProfiling=False, SUVerifyUpdateBeforeExtraction=True,
                 SURequireSignedFeed=True, SUAutomaticallyUpdate=False,
                 ODFRepositoryURL='https://github.com/' + repo)
    write_plist(info, value)
    (staged / 'Contents/Resources/PRIVACY.md').write_bytes((ROOT / 'PRIVACY.md').read_bytes())
    extension = staged / 'Contents/PlugIns' / EXTENSION
    if not extension.is_dir():
        raise SystemExit(f'source app lacks {EXTENSION}')
    p = extension / 'Contents/Info.plist'
    v = plist(p)
    v.update(CFBundleVersion=str(args.build_number), CFBundleShortVersionString=args.version)
    write_plist(p, v)
    for path in staged.rglob('*'):
        if path.is_file() and not path.is_symlink() and b'/Users/' in path.read_bytes():
            raise SystemExit(f'{path.relative_to(staged)} records a folder on the build Mac; remove the path before packaging')
    if not (staged / COMMAND).is_file():
        raise SystemExit(f'source app lacks {COMMAND}')
    sign(staged / COMMAND, COMMAND_ID, '--identifier', COMMAND_ID)
    sign(extension, EXTENSION_ID, '--preserve-metadata=entitlements')
    sign(staged, APP_ID)
    check_signed(staged)
    run([verification / 'Scripts/verify_app_bundle.sh', staged])
    archive = output / f'OpenDuckFrame-{args.version}-{args.build_number}.zip'
    run(['ditto', '-c', '-k', '--sequesterRsrc', '--keepParent', staged, archive])
    with tempfile.TemporaryDirectory(prefix='odf-release-roundtrip-') as temporary:
        restored = Path(temporary) / 'OpenDuckFrame.app'
        run(['ditto', '-x', '-k', archive, temporary])
        run([verification / 'Scripts/verify_app_bundle.sh', restored])
        check_signed(restored)
        if plist(restored / 'Contents/Info.plist') != value:
            raise SystemExit('archive round-trip changed release metadata')
    dmgtree = output / 'dmg-content'
    dmgtree.mkdir()
    run(['ditto', staged, dmgtree / staged.name])
    (dmgtree / 'Applications').symlink_to('/Applications')
    dmg = output / f'OpenDuckFrame-{args.version}-{args.build_number}.dmg'
    run(['hdiutil', 'create', '-ov', '-format', 'UDZO', '-volname', 'OpenDuckFrame', '-srcfolder', dmgtree, dmg])
    run(['hdiutil', 'verify', dmg])
    feeds = output / 'feed'
    feeds.mkdir()
    feedzip = feeds / archive.name
    run(['ditto', archive, feedzip])
    (feeds / (archive.stem + '.html')).write_bytes(notes.read_bytes())
    previous = output / 'previous-appcast.xml'
    shutil.copyfile(args.previous_feed, previous)
    run([tools / 'sign_update', '--account', account, '--verify', previous])
    versions = [int(n.text) for n in ET.parse(previous).iter(SPARKLE + 'version')]
    if not versions or args.build_number <= max(versions):
        raise SystemExit('build number must exceed the published feed')
    shutil.copyfile(previous, feeds / 'appcast.xml')
    prefix = 'https://openduckframe.cn/downloads/'
    run([tools / 'generate_appcast', '--account', account, '--maximum-deltas', '0', '--maximum-versions', '0',
         '--download-url-prefix', prefix, '--embed-release-notes',
         '--link', 'https://openduckframe.cn/', feeds])
    feedfile = feeds / 'appcast.xml'
    run([tools / 'sign_update', '--account', account, '--verify', feedfile])
    channel = ET.parse(feedfile)
    retained = {int(n.text) for n in channel.iter(SPARKLE + 'version')}
    if not retained.issuperset(versions):
        raise SystemExit('published update history missing from generated feed')
    item = channel.find('./channel/item')
    entry = item.find('enclosure')
    if (item.findtext(SPARKLE + 'version') != str(args.build_number)
            or entry.get('url') != prefix + archive.name
            or entry.get('length') != str(archive.stat().st_size)
            or not entry.get(SPARKLE + 'edSignature')):
        raise SystemExit('unexpected website enclosure or build')
    record = {'version': args.version, 'build': args.build_number, 'bundleIdentifier': value['CFBundleIdentifier'],
              'appActivity': args.app_activity,
              'binarySourceCommit': args.binary_source_commit, 'packagingCommit': run(['git', '-C', ROOT, 'rev-parse', 'HEAD']),
              'codeSigning': 'self-signed', 'codeSigningCertificateSHA1': identity, 'appleNotarized': False, 'updateFeed': feed, 'updatePublicKey': key,
              'sourceExecutableSHA256': digest(app / 'Contents/MacOS/OpenDuckFrame'),
              'artifacts': {p.name: digest(p) for p in (archive, dmg, feedfile)}}
    (output / 'release-record.json').write_text(json.dumps(record, indent=2) + '\n')
    sums = output / 'SHA256SUMS.txt'
    sums.write_text(''.join(f'{digest(p)}  {p.name}\n' for p in (archive, dmg)))
    print(f'Prepared {args.version} ({args.build_number}); app, archive round-trip and signed feed verified.')
    for asset in (archive, dmg):
        (output / (asset.name + '.sha256')).write_text(f'{digest(asset)}  {asset.name}\n')
    print('Stage both artifacts, their checksums and feed/appcast.xml with the website release.')


if __name__ == '__main__':
    main()
