#!/usr/bin/env bash
# Policy plus real Compose updates, rollback of App data and interrupted-update recovery.
set -euo pipefail
REPO="$(cd "$(dirname "$0")/.." && pwd)"
export SECURITY_TEST_REPO="$REPO"
PYTHONPATH="$REPO/stacks/monitoring/security-monitor:$REPO/tests" python3 -B - <<'PY'
import concurrent.futures
import contextlib
import copy
import datetime
import fcntl
import io
import json
import os
from pathlib import Path
import tempfile
import unittest
import urllib.request
from unittest.mock import patch
import uuid
import parallel_unittest
import updater


def plan():
    return {'local_ref': 'example/app:1.2.0', 'remote_ref': 'example/app:1.2.1',
        'semver_diff': 'patch', 'fixed': {'CVE-1': 'HIGH'}, 'new_severe': [],
        'candidate_id': 'sha256:' + 'f'*64, 'pinned_ref': 'example/app:1.2.1@sha256:' + 'a'*64,
        'verified_at': datetime.datetime.now(datetime.timezone.utc).isoformat()}


class Policy(unittest.TestCase):
    def test_apps_server_uses_its_own_environment_and_timer(self):
        apps = updater.TEMPLATE / 'apps-server'
        self.assertEqual(updater.project_scope(apps), 'apps-server')
        self.assertNotEqual(updater.unit_name(apps), updater.unit_name(updater.TEMPLATE))
        with patch.object(updater, 'command', return_value='value') as command:
            updater.setting(apps, 'APPDATA_ROOT')
        args = command.call_args.args[0]
        self.assertIn(str(updater.TEMPLATE / 'scripts/env_contract.py'), args)
        self.assertIn(str(apps / '.env'), args)
        self.assertEqual(args[args.index('--scope') + 1], 'apps-server')

    def test_unclassified_change_stays_manual(self):
        p = dict(plan(), semver_diff='unknown')
        self.assertEqual(updater.manual_reason(p), 'unclassified version change')

    def test_the_updater_has_no_notification_path(self):
        for name in ('notify', 'flush_notifications', 'notify_outcome'):
            self.assertFalse(hasattr(updater, name), name)

    def test_verified_nonmajor_security_update_is_eligible(self):
        self.assertIsNone(updater.manual_reason(plan()))

    def test_major_is_manual_even_when_security_fix_is_verified(self):
        p = plan()
        p.update(remote_ref='example/app:2.0.0', semver_diff='major')
        self.assertIn('major', updater.manual_reason(p))

    def test_prerelease_unknown_or_regression_is_manual(self):
        for changes in ({'remote_ref': 'example/app:1.3.0-beta1'}, {'semver_diff': None},
                        {'new_severe': ['CVE-new']}, {'candidate_id': None}, {'pinned_ref': None},
                        {'fixed': {}}):
            self.assertIsNotNone(updater.manual_reason(dict(plan(), **changes)))

    def test_stale_verification_is_manual(self):
        p = plan()
        p['verified_at'] = (datetime.datetime.now(datetime.timezone.utc)-datetime.timedelta(days=1)).isoformat()
        self.assertIn('stale', updater.manual_reason(p))

    def test_linuxserver_builds_and_digest_pins_preserve_major(self):
        self.assertEqual(updater.stable_major('nginx:1.31.8-alpine@sha256:abc'), 1)
        self.assertIsNone(updater.stable_major('nginx:alpine'))
        self.assertEqual(updater.stable_major('lscr.io/linuxserver/bazarr:v1.6.2-ls367@sha256:abc'), 1)
        self.assertEqual(updater.stable_major('app:5.2.4_v2.0.15-ls479'), 5)
        self.assertEqual(updater.stable_major('app:6.4.4.10685-ls319'), 6)

    def test_release_supersedes_only_older_or_equal_tagged_pins(self):
        pins = {'services': {
            'qbittorrent': {'image': 'lscr.io/linuxserver/qbittorrent:5.3.0_v2.1.2-ls484@sha256:' + 'a'*64},
            'prowlarr': {'image': 'lscr.io/linuxserver/prowlarr:2.7.0.5723-ls166@sha256:' + 'b'*64},
            'bazarr': {'image': 'lscr.io/linuxserver/bazarr:v1.6.2-ls367@sha256:' + 'c'*64},
            'jackett': {'image': 'lscr.io/linuxserver/jackett@sha256:' + 'd'*64},
            'other': {'image': 'example/fork:9.0.0@sha256:' + 'e'*64}}}
        template = {'qbittorrent': 'lscr.io/linuxserver/qbittorrent:5.2.4_v2.0.15-ls479',
            'prowlarr': 'lscr.io/linuxserver/prowlarr:2.7.0.5723-ls166',
            'bazarr': 'lscr.io/linuxserver/bazarr:v1.6.3-ls370',
            'jackett': 'lscr.io/linuxserver/jackett:v0.24.2788-ls48',
            'other': 'example/app:10.0.0'}
        # Older Template, tagless pin and another repository keep their pins.
        self.assertEqual(updater.superseded_pins(pins, template), ['bazarr', 'prowlarr'])

    def test_backup_lock_prevents_update_before_any_mutation(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            (root/'backup').mkdir()
            host = updater.Host(root, root/'security-monitor', root)
            with (root/'backup/run.lock').open('a') as lock:
                fcntl.flock(lock, fcntl.LOCK_EX)
                with patch.object(host, '_apply') as apply:
                    with self.assertRaises(BlockingIOError):
                        host.apply('app', plan())
                apply.assert_not_called()


class Run(unittest.TestCase):
    """updater.run with a stand-in Host: results decide the exit code and nothing is sent."""

    def execute(self, result=None, *, pending=None):
        calls = []
        with tempfile.TemporaryDirectory() as directory, contextlib.redirect_stdout(io.StringIO()) as output:
            repo = Path(directory) / 'repo'
            repo.mkdir()
            appdata = Path(directory) / 'appdata'
            state = appdata / 'security-monitor'
            (state / 'comparisons').mkdir(parents=True)
            transaction = {'id': 'tx1', 'service': 'app'}
            if pending:
                (state / 'active-update.json').write_text(json.dumps(transaction))
            else:
                p = dict(plan(), names=['app'], local_id='sha256:' + '1' * 64)
                (state / 'comparisons' / 'app.json').write_text(json.dumps(p))
            settings = {'SECURITY_AUTO_UPDATE': 'on', 'MONITOR_NAME': 'Test', 'APPDATA_ROOT': str(appdata)}

            class FakeHost:
                def __init__(self, repo, state, appdata):
                    self.pending = state / 'active-update.json'
                    self.transactions = state / 'transactions'
                    self.transactions.mkdir()
                def inspect(self, name):
                    return {'Image': 'sha256:' + '1' * 64, 'Config': {'Labels': {
                        'com.docker.compose.service': 'app',
                        'com.docker.compose.project.working_dir': str(repo)}}}
                def eligibility(self, service, plan):
                    return None
                def apply(self, service, plan):
                    if result.startswith('raise'):
                        raise RuntimeError('boom')
                    return result
                def rollback(self, transaction):
                    calls.append(('rollback', transaction['service']))
                    self.pending.unlink()

            env = {'TELEGRAM_BOT_TOKEN': 'token', 'TELEGRAM_CHAT_ID': '1'}
            with patch.dict(os.environ, env), \
                    patch.object(urllib.request, 'urlopen', side_effect=AssertionError('network')) as network, \
                    patch.object(updater, 'command', side_effect=AssertionError('command')) as command, \
                    patch.object(updater, 'setting', side_effect=lambda repo, name: settings[name]), \
                    patch.object(updater, 'Host', FakeHost):
                code = updater.run(repo, scan=False)
            network.assert_not_called()
            command.assert_not_called()
            self.assertEqual([path.name for path in state.glob('*notifications*')], [])
        return code, output.getvalue(), calls

    def test_an_applied_update_exits_zero_and_prints_its_result(self):
        code, output, _ = self.execute('updated: verified')
        self.assertEqual(code, 0)
        self.assertIn('updated: verified', output)

    def test_a_rollback_exits_one_and_prints_its_result(self):
        code, output, _ = self.execute('rollback: failed healthcheck')
        self.assertEqual(code, 1)
        self.assertIn('rollback: failed healthcheck', output)

    def test_an_error_exits_one_and_prints_its_result(self):
        code, output, _ = self.execute('ERROR: update failed')
        self.assertEqual(code, 1)
        self.assertIn('ERROR: update failed', output)

    def test_a_manual_result_exits_zero(self):
        code, output, _ = self.execute('manual: unclassified version change')
        self.assertEqual(code, 0)
        self.assertIn('manual: unclassified version change', output)

    def test_a_pending_update_is_rolled_back_and_the_recovery_stays_on_the_output(self):
        code, output, calls = self.execute(pending=True)
        self.assertEqual(code, 0)
        self.assertEqual(calls, [('rollback', 'app')])
        self.assertIn('app', output)


class ComposeTransactions(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.workspace = tempfile.TemporaryDirectory(prefix='.security-update-test-', dir=os.environ['SECURITY_TEST_REPO'])
        cls.root = Path(cls.workspace.name)
        cls.prefix = 'media-stack-security-test-' + uuid.uuid4().hex[:12]
        cls.images = {mode: cls.prefix + ':' + mode for mode in ('old', 'good', 'bad')}
        (cls.root/'.dockerignore').write_text('*\n!Dockerfile\n!entrypoint.sh\n')
        (cls.root/'entrypoint.sh').write_text('''#!/bin/sh
mkdir -p /config
case "$MODE" in
 old) test -f /config/data || echo original > /config/data ;;
 good) echo upgraded > /config/data ;;
 bad) echo corrupted > /config/data ;;
esac
exec sleep 600
''')
        (cls.root/'Dockerfile').write_text('''FROM alpine:3.24
ARG MODE
ENV MODE=$MODE
COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh
# PID 1 ignores SIGTERM here; do not spend Docker's 10 s grace period on every stop.
STOPSIGNAL SIGKILL
HEALTHCHECK --interval=500ms --timeout=10s --retries=1 CMD test "$MODE" != bad
ENTRYPOINT ["/entrypoint.sh"]
''')
        try:
            with concurrent.futures.ThreadPoolExecutor() as pool:
                list(pool.map(lambda item: updater.command(['docker','build','-q','--build-arg','MODE='+item[0],
                                                            '-t',item[1],str(cls.root)]), cls.images.items()))
        except Exception:
            cls.tearDownClass()
            raise

    @classmethod
    def tearDownClass(cls):
        for ref in cls.images.values():
            try: updater.command(['docker','image','rm',ref])
            except Exception: pass
        cls.workspace.cleanup()

    def setUp(self):
        self.project = self.root/uuid.uuid4().hex
        self.project.mkdir()
        self.appdata = self.project/'appdata'
        (self.appdata/'app').mkdir(parents=True)
        self.state = self.appdata/'security-monitor'
        self.state.mkdir()
        self.pins = self.state/'images.compose.json'
        self.pins.write_text(json.dumps({'services':{}}))
        (self.project/'.env').write_text('COMPOSE_FILE=compose.yaml:'+str(self.pins)+'\n')
        model = {'name': self.prefix+'-'+self.project.name[:8], 'services': {'app': {
            'image': self.images['old'], 'volumes': [str(self.appdata/'app')+':/config']}}}
        (self.project/'compose.yaml').write_text(json.dumps(model))
        self.host = updater.Host(self.project,self.state,self.appdata,timeout=60,stable=0.2)
        self.host.compose('up','-d')
        self.old_id = self.host.inspect(self.images['old'])['Id']
        self.assertTrue(self.host.healthy('app',self.old_id))
        real_command = updater.command
        def local_images(argv, **kwargs):
            # These scratch candidates are locally built fixtures, not registry images.
            if argv[:2] == ['docker','pull']: return ''
            # Other tests' containers come and go while this one lists them.
            if argv == ['docker','ps','-q']: argv = argv + ['--filter','name='+model['name']]
            return real_command(argv, **kwargs)
        self.mock = patch.object(updater,'command',side_effect=local_images)
        self.mock.start()
        self.addCleanup(self.mock.stop)
        self.addCleanup(self.host.compose,'down','--remove-orphans')

    def candidate(self, mode):
        return {'local_id':self.old_id,'platform':'linux/amd64','pinned_ref':self.images[mode],
                'candidate_id':self.host.inspect(self.images[mode])['Id']}

    def test_healthy_update_survives_another_compose_up(self):
        p = self.candidate('good')
        p.update(local_ref='example/app:1.0', remote_ref='example/app:1.1',
                 fixed={'CVE-2026-1': 'HIGH'})
        self.assertIsNone(self.host.eligibility('app',p))
        self.assertIn('actualizada',self.host.apply('app',p))
        self.assertEqual(self.host.container('app')['Image'],p['candidate_id'])
        self.assertEqual((self.appdata/'app/data').read_text().strip(),'upgraded')
        self.host.compose('up','-d')
        self.assertEqual(self.host.container('app')['Image'],p['candidate_id'])
        self.assertFalse(self.host.pending.exists())
        reason = json.loads(self.pins.read_text())['services']['app'][updater.PIN_REASON]
        self.assertEqual((reason['from'], reason['to'], reason['fixed']),
                         ('example/app:1.0', 'example/app:1.1', {'CVE-2026-1': 'HIGH'}))

    def test_installer_pin_order_overrides_relay_and_is_idempotent(self):
        override = self.project/'relay.json'
        override.write_text(json.dumps({'services': {'app': {'image': self.images['old']}}}))
        files = 'compose.yaml:' + str(self.pins) + ':' + str(override)
        ordered = updater.pin_files(files, self.pins)
        self.assertEqual(updater.pin_files(ordered, self.pins), ordered)
        (self.project/'.env').write_text('COMPOSE_FILE=' + ordered + '\n')
        candidate = self.candidate('good')
        self.assertIn('actualizada', self.host.apply('app', candidate))
        self.host.compose('up','-d')
        self.assertEqual(self.host.container('app')['Image'], candidate['candidate_id'])

    def test_failed_health_restores_original_image_and_app_data(self):
        p = self.candidate('bad')
        self.assertIn('rollback',self.host.apply('app',p))
        self.assertEqual(self.host.container('app')['Image'],self.old_id)
        self.assertEqual((self.appdata/'app/data').read_text().strip(),'original')
        self.assertFalse(self.host.pending.exists())
        failed = list(self.host.transactions.glob('*/failed-data-*/data'))
        self.assertEqual(failed[0].read_text().strip(),'corrupted')
        self.host.compose('up','-d')
        self.assertEqual(self.host.container('app')['Image'],self.old_id)

    def test_interrupted_deployment_recovers_from_persistent_journal(self):
        with patch.object(self.host,'healthy',side_effect=KeyboardInterrupt):
            with self.assertRaises(KeyboardInterrupt):
                self.host.apply('app',self.candidate('good'))
        self.assertTrue(self.host.pending.exists())
        transaction = json.loads(self.host.pending.read_text())
        self.assertIn('rollback',self.host.rollback(transaction))
        self.assertEqual(self.host.container('app')['Image'],self.old_id)
        self.assertEqual((self.appdata/'app/data').read_text().strip(),'original')
        self.assertFalse(self.host.pending.exists())


parallel_unittest.main(ComposeTransactions, workers=4)
PY
