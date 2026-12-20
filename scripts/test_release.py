"""Runs release.py against a throwaway Git repository and a stand-in for `gh`."""
import contextlib
import io
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest import mock

import release

REAL_RUN = release.run


def feed(build, url='', length=0, signature='sig'):
    signed = f'sparkle:edSignature="{signature}"' if signature else ''
    return (f'<rss xmlns:sparkle="{release.SPARKLE[1:-1]}"><channel><item><sparkle:version>{build}</sparkle:version>'
            f'<enclosure url="{url}" length="{length}" {signed}/></item></channel></rss>')


class ReleaseTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.addCleanup(os.chdir, os.getcwd())
        os.chdir(folder.name)
        self.releases, self.feeds, self.calls = {}, {}, []
        self.environment = {'GITHUB_ENV': 'environment', 'GIT_CONFIG_GLOBAL': '/dev/null'}
        for patch in mock.patch.object(release, 'run', self.run_command), mock.patch.dict(os.environ, self.environment):
            patch.start()
            self.addCleanup(patch.stop)
        REAL_RUN('git', 'init', '-q', '-b', 'main')
        Path('BookmarkSync.xcodeproj').mkdir()
        Path('Extension').mkdir()
        self.set_version('1.0.0')
        self.commit('feat: first')

    def run_command(self, *args):
        if args[0] != 'gh' and args[:2] != ('git', 'push'):
            return REAL_RUN(*args)
        if args[1] == 'api':
            return json.dumps([list(self.releases.values())])
        if args[1:3] == ('release', 'download'):
            return self.feeds[args[3]]
        self.calls.append(' '.join(args[1:4] if args[0] == 'git' else args[2:]).replace(f' --repo {release.REPOSITORY}', ''))
        return ''

    def set_version(self, app, extension='1.0.2'):
        Path('BookmarkSync.xcodeproj/project.pbxproj').write_text(f'MARKETING_VERSION = {app};\nMARKETING_VERSION = {app};\n')
        Path('Extension/manifest.json').write_text(json.dumps({'version': extension}))

    def commit(self, subject):
        REAL_RUN('git', '-c', 'user.name=t', '-c', 'user.email=t@t', 'commit', '-q', '--allow-empty', '-m', subject)

    def publish_on_github(self, tag, build, draft=False, archives=()):
        names = [*archives, 'appcast.xml']
        self.releases[tag] = {'tag_name': tag, 'draft': draft, 'assets': [{'name': name} for name in names]}
        self.feeds[tag] = feed(build)

    def prepare(self, ref='refs/heads/main'):
        Path('environment').unlink(missing_ok=True)
        with mock.patch.dict(os.environ, GITHUB_REF=ref), contextlib.redirect_stdout(io.StringIO()):
            release.prepare()
        return dict(line.split('=') for line in Path('environment').read_text().splitlines())

    def move_release_branch(self):
        REAL_RUN('git', 'update-ref', 'refs/remotes/origin/release', 'HEAD')

    def publish(self, tag, build, asset='BookmarkSync-1.0.0.zip'):
        with mock.patch.dict(os.environ, TAG=tag, BUILD=str(build), VERSION='1.0.0', ASSET=asset), \
                contextlib.redirect_stdout(io.StringIO()):
            release.publish()
        return self.calls

    # prepare

    def test_main_is_a_beta(self):
        self.commit('fix: second')
        self.assertEqual(self.prepare(), {'VERSION': '1.0.0', 'BUILD': '2', 'TAG': 'beta', 'ASSET': 'BookmarkSync-1.0.0-2.zip'})

    def test_tag_on_the_release_branch_is_a_release(self):
        with self.assertRaisesRegex(SystemExit, "v1.0.0 isn't on the release branch"):
            self.prepare('refs/tags/v1.0.0')
        self.move_release_branch()
        self.assertEqual(self.prepare('refs/tags/v1.0.0'),
                         {'VERSION': '1.0.0', 'BUILD': '1', 'TAG': 'v1.0.0', 'ASSET': 'BookmarkSync-1.0.0.zip'})
        self.commit('fix: only on main')
        with self.assertRaisesRegex(SystemExit, "v1.0.0 isn't on the release branch"):
            self.prepare('refs/tags/v1.0.0')

    def test_channels_are_independent(self):
        self.move_release_branch()
        self.publish_on_github('beta', 9)
        self.assertEqual(self.prepare('refs/tags/v1.0.0')['BUILD'], '1')
        self.publish_on_github('beta', 0)
        self.publish_on_github('v1.0.0', 9)
        self.assertEqual(self.prepare()['BUILD'], '1')

    def test_draft_of_a_failed_run_is_not_published(self):
        self.move_release_branch()
        self.publish_on_github('v1.0.0', 1, draft=True)
        self.assertEqual(self.prepare('refs/tags/v1.0.0')['TAG'], 'v1.0.0')

    def test_release_must_be_newer_than_the_latest(self):
        self.move_release_branch()
        self.publish_on_github('v0.9.0', 1)
        with self.assertRaisesRegex(SystemExit, 'v0.9.0 already has build 1'):
            self.prepare('refs/tags/v1.0.0')
        for newer in 'v1.0.0', 'v1.0.10':
            self.publish_on_github(newer, 1)
            with self.assertRaisesRegex(SystemExit, f'{newer} is already published'):
                self.prepare('refs/tags/v1.0.0')

    def test_beta_must_be_newer_than_the_last(self):
        for build in 1, 5:
            self.publish_on_github('beta', build)
            with self.assertRaisesRegex(SystemExit, f'beta already has build {build}'):
                self.prepare()

    def test_versions_must_agree(self):
        with self.assertRaisesRegex(SystemExit, 'The tag is v1.0.1'):
            self.prepare('refs/tags/v1.0.1')
        self.set_version('1.1.0')
        with self.assertRaisesRegex(SystemExit, 'extension version 1.0.2 differ'):
            self.prepare()

    # notes

    def notes(self):
        with mock.patch.dict(os.environ, ASSET='BookmarkSync-1.0.0.zip'):
            release.notes()
        return Path('dist/updates/BookmarkSync-1.0.0.md').read_text()

    def test_notes_start_at_the_last_release(self):
        self.assertEqual(self.notes(), '## New\n\n- First\n')
        REAL_RUN('git', 'tag', 'v1.0.0')
        self.commit('docs: explain')
        self.assertEqual(self.notes(), 'Changes under the hood only.\n')
        self.commit('feat(menu)!: add a menu')
        self.commit('fix: keep `beta: x` as it is')
        self.commit('fixture: not a fix')
        REAL_RUN('git', 'tag', 'beta')
        REAL_RUN('git', 'tag', 'v1.0.1')
        self.assertEqual(self.notes(), '## New\n\n- Add a menu\n\n## Fixed\n\n- Keep `beta: x` as it is\n')

    # check-feed

    def test_feed_must_be_signed_and_lead_to_the_archive(self):
        release.UPDATES.mkdir(parents=True)
        (release.UPDATES / 'a.zip').write_bytes(b'1234')
        url = f'https://github.com/{release.REPOSITORY}/releases/download/beta/a.zip'
        with mock.patch.dict(os.environ, TAG='beta', BUILD='7', ASSET='a.zip'):
            release.FEED.write_text(feed(7, url, 4))
            release.check_feed()
            for wrong, message in ((feed(7, url, 4, signature=None), "isn't signed"), (feed(6, url, 4), 'build'),
                                   (feed(7, url + 'x', 4), 'link'), (feed(7, url, 5), 'length')):
                release.FEED.write_text(wrong)
                with self.assertRaisesRegex(SystemExit, message):
                    release.check_feed()

    # publish

    def test_first_beta(self):
        asset = 'BookmarkSync-1.0.0-1.zip'
        self.assertEqual(self.publish('beta', 1, asset), [
            'push --force origin',
            'create beta --prerelease --verify-tag --title Beta: 1.0.0 (1) --notes-file dist/updates/BookmarkSync-1.0.0-1.md',
            f'upload beta dist/updates/{asset} --clobber', 'upload beta dist/updates/appcast.xml --clobber'])

    def test_beta_keeps_only_the_previous_archive(self):
        self.publish_on_github('beta', 10, archives=[f'BookmarkSync-1.0.0-{build}.zip' for build in (10, 8, 9)])
        self.assertEqual([call for call in self.publish('beta', 11) if call.startswith('delete')],
                         [f'delete-asset beta BookmarkSync-1.0.0-{build}.zip --yes' for build in (8, 9)])

    def test_release_is_complete_before_it_is_public(self):
        self.assertEqual(self.publish('v1.0.0', 1), [
            'create v1.0.0 --draft --verify-tag --title Bookmark Sync 1.0.0 --notes-file dist/updates/BookmarkSync-1.0.0.md',
            'upload v1.0.0 dist/updates/BookmarkSync-1.0.0.zip dist/updates/appcast.xml --clobber',
            'edit v1.0.0 --draft=false --latest'])

    def test_published_release_is_never_replaced(self):
        self.publish_on_github('v1.0.0', 1)
        with self.assertRaisesRegex(SystemExit, 'was published while'):
            self.publish('v1.0.0', 1)
        self.assertEqual(self.calls, [])


if __name__ == '__main__':
    unittest.main()
