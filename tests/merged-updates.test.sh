#!/usr/bin/env bash
# Real Git + Docker: major rollout, role selection, App data recovery and crash journal.
set -euo pipefail
REPO="$(cd "$(dirname "$0")/.." && pwd)"
export MERGED_TEST_ROOT="$REPO"
PYTHONPATH="$REPO/tests" python3 -B - <<'PY'
import concurrent.futures,contextlib,copy,fcntl,importlib.util,io,json,os,shutil,subprocess,tempfile,unittest,urllib.error,urllib.request,uuid,textwrap
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch
import parallel_unittest
ROOT=Path(os.environ['MERGED_TEST_ROOT'])
spec=importlib.util.spec_from_file_location('merged',ROOT/'scripts/merged_updates.py')
m=importlib.util.module_from_spec(spec);spec.loader.exec_module(m)

class Planning(unittest.TestCase):
 def test_failed_candidates_do_not_reenable_each_other(self):
  with tempfile.TemporaryDirectory() as directory:
   state = Path(directory)
   deployment = m.Deployment.__new__(m.Deployment)
   deployment.appdata = deployment.state = state
   deployment.installed = state / 'installed.json'
   deployment.installed.write_text(json.dumps({'release': 'v1.0.0'}))
   deployment.journal = state / 'pending.json'
   deployment.host = SimpleNamespace(state=state, pending=state / 'security-pending.json')
   deployment.git = Mock(return_value='')
   deployment.manifest = Mock(return_value=True)
   deployment.configuration_key = Mock(return_value='original')
   deployment.apply = Mock(side_effect=RuntimeError('deployment failed'))
   deployment.initialize = Mock(return_value=['v1.0.0', 'v2.0.0', 'v3.0.0'])
   (state / 'failed-release.json').write_text(json.dumps({
    'release': 'v2.0.0', 'configuration': 'original',
   }))

   with self.assertRaises(RuntimeError):
    deployment.run()
   deployment.apply.assert_called_once_with('v3.0.0')
   deployment.apply.reset_mock()
   deployment.run()
   deployment.apply.assert_not_called()

   deployment.initialize.return_value.append('v4.0.0')
   with self.assertRaises(RuntimeError):
    deployment.run()
   deployment.apply.assert_called_once_with('v4.0.0')
   deployment.apply.reset_mock()
   deployment.configuration_key.return_value = 'changed'
   with self.assertRaises(RuntimeError):
    deployment.run()
   deployment.apply.assert_called_once_with('v2.0.0')

 def test_namespaces_follow_the_changed_gateway(self):
  before={'vpn':{'definition':{'image':'a'}},'arr':{'definition':{'network_mode':'service:vpn'}},'jellyfin':{'definition':{'image':'j'}}}
  after=copy.deepcopy(before);after['vpn']['definition']['image']='b'
  self.assertEqual(m.changed_services(before,after),['arr','vpn'])
 def test_apps_only_see_their_project_and_profiles(self):
  model={'services':{'seerr':{'image':'app','restart':'unless-stopped'},'worker':{'profiles':['worker'],'restart':'always'},'wire':{'image':'wire','restart':'no'}}}
  self.assertEqual(set(m.signatures(model,ROOT,set())),{'seerr'})
 def test_prereleases_and_drafts_are_not_merge_targets(self):
  self.assertEqual(m.stable_releases([{'tag_name':t,'draft':d,'prerelease':p} for t,d,p in [('v2.0.0',False,False),('v1.1.0',False,False),('v3.0.0',True,False),('v3.0.0-rc1',False,True)]]),['v1.1.0','v2.0.0'])

