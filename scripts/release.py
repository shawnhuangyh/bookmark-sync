#!/usr/bin/env python3
"""What .github/workflows/release.yml decides, checks and publishes. README.md describes the two channels."""
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import xml.etree.ElementTree as ET

REPOSITORY = os.environ.get('GITHUB_REPOSITORY', 'shawnhuangyh/bookmark-sync')
APP = Path('dist/export/Bookmark Sync.app')
UPDATES = Path('dist/updates')
FEED = UPDATES / 'appcast.xml'
SPARKLE = '{http://www.andymatuschak.org/xml-namespaces/sparkle}'


def run(*args):
    return subprocess.run(args, check=True, stdout=subprocess.PIPE, text=True).stdout.strip()


def succeeds(*args):
    return subprocess.run(args, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0


def releases():
    """Releases by tag, drafts included."""
    pages = json.loads(run('gh', 'api', '--paginate', '--slurp', f'repos/{REPOSITORY}/releases?per_page=100'))
    return {release['tag_name']: release for page in pages for release in page}


def build_in_feed(release):
    """The build a release's feed offers, or 0 if it has no feed yet."""
    if not release or all(asset['name'] != FEED.name for asset in release['assets']):
        return 0
    feed = run('gh', 'release', 'download', release['tag_name'], '--repo', REPOSITORY,
               '--pattern', FEED.name, '--output', '-')
    return int(ET.fromstring(feed).findtext(f'channel/item/{SPARKLE}version'))


def version_key(version):
    return tuple(map(int, version.split('.')))


def project_version():
    versions = set(re.findall(r'MARKETING_VERSION = (.+);', Path('BookmarkSync.xcodeproj/project.pbxproj').read_text()))
    if len(versions) != 1:
        sys.exit(f'error: The project has several versions: {sorted(versions)}')
    version = versions.pop()
    extension = json.loads(Path('Extension/manifest.json').read_text())['version']
    if version_key(version)[:2] != version_key(extension)[:2]:
        sys.exit(f'error: The first two parts of the app version {version} and the extension version {extension} differ')
    return version


def prepare():
    """Sets VERSION, BUILD, TAG and ASSET for the next steps. Stops if this commit can't be published."""
    if run('git', 'rev-parse', '--is-shallow-repository') != 'false':
        sys.exit('error: The build number is the number of commits, so the checkout needs all of them')
    version, build = project_version(), int(run('git', 'rev-list', '--count', 'HEAD'))
    published = {tag: release for tag, release in releases().items() if not release['draft']}
    ref = os.environ['GITHUB_REF']
    if ref == 'refs/heads/main':
        tag, asset = 'beta', f'BookmarkSync-{version}-{build}.zip'
        latest = tag
    else:
        tag, asset = ref.removeprefix('refs/tags/'), f'BookmarkSync-{version}.zip'
        if tag != f'v{version}':
            sys.exit(f'error: The tag is {tag}, but the version in the project is {version}')
        if not succeeds('git', 'merge-base', '--is-ancestor', 'HEAD', 'origin/release'):
            sys.exit(f"error: {tag} isn't on the release branch")
        stable = [other for other in published if re.fullmatch(r'v\d+\.\d+\.\d+', other)]
        latest = max(stable, key=lambda other: version_key(other[1:]), default=None)
        if latest and version_key(latest[1:]) >= version_key(version):
            sys.exit(f'error: {latest} is already published')
    newest = build_in_feed(published.get(latest))
    if build <= newest:
        sys.exit(f'error: {latest} already has build {newest}, so nobody would get build {build}')
    print(f'Publishing {version} ({build}) as {tag}')
    with open(os.environ['GITHUB_ENV'], 'a') as environment:
        environment.write(f'VERSION={version}\nBUILD={build}\nTAG={tag}\nASSET={asset}\n')


def notes_path():
    """generate_appcast takes the notes of an update from a file with the name of its archive."""
    return (UPDATES / os.environ['ASSET']).with_suffix('.md')


def notes():
    """The features and fixes since the last release, from the commit messages."""
    last = ['git', 'describe', '--tags', '--abbrev=0', '--match', 'v[0-9]*', 'HEAD^']
    commits = f'{run(*last)}..HEAD' if succeeds(*last) else 'HEAD'
    subjects = run('git', 'log', '--no-merges', '--format=%s', commits).splitlines()
    sections = []
    for heading, kind in ('New', 'feat'), ('Fixed', 'fix'):
        found = [match[1] for subject in subjects if (match := re.match(rf'{kind}(?:\(.+?\))?!?: (.+)', subject))]
        if found:
            sections.append(f'## {heading}\n\n' + ''.join(f'- {text[0].upper()}{text[1:]}\n' for text in found))
    UPDATES.mkdir(parents=True, exist_ok=True)
    notes_path().write_text('\n'.join(sections) or 'Changes under the hood only.\n')


def check_app():
    """An app with a wrong key or feed could never be updated again."""
    info = plistlib.loads((APP / 'Contents/Info.plist').read_bytes())
    expected = plistlib.loads(Path('BookmarkSync/Info.plist').read_bytes())
    expected |= {'CFBundleShortVersionString': os.environ['VERSION'], 'CFBundleVersion': os.environ['BUILD']}
    for key, value in expected.items():
        if info.get(key) != value:
            sys.exit(f'error: {key} of the app is {info.get(key)!r}, not {value!r}')
    for path in 'MacOS/bookmark-sync-host', 'Resources/Extension/manifest.json':
        if not (APP / 'Contents' / path).is_file():
            sys.exit(f'error: The app has no {path}')


def check_feed():
    """generate_appcast leaves out the signature, without an error, if the key isn't the one the app expects."""
    items = ET.parse(FEED).findall('channel/item')
    if len(items) != 1:
        sys.exit(f'error: The feed has {len(items)} updates, not 1')
    enclosure = items[0].find('enclosure')
    archive = UPDATES / os.environ['ASSET']
    expected = {
        'build': (items[0].findtext(f'{SPARKLE}version'), os.environ['BUILD']),
        'link': (enclosure.get('url'),
                 f'https://github.com/{REPOSITORY}/releases/download/{os.environ["TAG"]}/{archive.name}'),
        'length': (enclosure.get('length'), str(archive.stat().st_size)),
    }
    for name, (value, wanted) in expected.items():
        if value != wanted:
            sys.exit(f'error: The {name} in the feed is {value!r}, not {wanted!r}')
    if not enclosure.get(f'{SPARKLE}edSignature'):
        sys.exit("error: The update isn't signed. Is SPARKLE_PRIVATE_KEY the key that belongs to SUPublicEDKey?")


def publish():
    tag = os.environ['TAG']
    (publish_beta if tag == 'beta' else publish_release)(tag, releases().get(tag))


def publish_release(tag, existing):
    """The release stays a draft until it is complete, because the feed is read from the latest release."""
    details = ['--repo', REPOSITORY, '--title', f'Bookmark Sync {os.environ["VERSION"]}', '--notes-file', str(notes_path())]
    if not existing:
        run('gh', 'release', 'create', tag, '--draft', '--verify-tag', *details)
    elif existing['draft']:  # left by a run that failed
        run('gh', 'release', 'edit', tag, *details)
    else:
        sys.exit(f'error: {tag} was published while this was building')
    run('gh', 'release', 'upload', tag, str(UPDATES / os.environ['ASSET']), str(FEED), '--repo', REPOSITORY, '--clobber')
    run('gh', 'release', 'edit', tag, '--repo', REPOSITORY, '--draft=false', '--latest')


def publish_beta(tag, existing):
    """There is one prerelease for all betas, because the address of its feed is fixed in the app."""
    run('git', 'push', '--force', 'origin', f'HEAD:refs/tags/{tag}')
    details = ['--repo', REPOSITORY, '--title', f'Beta: {os.environ["VERSION"]} ({os.environ["BUILD"]})',
               '--notes-file', str(notes_path())]
    if existing:
        run('gh', 'release', 'edit', tag, *details)
    else:
        run('gh', 'release', 'create', tag, '--prerelease', '--verify-tag', *details)
    # The feed goes last: it must never link to an archive that isn't there.
    for path in UPDATES / os.environ['ASSET'], FEED:
        run('gh', 'release', 'upload', tag, str(path), '--repo', REPOSITORY, '--clobber')
    # The previous archive stays for those who have just read the old feed.
    archives = [asset['name'] for asset in existing['assets'] if asset['name'].endswith('.zip')] if existing else []
    for name in sorted(archives, key=lambda name: int(re.search(r'(\d+)\.zip$', name)[1]))[:-1]:
        run('gh', 'release', 'delete-asset', tag, name, '--repo', REPOSITORY, '--yes')


if __name__ == '__main__':
    {'prepare': prepare, 'notes': notes, 'check-app': check_app, 'check-feed': check_feed, 'publish': publish}[sys.argv[1]]()
