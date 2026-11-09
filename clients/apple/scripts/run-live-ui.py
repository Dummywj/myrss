#!/usr/bin/env python3
"""Headless live UI verification; credentials stay in environment and secure input."""
import json, os, pathlib, plistlib, shutil, subprocess, sys
credential = pathlib.Path.home() / 'Library/Containers/app.myrss.client/Data/Library/Application Support/MyRSS/credentials.json'
token = json.loads(credential.read_text())['token']
simulator = os.environ.get('MYRSS_SIMULATOR_UDID', 'C52EAB40-FFC8-4B53-A745-E24A8C64F8A9')
derived = pathlib.Path('/tmp/headless-verify/live-dd')
derived.mkdir(parents=True, exist_ok=True)
destination = f'platform=iOS Simulator,id={simulator}'

def run(cmd):
    with subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True) as process:
        for line in process.stdout:
            # Defense in depth: never forward credential-bearing output.
            sys.stdout.write(line.replace(token, '<redacted>'))
            sys.stdout.flush()
        return process.wait()

build = ['xcodebuild', '-project', 'clients/apple/MyRSS.xcodeproj', '-scheme', 'MyRSS', '-destination', destination,
         '-derivedDataPath', str(derived), 'CODE_SIGNING_ALLOWED=YES', 'CODE_SIGN_IDENTITY=-', 'build-for-testing']
status = run(build)
if status:
    sys.exit(status)

xctestruns = list((derived / 'Build/Products').glob('*.xctestrun'))
if len(xctestruns) != 1:
    raise SystemExit(f'expected one xctestrun, found {len(xctestruns)}')
xctestrun = xctestruns[0]
with xctestrun.open('rb') as stream:
    spec = plistlib.load(stream)
for name, target in spec.items():
    if name.startswith('__') or not isinstance(target, dict):
        continue
    for key in ('EnvironmentVariables', 'TestingEnvironmentVariables', 'UITargetAppEnvironmentVariables'):
        target.setdefault(key, {})['TEST_RUNNER_MYRSS_LIVE_TOKEN'] = token
with xctestrun.open('wb') as stream:
    plistlib.dump(spec, stream, fmt=plistlib.FMT_BINARY)

test = ['xcodebuild', 'test-without-building', '-xctestrun', str(xctestrun), '-destination', destination,
        '-resultBundlePath', sys.argv[1], '-parallel-testing-enabled', 'NO'] + sys.argv[2:]
result = pathlib.Path(sys.argv[1])
if result.is_dir():
    shutil.rmtree(result)
elif result.exists():
    result.unlink()
try:
    sys.exit(run(test))
finally:
    xctestrun.unlink(missing_ok=True)