class Entrypoint(unittest.TestCase):
 def run_main(self,error):
  out,err=io.StringIO(),io.StringIO()
  with patch.object(m,'main',side_effect=error),contextlib.redirect_stdout(out),contextlib.redirect_stderr(err):
   return m.entrypoint(),out.getvalue(),err.getvalue()
 def test_lock_contention_is_a_skipped_cycle_not_a_failure(self):
  code,out,err=self.run_main(BlockingIOError())
  self.assertEqual((code,err),(0,''))
  self.assertIn('retrying next cycle',out)
 def test_real_failures_still_fail_the_unit(self):
  code,out,err=self.run_main(RuntimeError('Release healthcheck failed: app'))
  self.assertEqual(code,1)
  self.assertIn('Release healthcheck failed: app',err)
  self.assertEqual(self.run_main(ValueError('secret'))[2].count('secret'),0)

class GithubRetry(unittest.TestCase):
 def http(self,code):
  return urllib.error.HTTPError('https://api.github.com/x',code,'x',{},None)
 def reply(self,payload):
  response=io.BytesIO(json.dumps(payload).encode())
  return contextlib.closing(response)
 def fetch(self,*outcomes):
  with patch.object(m.urllib.request,'urlopen',side_effect=list(outcomes)) as opened,patch.object(m.time,'sleep') as slept:
   try:return m.fetch_json('https://api.github.com/x'),opened.call_count,slept.call_count
   except RuntimeError as error:return str(error),opened.call_count,slept.call_count
 def test_a_transient_server_error_is_retried(self):
  self.assertEqual(self.fetch(self.http(502),self.reply([1])),([1],2,1))
 def test_a_network_failure_is_retried_until_it_recovers(self):
  self.assertEqual(self.fetch(urllib.error.URLError('down'),TimeoutError(),self.reply([2])),([2],3,2))
 def test_persistent_failure_reports_the_status_after_all_attempts(self):
  self.assertEqual(self.fetch(self.http(503),self.http(503),self.http(503)),('GitHub API answered HTTP 503 after 3 attempts',3,2))
 def test_client_errors_fail_at_once_with_their_status(self):
  self.assertEqual(self.fetch(self.http(403)),('GitHub API answered HTTP 403',1,0))

class Workflow(unittest.TestCase):
 def test_gate_requires_a_green_ci_run_on_this_commit(self):
  source=(ROOT/'.github/workflows/auto-release.yml').read_text()
  gate=source.split('      - name: Require a green CI run on this commit',1)[1].split('        run: |',1)[1].split('      - name:',1)[0]
  gate=textwrap.dedent(gate)
  with tempfile.TemporaryDirectory() as d:
   folder=Path(d)
   (folder/'git').write_text('#!/bin/sh\ncase "$1" in describe) exit 1;; rev-parse) echo "$HEAD_SHA";; esac\n')
   (folder/'gh').write_text('#!/bin/sh\necho "$FAKE_COUNT"\n')
   (folder/'git').chmod(0o755);(folder/'gh').chmod(0o755)
   env=os.environ|{'PATH':d+':'+os.environ['PATH'],'HEAD_SHA':'b'*40,'FAKE_COUNT':'1','GITHUB_OUTPUT':d+'/output','GITHUB_REPOSITORY':'alberba/media-stack'}
   subprocess.run(['bash','-e','-c',gate],env=env,check=True,stdout=subprocess.DEVNULL)
   self.assertIn('ready=true',(folder/'output').read_text())
   env['FAKE_COUNT']='0'
   (folder/'output').write_text('')
   subprocess.run(['bash','-e','-c',gate],env=env,check=True,stdout=subprocess.DEVNULL)
   self.assertIn('ready=false',(folder/'output').read_text())

