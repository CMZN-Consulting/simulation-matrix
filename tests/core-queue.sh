#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
exec python3 - << 'PY'
import fcntl, json, os, signal, subprocess, sys, tempfile, time
from pathlib import Path

ROOT = Path.cwd()
QUEUE = ROOT / 'scripts/core-queue.sh'
processes = []
checks = 0
began = time.monotonic()


def check(ok, label):
    global checks
    if not ok:
        raise AssertionError(label)
    checks += 1


def wait(test, label):
    end = time.monotonic() + 3
    while time.monotonic() < end:
        if test():
            return
        time.sleep(0.02)
    extra = fake_error.read_text() if 'fake_error' in globals() and fake_error.exists() else ''
    raise AssertionError(label + '\n' + extra)


with tempfile.TemporaryDirectory(prefix='matrix-queue-') as directory:
    base = Path(directory)
    row, cell = base / 'repo/jobs/row-0', base / 'simulation-matrix-data/cells/processor-0'
    log = base / 'calls.jsonl'
    fake_error = base / 'fake-error.txt'
    model = base / 'standin.py'
    subject = base / 'subject.md'
    subject.write_text('stand-in subject\n')
    model.write_text("""import json, os, signal, subprocess, sys, time
from pathlib import Path
job = os.environ['MATRIX_JOB_ID']
number = os.environ['MATRIX_ATTEMPT']
core = os.environ['MATRIX_CORE']
body = Path(os.environ['MATRIX_JOB']).read_text()
values = json.loads(os.environ['MATRIX_PROMPT'].rsplit('\\n', 1)[1])
assert values == dict(job=os.environ['MATRIX_JOB'], subject=os.environ['MATRIX_SUBJECT'], draft=os.environ['MATRIX_DRAFT'], core=core, attempt=int(number), job_id=job)
assert not Path('result.json').exists()
assert not Path('.draft.md').exists()
assert len(json.loads(os.environ['MATRIX_INSTRUCTIONS'])) == 2
with open(sys.argv[1], 'a') as log:
    log.write(json.dumps([job, number, core]) + '\\n')
if 'term-grace' in body:
    def finish_after_term(signum, frame):
        time.sleep(0.8)
        print(json.dumps({'type': 'result', 'subtype': 'success', 'is_error': False, 'total_cost_usd': 0.125}), flush=True)
        sys.exit(0)
    signal.signal(signal.SIGTERM, finish_after_term)
    Path('.term-ready').write_text('ready')
    while True:
        time.sleep(0.05)
if 'delay' in body and number == '1':
    time.sleep(2)
if 'fail' in body:
    sys.exit(7)
if 'descendant' in body:
    descendant = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(3)'])
    with open(sys.argv[1] + '.children', 'a') as children:
        children.write(json.dumps([job, descendant.pid]) + '\\n')
    if 'restart-descendant' in body:
        time.sleep(0.2)
if 'commit-gate' in body:
    time.sleep(0.2)
answer = 'stand-in answer'
if 'taint:' in body:
    answer = body.split('taint:', 1)[1].splitlines()[0].strip()
if 'echo-own' in body:
    answer = body.rsplit('canary: ', 1)[1].strip()
text = 'job: ' + job + '\\nattempt: ' + number + '\\ncore: ' + core + '\\noutcome: done\\nreading:\\n' + answer + '\\nfacts:\\nnone\\nopen:\\nnone\\n-- end ' + job + ' --\\n'
if 'bad-header' in body:
    text = text.replace('job: ' + job, 'job: WRONG', 1)
if 'bad-outcome' in body:
    text = text.replace('outcome: done', 'outcome: other')
if 'bad-label' in body:
    text = text.replace('facts:', 'facts :')
if 'bad-marker' in body:
    text = text.replace('-- end ' + job + ' --', '-- end WRONG --')
if 'too-short' in body:
    text = '\\n'.join(text.splitlines()[:4] + ['-- end ' + job + ' --']) + '\\n'
Path(os.environ['MATRIX_DRAFT']).write_text(text)
result = {'type': 'result', 'subtype': 'error' if 'subtype-error' in body else 'success', 'is_error': 'result-error' in body, 'total_cost_usd': 0.125}
if 'no-cost' in body:
    del result['total_cost_usd']
print(json.dumps(result), flush=True)
if 'bad-final' in body:
    print('{}', flush=True)
if 'exit-code' in body:
    sys.exit(4)
""")
    def environment():
        return {**os.environ, 'MATRIX_DESK': str(cell.parent.parent), 'MATRIX_PROTOCOL_ROOT': str(ROOT)}
    def run(*args, good=True):
        p = subprocess.run(['bash', str(QUEUE), *map(str, args)], cwd=ROOT, env=environment(), capture_output=True, text=True, timeout=4)
        if good and p.returncode:
            raise AssertionError(p.stderr)
        return p
    def start(name, claude=False):
        core = row.parent.parent / 'cores' / name
        argv = ['bash', str(QUEUE), 'worker', str(row), str(core)]
        env = environment()
        if claude:
            argv += ['--claude', 'test-model', 'high']
            env['PATH'] = str(fakebin)
        else:
            argv += ['--', sys.executable, str(model), str(log)]
        p = subprocess.Popen(argv, cwd=ROOT, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        processes.append(p)
        return p, core
    def put(number, mode='normal', epoch=1, subject_path=None):
        job = 'E-' + str(epoch).zfill(4) + '.P0.' + str(number).zfill(2)
        source = base / (job + '.md')
        source.write_text('job: ' + job + '\nsubject: ' + str(subject if subject_path is None else subject_path) + '\nrequest: ' + mode + '\n')
        run('put', row, cell, job, source)
        return job, source
    def calls(job):
        return [json.loads(x) for x in log.read_text().splitlines() if json.loads(x)[0] == job] if log.exists() else []
    def accepted(job):
        return (cell / 'accepted' / (job + '.json')).exists()
    def collect_until(job):
        def attempt():
            run('collect', row, cell, job)
            return accepted(job)
        wait(attempt, 'job not accepted: ' + job)
    def stop(p):
        if p.poll() is None:
            p.terminate()
            try:
                p.wait(timeout=2)
            except subprocess.TimeoutExpired:
                p.kill()
                p.wait()
    try:
        run('init', row)
        jobs = [put(n)[0] for n in range(1, 5)]
        left, left_core = start('L0')
        right, right_core = start('R0')
        for job in jobs:
            collect_until(job)
        check(all(len(calls(job)) == 1 for job in jobs), 'two cores execute each job once')
        check(len(list((cell / 'accepted').glob('*.json'))) == 4, 'one accepted record per job')
        wait(lambda: not list((row / 'claimed').iterdir()), 'old row records remain')
        wait(lambda: all(not (core / 'result.json').exists() for core in (left_core, right_core)), 'results not cleared after acknowledgement')
        check(all(not (core / 'result.json').exists() for core in (left_core, right_core)), 'results cleared before next job')
        stop(left)
        stop(right)

        job, source = put(5)
        worker, core = start('L0')
        wait(lambda: bool(list((row / 'claimed').glob(job + '*.pub'))), 'result not signalled')
        collectors = [subprocess.Popen(['bash', str(QUEUE), 'collect', str(row), str(cell), job], cwd=ROOT, env=environment(), stdout=subprocess.PIPE, stderr=subprocess.PIPE) for _ in range(2)]
        check(all(p.wait(timeout=2) == 0 for p in collectors), 'duplicate collection is idempotent')
        check(len(calls(job)) == 1 and accepted(job), 'duplicate collection never repeats invocation')
        wait(lambda: not list((row / 'claimed').iterdir()), 'duplicate collector left record')
        stop(worker)

        job, source = put(6)
        worker, core = start('L0')
        wait(lambda: bool(list((row / 'claimed').glob(job + '*.pub'))), 'commit fixture absent')
        os.kill(worker.pid, signal.SIGSTOP)
        pub = next((row / 'claimed').glob(job + '*.pub'))
        pub.rename(pub.with_name(pub.name[:-4]))
        worker.kill()
        worker.wait()
        worker, core = start('L0')
        collect_until(job)
        check(len(calls(job)) == 1, 'committed-before-signal recovery does not rerun')
        wait(lambda: not list((row / 'claimed').iterdir()), 'recovery left record')
        stop(worker)

        job, source = put(7, 'delay')
        worker, core = start('L0')
        wait(lambda: len(calls(job)) == 1, 'halt fixture not running')
        run('halt', row, 'manager')
        wait(lambda: bool(list((row / 'claimed').glob(job + '*.end'))), 'halt not reported')
        run('collect', row, cell, job)
        first = json.loads((cell / 'attempts' / job / '1.json').read_text())
        check(first['end'] == 'halted' and first['started'], 'halted invocation is accounted')
        run('go', row, 'manager')
        run('retry', row, cell, job)
        collect_until(job)
        check(len(calls(job)) == 2, 'originating retry makes second call')
        check(run('retry', row, cell, job, good=False).returncode != 0, 'committed result cannot retry')
        wait(lambda: not list((row / 'claimed').iterdir()), 'halt cleanup incomplete')
        stop(worker)

        job, source = put(8, 'fail')
        worker, core = start('L0')
        for number in (1, 2):
            wait(lambda: bool(list((row / 'claimed').glob(job + '*.end'))), 'failed call not reported')
            run('collect', row, cell, job)
            if number == 1:
                run('retry', row, cell, job)
        check(run('retry', row, cell, job, good=False).returncode != 0 and len(calls(job)) == 2, 'two-call limit survives ended attempts')
        stop(worker)

        job, source = put(9, 'delay')
        worker, core = start('L0')
        wait(lambda: len(calls(job)) == 1, 'withdraw fixture not running')
        run('withdraw', row, cell, job)
        collect_until(job)
        check(json.loads((cell / 'accepted' / (job + '.json')).read_text())['unused'], 'withdrawn running result is retained unused')
        following, source = put(10, epoch=2)
        collect_until(following)
        check(len(calls(job)) == 1 and len(calls(following)) == 1, 'core takes next eval job after withdrawn result')
        stop(worker)

        job, source = put(12)
        run('halt', row, 'manager')
        run('halt', row, 'dl')
        run('go', row, 'manager')
        deferred = 'E-0001.P0.17'
        deferred_source = base / (deferred + '.md')
        deferred_source.write_text('job: ' + deferred + '\nsubject: ' + str(subject) + '\nrequest: normal\n')
        refused = run('put', row, cell, deferred, deferred_source, good=False)
        check(refused.returncode != 0 and not (row / 'ready' / deferred).exists(), 'halt retains intention without publishing work')
        worker, core = start('L0')
        time.sleep(0.15)
        check(not calls(job) and (row.with_name(row.name + '-halt-dl') / 'HALT').exists(), 'manager go preserves desk-lead halt')
        run('go', row, 'dl')
        run('put', row, cell, deferred, deferred_source)
        collect_until(job)
        collect_until(deferred)
        stop(worker)

        job, source = put(13)
        worker, core = start('L0')
        wait(lambda: bool(list((row / 'claimed').glob(job + '*.pub'))), 'committed withdrawal fixture absent')
        run('halt', row, 'manager')
        run('withdraw', row, cell, job)
        run('go', row, 'manager')
        check(accepted(job) and json.loads((cell / 'accepted' / (job + '.json')).read_text())['unused'], 'already committed result collected unused on withdrawal')
        following, source = put(14, epoch=3)
        collect_until(following)
        check(len(calls(job)) == 1 and len(calls(following)) == 1, 'next eval follows committed withdrawn job')
        stop(worker)

        saved = json.loads((cell / 'submitted' / (jobs[0] + '.json')).read_text())
        original_canary = saved['canary']
        check(len(original_canary) == 32 and original_canary != json.loads((cell / 'submitted' / (jobs[1] + '.json')).read_text())['canary'], 'each submitted job has a distinct runtime canary')
        job, source = put(18, 'taint: ' + original_canary)
        worker, core = start('L0')
        collect_until(job)
        marked = json.loads((cell / 'accepted' / (job + '.json')).read_text())
        check(marked['tainted'] and jobs[0] in marked['taint_matches'], 'other job canary marks accepted reading tainted')
        own, source = put(19, 'echo-own')
        collect_until(own)
        check(not json.loads((cell / 'accepted' / (own + '.json')).read_text())['tainted'], 'own canary is excluded from contamination matches')
        stop(worker)

        job, source = put(21, 'fail')
        worker, core = start('L0')
        wait(lambda: bool(list((row / 'claimed').glob(job + '*.end'))), 'terminal receipt fixture absent')
        stop(worker)
        ended = next((row / 'claimed').glob(job + '*.end'))
        before = (ended / 'attempt.json').read_bytes()
        ended.rename(ended.with_name(ended.name[:-4]))
        worker, core = start('L0')
        wait(lambda: bool(list((row / 'claimed').glob(job + '*.end'))), 'terminal receipt not signalled on recovery')
        ended = next((row / 'claimed').glob(job + '*.end'))
        check((ended / 'attempt.json').read_bytes() == before and len(calls(job)) == 1, 'terminal receipt survives crash before end signal unchanged')
        run('collect', row, cell, job)
        stop(worker)

        job, source = put(22, 'commit-gate')
        worker, core = start('L0')
        wait(lambda: len(calls(job)) == 1, 'commit gate fixture not launched')
        with (row / '.gate.lock').open('rb') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            wait(lambda: json.loads((core / '.state.json').read_text())['phase'] == 'ended', 'call did not reach commit gate')
            (row.with_name(row.name + '-halt-manager') / 'HALT').write_text('serialized test halt\n')
        wait(lambda: bool(list((row / 'claimed').glob(job + '*.end'))), 'halt before commit not reported')
        check(not (core / 'result.json').exists(), 'halt and result commit share a linearization gate')
        run('collect', row, cell, job)
        run('go', row, 'manager')
        stop(worker)

        job, source = put(23)
        run('withdraw', row, cell, job)
        worker, core = start('L0')
        time.sleep(0.1)
        check(not calls(job), 'withdrawn ready job never starts after withdrawal returns')
        stop(worker)

        job, source = put(15, 'descendant')
        worker, core = start('R0')
        check(worker.wait(timeout=2) != 0 and b'process-group' in worker.stderr.read(), 'live descendants hold the claim without committing')
        state = json.loads((core / '.state.json').read_text())
        for member in state['remaining']:
            os.kill(member['pid'], signal.SIGKILL)

        job, source = put(16)
        import shutil
        shutil.rmtree(row / 'ready' / job)
        missing = run('put', row, cell, job, source, good=False)
        check(missing.returncode != 0 and 'lost its queue state' in missing.stderr, 'lost published queue state is held instead of replayed')

        job, source = put(11, 'delay')
        worker, core = start('L0')
        wait(lambda: len(calls(job)) == 1, 'orphan fixture not running')
        state = json.loads((core / '.state.json').read_text())
        worker.kill()
        worker.wait()
        probe, _ = start('L0')
        check(probe.wait(timeout=2) != 0 and b'former child' in probe.stderr.read(), 'live former child holds claim on restart')
        os.killpg(state['child']['pid'], signal.SIGKILL)
        row, cell = base / 'restart/repo/jobs/row-0', base / 'restart/simulation-matrix-data/cells/processor-0'
        run('init', row)
        job, source = put(24, 'restart-descendant', epoch=9)
        worker, core = start('L0')
        wait(lambda: len(calls(job)) == 1, 'restart descendants fixture absent')
        os.kill(worker.pid, signal.SIGSTOP)
        wait(lambda: Path(str(log) + '.children').exists() and any(json.loads(line)[0] == job for line in Path(str(log) + '.children').read_text().splitlines()), 'fixture descendant not spawned')
        time.sleep(0.25)
        worker.kill()
        worker.wait()
        state_file = core / '.state.json'
        state = json.loads(state_file.read_text())
        state['child'] = None
        state_file.write_text(json.dumps(state))
        probe, _ = start('L0')
        check(probe.wait(timeout=2) != 0 and b'former child' in probe.stderr.read(), 'restart checks recorded process group when leader identity is unavailable')
        check(len(calls(job)) == 1, 'restart with remaining group never launches another model')
        for line in Path(str(log) + '.children').read_text().splitlines():
            owner, child_pid = json.loads(line)
            if owner == job:
                os.kill(child_pid, signal.SIGKILL)

        row, cell = base / 'revised/repo/jobs/row-0', base / 'revised/simulation-matrix-data/cells/processor-0'
        run('init', row)
        fakebin = base / 'fake-bin'
        fakebin.mkdir()
        (fakebin / 'bash').symlink_to('/usr/bin/bash')
        (fakebin / 'python3').symlink_to(sys.executable)
        fake = fakebin / 'claude'
        prefix = """import json, os, sys
from pathlib import Path
argv = sys.argv[1:]
assert argv[:1] == ['-p']
prompt = json.loads(argv[1].rsplit('\\n', 1)[1])
assert prompt['subject'] == """ + repr(str(subject)) + """
assert prompt['core'] == 'L0'
assert argv[argv.index('--model') + 1] == 'test-model'
assert argv[argv.index('--effort') + 1] == 'high'
assert argv[argv.index('--tools') + 1] == 'Read,Write'
assert argv[argv.index('--permission-mode') + 1] == 'dontAsk'
expected = ['Read(//' + os.environ['MATRIX_JOB'].lstrip('/') + ')', 'Read(//' + os.environ['MATRIX_SUBJECT'].lstrip('/') + ')', 'Edit(//' + os.environ['MATRIX_DRAFT'].lstrip('/') + ')']
assert argv[argv.index('--allowedTools') + 1:argv.index('--allowedTools') + 4] == expected
assert json.loads(argv[argv.index('--settings') + 1]) == {'crossSessionInbound': 'refuse'}
assert all(flag in argv for flag in ('--no-session-persistence', '--disable-slash-commands', '--verbose'))
assert argv[argv.index('--output-format') + 1] == 'stream-json'
assert '--bare' not in argv
for key in ('CLAUDE_CODE_DISABLE_CLAUDE_MDS', 'CLAUDE_CODE_DISABLE_AUTO_MEMORY', 'CLAUDE_CODE_SKIP_PROMPT_HISTORY'):
    assert os.environ[key] == '1'
texts = Path(argv[argv.index('--append-system-prompt-file') + 1]).read_bytes()
assert texts == b'\\n\\n'.join(Path(item['path']).read_bytes() for item in json.loads(os.environ['MATRIX_INSTRUCTIONS']))
sys.argv = [sys.argv[0], """ + repr(str(log)) + "]\n"
        import textwrap
        program = prefix + model.read_text()
        reporting = "\nexcept BaseException:\n    import traceback\n    with open(" + repr(str(fake_error)) + ", 'w') as error:\n        traceback.print_exc(file=error)\n    raise\n"
        fake.write_text('#!' + sys.executable + '\ntry:\n' + textwrap.indent(program, '    ') + reporting)
        fake.chmod(0o700)
        compile(fake.read_text(), str(fake), 'exec')
        job, source = put(30, 'subtype-error', epoch=10, subject_path=os.path.relpath(subject, ROOT))
        worker, core = start('L0', claude=True)
        collect_until(job)
        receipt = json.loads((cell / 'accepted' / (job + '.json')).read_text())['receipt']
        check(receipt['cost'] == 0.125 and receipt['is_error'] is False, 'fake launcher receives measured flags and literal prompt; subtype does not decide success')
        check(receipt['model'] == 'test-model' and receipt['requested_effort'] == 'high' and receipt['effort_verified'] is False, 'requested model and unverified effort retained')
        stop(worker)

        worker, core = start('L0')
        for index, mode in enumerate(('result-error', 'exit-code', 'bad-final', 'bad-header', 'too-short', 'bad-outcome', 'bad-label', 'bad-marker'), 31):
            job, source = put(index, mode, epoch=10)
            wait(lambda: bool(list((row / 'claimed').glob(job + '*.end'))), 'invalid call not reported: ' + mode)
            run('collect', row, cell, job)
            receipt = json.loads((cell / 'attempts' / job / '1.json').read_text())
            check(receipt['end'] == 'failed' and not accepted(job), 'rejected draft/call: ' + mode)
            if mode == 'result-error':
                check(receipt['is_error'] is True and receipt['exit'] == 0 and receipt['cost'] == 0.125, 'JSON error wins over success subtype and exit zero')
            if mode == 'exit-code':
                check(receipt['is_error'] is False and receipt['exit'] == 4 and receipt['cost'] == 0.125, 'nonzero exit wins over JSON success')
        job, source = put(39, 'no-cost', epoch=10)
        collect_until(job)
        check(json.loads((cell / 'accepted' / (job + '.json')).read_text())['receipt']['cost'] == 'unknown', 'missing result cost stays unknown')
        stop(worker)

        row, cell = base / 'release/repo/jobs/row-0', base / 'release/simulation-matrix-data/cells/processor-0'
        run('init', row)
        job, source = put(40, epoch=11)
        worker, core = start('L0')
        wait(lambda: bool(list((row / 'claimed').glob(job + '*.pub'))), 'manager release fixture absent')
        original = json.loads((core / 'result.json').read_text())
        run('release', row, 'manager', job, 'owner session ended')
        record_path = cell.parent.parent / 'releases/L0' / (job + '.json')
        wait(record_path.exists, 'manager released result was not retained')
        released = json.loads(record_path.read_text())
        check(released['unused'] and released['result']['reading'] == original['reading'] and released['attempt']['end'] == 'committed', 'manager release retains unopened committed result and attempt')
        response = run('collect', row, cell, job)
        metadata = json.loads((cell / 'released' / (job + '.json')).read_text())
        check(json.loads(response.stdout)['released'] and 'reading' not in metadata and 'result' not in metadata and not accepted(job), 'returning processor receives release metadata without opening or accepting the reading')
        check(run('retry', row, cell, job, good=False).returncode != 0, 'released logical id is terminal')
        following, source = put(41, epoch=12)
        collect_until(following)
        check(len(calls(job)) == 1 and len(calls(following)) == 1, 'manager release lets core take next job without rerunning released result')
        stop(worker)

        job, source = put(42, epoch=12)
        claim = row / 'claimed' / (job + '.L0.1')
        (row / 'ready' / job).rename(claim)
        meta = json.loads((claim / 'meta.json').read_text())
        meta['core_dir'] = str(core)
        (claim / 'meta.json').write_text(json.dumps(meta))
        (core / '.state.json').write_text(json.dumps({'phase': 'starting', 'started': False, 'id': job}))
        refused = run('release', row, 'manager', job, 'manager cannot settle held invocation', good=False)
        check(refused.returncode != 0 and not (row.with_name(row.name + '-halt-manager') / job).exists(), 'manager release refuses held claim without leaving a file')
        probe, core = start('L0')
        check(probe.wait(timeout=2) != 0 and claim.exists() and not (cell.parent.parent / 'releases/L0' / (job + '.json')).exists(), 'manager release beside held claim clears nothing')
        run('release', row, 'dl', job, 'outside operator confirmed no call remains')
        worker, core = start('L0')
        lost_path = cell.parent.parent / 'releases/L0' / (job + '.json')
        wait(lost_path.exists, 'lead release was not retained')
        lost = json.loads(lost_path.read_text())
        check(lost['attempt']['end'] == 'lost' and lost['hand'] == 'dl' and lost['result'] is None and lost['attempt']['started'] == 'unknown', 'outside lead release clears held claim with honest lost accounting')
        damaged = row / 'claimed' / (job + '.L0.1')
        stop(worker)
        damaged.mkdir()
        (core / '.state.json').write_text(json.dumps({'phase': 'starting', 'started': False, 'id': job}))
        worker, core = start('L0')
        wait(lambda: not damaged.exists(), 'durable lead release did not finish partial acknowledgement')
        check(len(calls(job)) == 0 and lost_path.exists(), 'release archive repairs partial acknowledgement without metadata or rerun')
        following, source = put(43, epoch=13)
        collect_until(following)
        check(not claim.exists() and len(calls(following)) == 1, 'lead released core proceeds to next job')
        stop(worker)

        job, source = put(44, 'fail', epoch=13)
        worker, core = start('L0')
        wait(lambda: bool(list((row / 'claimed').glob(job + '*.end'))), 'partial normal end fixture absent')
        stop(worker)
        ended = next((row / 'claimed').glob(job + '*.end'))
        number = ended.name.rsplit('.', 2)[1]
        refused = run('release', row, 'manager', job, 'ended attempt is not committed', good=False)
        check(refused.returncode != 0 and not (row.with_name(row.name + '-halt-manager') / job).exists(), 'manager release refuses ended attempt without leaving a file')
        run('collect', row, cell, job)
        ended.mkdir()
        worker, core = start('L0')
        run('collect', row, cell, job)
        wait(lambda: not ended.exists(), 'saved normal end did not finish partial acknowledgement')
        check(len(calls(job)) == 1 and (cell / 'attempts' / job / (number + '.json')).exists(), 'normal end recovery tolerates metadata removed during acknowledgement')
        stop(worker)

        job, source = put(45, epoch=13)
        worker, core = start('L0')
        wait(lambda: bool(list((row / 'claimed').glob(job + '*.pub'))), 'late release fixture absent')
        os.kill(worker.pid, signal.SIGSTOP)
        run('collect', row, cell, job)
        late = row.with_name(row.name + '-halt-manager') / job
        refused = run('release', row, 'manager', job, 'already acknowledged', good=False)
        check(refused.returncode != 0 and not late.exists(), 'manager release refuses acknowledged result without leaving a file')
        late.write_text(json.dumps({'id': job, 'core': 'L0', 'hand': 'manager', 'reason': 'late after acknowledgement'}))
        os.kill(worker.pid, signal.SIGCONT)
        wait(lambda: not (core / 'result.json').exists(), 'normal acknowledgement did not clear core')
        check(not (cell.parent.parent / 'releases/L0' / (job + '.json')).exists() and not json.loads((cell / 'accepted' / (job + '.json')).read_text())['unused'], 'late manager release cannot reclassify an already collected reading')
        stop(worker)

        row, cell = base / 'second-revision/repo/jobs/row-0', base / 'second-revision/simulation-matrix-data/cells/processor-0'
        run('init', row)
        job, source = put(46, epoch=14)
        manager_file = row.with_name(row.name + '-halt-manager') / job
        refused = run('release', row, 'manager', job, 'ready job', good=False)
        check(refused.returncode != 0 and not manager_file.exists(), 'manager release refuses ready job without leaving a file')
        absent = 'E-0014.P0.99'
        refused = run('release', row, 'manager', absent, 'nonexistent job', good=False)
        check(refused.returncode != 0 and not (manager_file.parent / absent).exists(), 'manager release refuses nonexistent job without leaving a file')
        core = row.parent.parent / 'cores/L0'
        core.mkdir(parents=True)
        claim = row / 'claimed' / (job + '.L0.1')
        (row / 'ready' / job).rename(claim)
        meta = json.loads((claim / 'meta.json').read_text())
        meta['core_dir'] = str(core)
        (claim / 'meta.json').write_text(json.dumps(meta))
        first_end = core / '.allow-first-end'
        first_draft = chr(10).join(['job: ' + job, 'attempt: 1', 'core: L0', 'outcome: done', 'reading:', 'first call', 'facts:', 'none', 'open:', 'none', '-- end ' + job + ' --', ''])
        first_program = chr(10).join(['import json, time', 'from pathlib import Path',
                                     'while not Path(' + repr(str(first_end)) + ').exists():', '    time.sleep(0.01)',
                                     'Path(' + repr(str(core / '.draft.md')) + ').write_text(' + repr(first_draft) + ')',
                                     'print(json.dumps(dict(type="result", subtype="success", is_error=False, total_cost_usd=0.125)), flush=True)'])
        with (core / '.stream.jsonl').open('wb') as stream:
            first = subprocess.Popen([sys.executable, '-c', first_program], stdout=stream, start_new_session=True)
        processes.append(first)
        tail = Path('/proc/' + str(first.pid) + '/stat').read_text().rsplit(')', 1)[1].split()
        who = {'pid': first.pid, 'start': tail[19], 'boot': Path('/proc/sys/kernel/random/boot_id').read_text().strip()}
        (core / '.state.json').write_text(json.dumps({'phase': 'running', 'started': True, 'id': job, 'child': who, 'group': {'pid': first.pid, 'boot': who['boot']}}))
        refused = run('release', row, 'manager', job, 'held first call', good=False)
        check(refused.returncode != 0 and not manager_file.exists(), 'manager release cannot plant a disposition on held first call')
        probe, _ = start('L0')
        check(probe.wait(timeout=2) != 0 and claim.exists(), 'live first call holds claim after worker loss')
        first_end.write_text('finish first call\n')
        first.wait(timeout=2)
        worker, core = start('L0')
        wait(lambda: bool(list((row / 'claimed').glob(job + '*.end'))), 'ended former call was not reported lost')
        run('collect', row, cell, job)
        lost = json.loads((cell / 'attempts' / job / '1.json').read_text())
        check(lost['end'] == 'lost' and lost['started'] is True, 'former call remains lost despite a complete draft and result event')
        run('retry', row, cell, job)
        collect_until(job)
        retained = json.loads((cell / 'accepted' / (job + '.json')).read_text())
        check(retained['receipt']['attempt'] == 2 and not retained['unused'] and not manager_file.exists() and not (cell.parent.parent / 'releases/L0' / (job + '.json')).exists(), 'refused held release cannot discard eligible second-call result')
        stop(worker)

        job, source = put(47, 'term-grace', epoch=14)
        worker, core = start('L0')
        wait(lambda: (core / '.term-ready').exists(), 'TERM grace handler not ready')
        run('halt', row, 'manager')
        wait(lambda: bool(list((row / 'claimed').glob(job + '*.end'))), 'TERM grace call not ended')
        run('collect', row, cell, job)
        ended = json.loads((cell / 'attempts' / job / '1.json').read_text())
        check(ended['end'] == 'halted' and ended['exit'] == 0 and ended['seconds'] >= 0.75, 'TERM handler longer than half a second exits before five-second KILL grace')
        run('go', row, 'manager')
        stop(worker)

        print('PASS ' + str(checks) + ' stand-in queue assertions in ' + str(round(time.monotonic() - began, 3)) + 's; no Claude invocation')
    finally:
        for process in processes:
            stop(process)
PY
