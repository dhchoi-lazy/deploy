#!/usr/bin/env python3
"""Real Docker regression: readiness, draining, repeat deploy, failed cutover rollback.
Run on Linux with Docker, compose, curl and flock; uses isolated ports and names.
"""
import concurrent.futures, json, os, pathlib, subprocess, tempfile, threading, time, urllib.request

root = pathlib.Path(__file__).resolve().parents[1]
work = pathlib.Path(tempfile.mkdtemp(prefix='blue-green-proof-'))
name = 'zdt-proof'
base = dict(os.environ, APP_NAME=name, APP_DIR=str(work), PORT='13160', BLUE_PORT='13161', GREEN_PORT='13162', HEALTH_PATH='/login', HEALTH_ATTEMPTS='3', DRAIN_SECONDS='30', IMAGE_TAG='v1')
def run(args, env=base, check=True):
    return subprocess.run(args, cwd=work, env=env, check=check, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
def request(path='/login', port=13160):
    with urllib.request.urlopen(f'http://127.0.0.1:{port}{path}', timeout=20) as result:
        return result.read().decode()
def deploy(version):
    return run(['bash', str(root/'blue-green/deploy.sh')], dict(base, IMAGE_TAG=version), check=False)
(work/'.env').write_text('')
(work/'server.js').write_text('''const http=require('http'); const fs=require('fs');
process.on('SIGTERM',()=>process.exit(0));
const version=fs.readFileSync('/version','utf8').trim();
setTimeout(()=>http.createServer((req,res)=>{
 if(version==='bad' || (version==='rollback' && req.headers['x-forwarded-host'])) res.statusCode=503;
 setTimeout(()=>res.end(version), req.url==='/slow' ? 8000 : 0);
}).listen(+process.env.PORT,'0.0.0.0'), 3000);
''')
(work/'Dockerfile').write_text('FROM node:22-alpine\nCOPY server.js /server.js\nARG VERSION\nRUN echo "$VERSION" > /version\nCMD ["node", "/server.js"]\n')
(work/'compose.yaml').write_text('''services:
  app:
    image: zdt-proof:${IMAGE_TAG}
    pull_policy: never
    container_name: ${APP_CONTAINER_NAME:-zdt-proof-app}
    network_mode: host
    environment:
      PORT: ${APP_PORT:-13161}
''')
failures=[]; samples=[]; stop=threading.Event()
def probe():
    while not stop.is_set():
        try: samples.append(request())
        except Exception as error: failures.append(str(error))
        time.sleep(.05)
try:
    for version in ['v1','v2','bad','rollback']:
        run(['docker','build','-q','--build-arg',f'VERSION={version}','-t',f'zdt-proof:{version}',str(work)])
    run(['docker','compose','-p',name,'up','-d'])
    time.sleep(4)
    run(['bash',str(root/'blue-green/deploy.sh'),'bootstrap'])
    assert request()=='v1'
    thread=threading.Thread(target=probe); thread.start()
    with concurrent.futures.ThreadPoolExecutor() as pool:
        slow=pool.submit(request,'/slow')
        time.sleep(.5)
        result=deploy('v2')
        assert result.returncode==0, result.stdout
        assert slow.result()=='v1', 'in-flight request lost at cutover'
    assert request()=='v2'
    result=deploy('bad')
    assert result.returncode!=0 and request()=='v2', result.stdout
    # An unhealthy candidate must never receive production traffic.
    assert not failures, failures
    stop.set(); thread.join()
    # Intentionally fail after routing, then prove old slot is restored.
    result=deploy('rollback')
    assert result.returncode!=0, result.stdout
    time.sleep(2)
    assert request()=='v2', result.stdout
    result=deploy('v1')
    assert result.returncode==0 and request()=='v1', result.stdout
    print(json.dumps({'status':'passed','continuous_requests':len(samples),'failed_requests':len(failures),'in_flight_request':'completed on original slot','unhealthy_candidate':'old slot kept','failed_cutover':'rolled back','repeat_deploy':'passed'}))
finally:
    stop.set()
    if 'thread' in globals(): thread.join()
    for suffix in ['gateway','app','green']:
        run(['docker','rm','-f',f'{name}-{suffix}'],check=False)
    for version in ['v1','v2','bad','rollback']:
        run(['docker','image','rm',f'zdt-proof:{version}'],check=False)