class Deployment(unittest.TestCase):
 @classmethod
 def setUpClass(cls):
  cls.temp=tempfile.TemporaryDirectory(prefix='merged-tests-');cls.work=Path(cls.temp.name)
  cls.prefix='merged-test-'+uuid.uuid4().hex[:8]
  (cls.work/'entry.sh').write_text('''#!/bin/sh
mkdir -p /config
case "$MODE" in
old) test -f /config/data || echo original > /config/data ;;
good) echo upgraded > /config/data ;;
bad) echo corrupt > /config/data ;;
esac
exec sleep 600
''')
  (cls.work/'Dockerfile').write_text('''FROM alpine:3.24
ARG MODE
ENV MODE=$MODE
COPY entry.sh /entry.sh
RUN chmod +x /entry.sh
# PID 1 ignores SIGTERM here; do not spend Docker's 10 s grace period on every stop.
STOPSIGNAL SIGKILL
HEALTHCHECK --interval=500ms --timeout=10s --retries=1 CMD test "$MODE" != bad
ENTRYPOINT ["/entry.sh"]
''')
  cls.images={mode:cls.prefix+':'+mode for mode in ['old','good','bad']}
  with concurrent.futures.ThreadPoolExecutor() as pool:
   list(pool.map(lambda item:subprocess.run(['docker','build','-q','--build-arg','MODE='+item[0],'-t',item[1],str(cls.work)],check=True,stdout=subprocess.DEVNULL),cls.images.items()))
 @classmethod
 def tearDownClass(cls):
  subprocess.run(['docker','image','rm',*cls.images.values()],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
  cls.temp.cleanup()
 def git(self,*args):
  return subprocess.check_output(['git',*args],cwd=self.root,text=True,stderr=subprocess.DEVNULL).strip()
 def setUp(self):
  self.root=self.work/uuid.uuid4().hex;self.root.mkdir();(self.root/'scripts').mkdir();(self.root/'env').mkdir();(self.root/'docs/releases').mkdir(parents=True)
  (self.root/'scripts/verify.sh').write_text('#!/bin/sh\nexit 0\n')
  shutil.copy(ROOT/'scripts/env_contract.py',self.root/'scripts/env_contract.py');shutil.copy(ROOT/'env/catalog.json',self.root/'env/catalog.json')
  (self.root/'.gitignore').write_text('.env\nappdata/\n')
  self.data=self.root/'appdata';(self.data/'app').mkdir(parents=True);(self.data/'other').mkdir()
  env=subprocess.check_output(['python3',str(ROOT/'scripts/env_contract.py'),'fixture'],text=True)
  env=env.replace('APPDATA_ROOT=/opt/media-stack/appdata','APPDATA_ROOT='+str(self.data))
  (self.root/'.env').write_text(env)
  self.name=self.prefix+'-'+self.root.name[:8]
  (self.root/'apps-server').mkdir()
  appsdata=self.data/'apps';(appsdata/'app').mkdir(parents=True)
  appsenv=subprocess.check_output(['python3',str(ROOT/'scripts/env_contract.py'),'fixture','--scope','apps-server'],text=True).replace('APPDATA_ROOT=/opt/media-stack-apps/appdata','APPDATA_ROOT='+str(appsdata))
  (self.root/'apps-server/.env').write_text(appsenv)
  (self.root/'apps-server/compose.yaml').write_text(json.dumps({'name':self.name+'-apps','services':{'app':{'image':self.images['old'],'restart':'unless-stopped','stop_grace_period':'1s','volumes':[str(appsdata/'app')+':/config']}}}))
  self.model={'name':self.name,'services':{name:{'image':self.images['old'],'restart':'unless-stopped','stop_grace_period':'1s','volumes':[str(self.data/name)+':/config']} for name in ['app','other']}}
  (self.root/'compose.yaml').write_text(json.dumps(self.model));self.git('init','-q','-b','main');self.git('config','user.email','test@example.invalid');self.git('config','user.name','Test');self.git('config','core.hooksPath','/dev/null');self.git('add','.');self.git('commit','-qm','initial');self.git('tag','v1.0.0')
  self.old=self.git('rev-parse','HEAD')
  self.target=copy.deepcopy(self.model)
  self.target['services']['app']['image']=self.images['good'];(self.root/'compose.yaml').write_text(json.dumps(self.target));self.git('add','.');self.git('commit','-qm','major app upgrade');self.git('tag','v2.0.0')
  self.target['services']['app']['image']=self.images['bad'];(self.root/'compose.yaml').write_text(json.dumps(self.target));self.git('add','.');self.git('commit','-qm','failed app upgrade');self.git('tag','v3.0.0');self.git('checkout','-q','v1.0.0')
  self.up=m.Deployment(self.root);self.up.timeout=60;self.up.poll=.2
  self.up.host.stable=.1
  m.updater.atomic_json(self.up.installed,{'release':'v1.0.0','commit':self.old})
  # The Operator's Telegram settings are present: no deployment may use them.
  env=patch.dict(os.environ,{'TELEGRAM_BOT_TOKEN':'token','TELEGRAM_CHAT_ID':'1'});env.start();self.addCleanup(env.stop)
  self.requests=[];real_urlopen=urllib.request.urlopen
  def recording(request,*args,**kwargs):
   self.requests.append(getattr(request,'full_url',request));return real_urlopen(request,*args,**kwargs)
  opener=patch.object(urllib.request,'urlopen',side_effect=recording);opener.start();self.addCleanup(opener.stop)
  self.addCleanup(lambda:self.assertEqual([url for url in self.requests if 'telegram' in url],[]))
  self.scope=patch.object(m.updater,'TEMPLATE',self.root);self.scope.start();self.addCleanup(self.scope.stop)
  self.up.compose('up','-d');self.up.check(['app','other'])
  self.other=self.up.host.container('other')['Id']
  real=self.up.compose
  def fixtures(*args):
   if args and args[0]=='pull':return ''
   return real(*args)
  self.puller=patch.object(self.up,'compose',side_effect=fixtures);self.puller.start();self.addCleanup(self.puller.stop)
  self.addCleanup(lambda: real('down','--remove-orphans','--timeout','1'))
 def test_a_deployment_has_no_notification_transport(self):
  self.assertFalse(hasattr(self.up,'notify'))
 def test_approved_major_only_recreates_affected_app(self):
  self.up.apply('v2.0.0')
  self.assertFalse((self.up.state/'notifications.json').exists())
  self.assertEqual(self.git('rev-parse','HEAD'),self.git('rev-parse','v2.0.0'))
  self.assertEqual((self.data/'app/data').read_text().strip(),'upgraded')
  self.assertEqual(self.up.host.container('other')['Id'],self.other)
  self.up.compose('up','-d')
  self.assertEqual(self.up.host.container('app')['Image'],self.up.host.inspect(self.images['good'])['Id'])
 def test_failed_major_restores_database_and_code(self):
  # The broken release never turns healthy and uses all its time; the recovery gets the usual.
  real=self.up.check;limits=[3,self.up.timeout]
  def check(services):
   if limits:self.up.timeout=limits.pop(0)
   return real(services)
  checker=patch.object(self.up,'check',side_effect=check);checker.start();self.addCleanup(checker.stop)
  errors=io.StringIO()
  with contextlib.redirect_stderr(errors),self.assertRaises(RuntimeError):self.up.apply('v3.0.0')
  self.assertIn('v3.0.0',errors.getvalue())
  self.assertFalse((self.up.state/'notifications.json').exists())
  self.assertEqual(self.git('rev-parse','HEAD'),self.old)
  self.assertEqual((self.data/'app/data').read_text().strip(),'original')
  self.assertFalse(self.up.journal.exists())
  self.assertEqual(self.up.host.container('other')['Id'],self.other)
 def test_interrupted_deploy_is_recoverable_from_disk(self):
  with patch.object(self.up,'check',side_effect=KeyboardInterrupt):
   with self.assertRaises(KeyboardInterrupt):self.up.apply('v2.0.0')
  self.assertTrue(self.up.journal.exists())
  self.up.restore(json.loads(self.up.journal.read_text()))
  self.assertEqual((self.data/'app/data').read_text().strip(),'original')
  self.assertEqual(self.git('rev-parse','HEAD'),self.old)
 def test_documentation_release_does_not_restart_apps(self):
  (self.root/'docs/info.md').write_text('docs');self.git('add','.');self.git('commit','-qm','docs');self.git('tag','v1.0.1');self.git('checkout','-q','v1.0.0')
  old=self.up.host.container('app')['Id'];self.up.apply('v1.0.1')
  self.assertEqual(self.up.host.container('app')['Id'],old)
  self.assertEqual(self.up.host.container('other')['Id'],self.other)
 def test_instance_only_release_does_not_restart_apps_server(self):
  apps=m.Deployment(self.root,True);apps.timeout=60;apps.poll=.2
  apps.compose('up','-d');self.addCleanup(apps.compose,'down','--remove-orphans');apps.check(['app'])
  old=apps.host.container('app')['Id']
  m.updater.atomic_json(apps.installed,{'release':'v1.0.0','commit':self.old})
  apps.apply('v2.0.0')
  self.assertFalse((apps.state/'notifications.json').exists())
  self.assertEqual(apps.host.container('app')['Id'],old)
 def test_equivalent_image_tag_does_not_restart_apps(self):
  alias=self.images['old']+'-alias'
  subprocess.run(['docker','tag',self.images['old'],alias],check=True)
  self.addCleanup(lambda:subprocess.run(['docker','image','rm',alias],stdout=subprocess.DEVNULL))
  target=copy.deepcopy(self.model);target['services']['app']['image']=alias
  (self.root/'compose.yaml').write_text(json.dumps(target));self.git('add','.');self.git('commit','-qm','equivalent alias');self.git('tag','v1.0.1');self.git('checkout','-q','v1.0.0')
  before=self.up.host.container('app')['Id'];self.up.apply('v1.0.1')
  self.assertEqual(self.up.host.container('app')['Id'],before)
 def test_failed_download_never_stops_the_running_app(self):
  before=self.up.host.container('app')['Id']
  real=self.up.compose
  def unavailable(*args):
   if args and args[0]=='pull':raise RuntimeError('registry unavailable')
   return real(*args)
  with patch.object(self.up,'compose',side_effect=unavailable):
   with self.assertRaises(RuntimeError):self.up.apply('v2.0.0')
  self.assertEqual(self.up.host.container('app')['Id'],before)
  self.assertEqual(self.git('rev-parse','HEAD'),self.old)
 def test_configuration_change_retries_a_blocked_release(self):
  real_git=self.up.git
  def git(*args):
   return '' if args and args[0]=='fetch' else real_git(*args)
  with patch.object(self.up,'git',side_effect=git), patch.object(self.up,'releases',return_value=['v1.0.0','v2.0.0']), patch.object(self.up,'manifest',return_value={'schema':1}):
   before=self.up.host.container('app')['Id']
   with patch.object(self.up.contract,'validate',return_value=False):
    with self.assertRaises(RuntimeError):self.up.run()
   self.assertEqual(self.up.host.container('app')['Id'],before)
   self.up.run()
   self.assertEqual(self.up.host.container('app')['Id'],before)
   with (self.root/'.env').open('a') as env:env.write('OPERATOR_EXTENSION=ready\n')
   self.up.run()
   self.assertEqual(json.loads(self.up.installed.read_text())['release'],'v2.0.0')
 def test_security_cycle_lock_blocks_release_before_mutation(self):
  with (self.up.host.state/'update.lock').open('a') as lock:
   fcntl.flock(lock,fcntl.LOCK_EX)
   with self.assertRaises(BlockingIOError):self.up.run()
  self.assertEqual(self.git('rev-parse','HEAD'),self.old)

parallel_unittest.main(Deployment,workers=10)
PY
