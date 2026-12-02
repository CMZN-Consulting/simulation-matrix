#!/usr/bin/env bash
set -euo pipefail
MATRIX_QUEUE_ENTRY="${BASH_SOURCE[0]}" exec python3 - "$@" << 'PY'
import contextlib, errno, fcntl, hashlib, json, math, os, re, secrets, shutil, signal, subprocess, sys, time, uuid
from pathlib import Path

ID = re.compile(r'E-[0-9]{4,}\.P[0-3]\.[0-9]{2,}\Z')
ROOT = Path(os.environ.get('MATRIX_PROTOCOL_ROOT', Path(os.environ['MATRIX_QUEUE_ENTRY']).resolve().parent.parent)).resolve()
DESK = Path(os.environ.get('MATRIX_DESK', '../simulation-matrix-data'))
DESK = (DESK if DESK.is_absolute() else ROOT / DESK).resolve()
POLL = 0.05
CHILD = None
STOP = False


def fail(message):
    raise RuntimeError(message)


def load(path):
    return json.loads(path.read_text())


def raw(value):
    return (json.dumps(value, sort_keys=True, ensure_ascii=False) + '\n').encode()


def atomic(path, value, replace=False):
    path.parent.mkdir(parents=True, exist_ok=True)
    data = raw(value)
    tmp = path.parent / ('.' + path.name + '.' + uuid.uuid4().hex)
    try:
        with tmp.open('xb') as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
        if replace:
            os.replace(tmp, path)
        else:
            try:
                os.link(tmp, path)
            except FileExistsError:
                if path.read_bytes() != data:
                    fail('conflicting immutable record: ' + str(path))
    finally:
        tmp.unlink(missing_ok=True)


def identity(pid):
    try:
        tail = Path('/proc/' + str(pid) + '/stat').read_text().rsplit(')', 1)[1].split()
        return {'pid': pid, 'start': tail[19], 'boot': Path('/proc/sys/kernel/random/boot_id').read_text().strip()}
    except (FileNotFoundError, ProcessLookupError):
        return None


def alive(who):
    return who is not None and identity(who['pid']) == who


def group_members(who):
    members = []
    if who is None or who.get('boot') != Path('/proc/sys/kernel/random/boot_id').read_text().strip():
        return members
    for entry in Path('/proc').iterdir():
        if not entry.name.isdecimal():
            continue
        try:
            tail = (entry / 'stat').read_text().rsplit(')', 1)[1].split()
            if int(tail[2]) == who['pid'] and tail[0] != 'Z':
                found = identity(int(entry.name))
                if found:
                    members.append(found)
        except (FileNotFoundError, ProcessLookupError):
            pass
    return members


def read_result(core):
    try:
        with (core / '.stream.jsonl').open() as stream:
            last = ''
            for line in stream:
                if line.strip():
                    last = line
        result = json.loads(last)
        if result.get('type') != 'result':
            raise ValueError('missing final result')
        error = result.get('is_error')
        if not isinstance(error, bool):
            error = 'unknown'
        cost = result.get('total_cost_usd')
        if isinstance(cost, bool) or not isinstance(cost, (int, float)) or not math.isfinite(cost) or cost < 0:
            cost = 'unknown'
        return {'is_error': error, 'cost': cost}
    except (OSError, UnicodeError, ValueError, AttributeError):
        return {'is_error': 'unknown', 'cost': 'unknown'}


def call_inputs(core, claim, meta, instructions):
    body = (claim / 'job.md').read_text()
    subjects = [line[len('subject: '):] for line in body.splitlines() if line.startswith('subject: ')]
    if len(subjects) != 1 or not subjects[0].strip():
        fail('job requires exactly one subject: PATH line')
    subject = Path(subjects[0])
    if not subject.is_absolute():
        subject = ROOT / subject
    values = {'job': str(claim / 'job.md'), 'subject': str(subject.resolve()),
              'draft': str(core / '.draft.md'), 'core': core.name,
              'attempt': meta['attempt'], 'job_id': meta['id']}
    contents = [Path(item['path']).read_bytes() for item in instructions]
    if any(hashlib.sha256(content).hexdigest() != item['sha256'] for item, content in zip(instructions, contents)):
        fail('instruction source changed while assembling the call')
    texts = core / '.instructions.md'
    texts.write_bytes(b'\n\n'.join(contents))
    prompt = ('Read your assigned job and its named subject, then write only your draft. '
              'Use the following literal call values for the paths and exact draft identity.\n'
              + json.dumps(values, ensure_ascii=False))
    return values, texts, prompt


def wait_ack(path, row=None, core=None, committed=False):
    while path.exists():
        if committed and dispose_committed(row, core, path):
            return True
        if STOP:
            return False
        time.sleep(POLL)
    if committed:
        dispose_committed(row, core, path)
    return True


def halt_path(row, hand):
    return row.with_name(row.name + '-halt-' + hand) / 'HALT'


def is_halted(row):
    return any(halt_path(row, hand).exists() for hand in ('manager', 'dl'))


@contextlib.contextmanager
def gate(row):
    with (row / '.gate.lock').open('rb') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        yield


def bootstrap(row):
    row.mkdir(parents=True, exist_ok=True)
    with (row / '.gate.lock').open('ab'):
        pass
    for hand in ('manager', 'dl'):
        halt_path(row, hand).parent.mkdir(parents=True, exist_ok=True)
    for side in ('L', 'R'):
        (DESK / 'releases' / (side + row.name[-1])).mkdir(parents=True, exist_ok=True)
    prepare(row)


def prepare(row, cell=None):
    if not (row / '.gate.lock').is_file() or not all(halt_path(row, h).parent.is_dir() for h in ('manager', 'dl')):
        fail('queue requires outside-seat init')
    for name in ('ready', 'claimed'):
        (row / name).mkdir(parents=True, exist_ok=True)
    if cell:
        for name in ('submitted', 'schedule', 'attempts', 'accepted', 'withdrawn', 'released'):
            (cell / name).mkdir(parents=True, exist_ok=True)


def check_id(job):
    if not ID.fullmatch(job):
        fail('invalid job id')


def existing(row, job):
    return list((row / 'claimed').glob(job + '.*')) + ([row / 'ready' / job] if (row / 'ready' / job).exists() else [])


def publish(row, cell, job, attempt):
    with gate(row):
        return publish_locked(row, cell, job, attempt)


def publish_locked(row, cell, job, attempt):
    if is_halted(row):
        fail('held: matrix halted; reserved job not published')
    if list((DESK / 'releases').glob('*/' + job + '.json')):
        fail('released job is terminal')
    if (cell / 'accepted' / (job + '.json')).exists() or (cell / 'withdrawn' / (job + '.json')).exists():
        fail('job is accepted or withdrawn')
    matches = existing(row, job)
    if matches:
        if len(matches) == 1:
            prior = load(matches[0] / 'meta.json')
            if prior['attempt'] == attempt and prior['cell'] == str(cell):
                return
        fail('job already has queue state')
    schedule = cell / 'schedule' / (job + '.json')
    planned = load(schedule)
    if planned != {'attempt': attempt, 'status': 'reserved'}:
        fail('held: published or uncertain job has lost its queue state')
    source = load(cell / 'submitted' / (job + '.json'))
    tmp = row / 'ready' / ('.' + job + '.' + uuid.uuid4().hex)
    tmp.mkdir()
    (tmp / 'job.md').write_text(source['text'])
    atomic(tmp / 'meta.json', {'id': job, 'attempt': attempt, 'cell': str(cell)})
    atomic(schedule, {'attempt': attempt, 'status': 'publishing'}, replace=True)
    try:
        os.rename(tmp, row / 'ready' / job)
        atomic(schedule, {'attempt': attempt, 'status': 'published'}, replace=True)
    finally:
        if tmp.exists():
            shutil.rmtree(tmp)


def origin(cell, job):
    source = load(cell / 'submitted' / (job + '.json'))
    if source['cell'] != str(cell):
        fail('not the recorded originating cell')
    return source


def acknowledge(path):
    (path / 'attempt.json').unlink(missing_ok=True)
    for f in list(path.iterdir()):
        if f.is_dir():
            fail('unexpected queue directory')
        f.unlink()
    path.rmdir()


def check_canaries(cell, job, reading):
    current = int(job.split('.')[0][2:])
    entries = [load(p) for p in (cell / 'submitted').glob('*.json')]
    prior = max((int(e['id'].split('.')[0][2:]) for e in entries if int(e['id'].split('.')[0][2:]) < current), default=None)
    checked = [e for e in entries if e['id'] != job and int(e['id'].split('.')[0][2:]) in (current, prior)]
    matches = sorted(e['id'] for e in checked if e['canary'] in reading)
    return {'tainted': bool(matches), 'taint_matches': matches,
            'checked_evals': {'current': current, 'prior_owned': prior, 'basis': 'originating cell submitted records'}}


def release_input(row, hand, job, core):
    path = halt_path(row, hand).parent / job
    if not path.exists():
        return None
    data = path.read_bytes()
    record = json.loads(data)
    if (record.get('id'), record.get('core'), record.get('hand')) != (job, core, hand) or not record.get('reason'):
        fail('held: release identity or reason is invalid')
    return data.decode('utf-8'), record


def archive_release(core, release, result, attempt):
    body, reason = release
    envelope = {'id': attempt['id'], 'core': core.name, 'hand': reason['hand'],
                'release_bytes': body, 'reason': reason['reason'], 'result': result,
                'attempt': attempt, 'unused': True}
    atomic(DESK / 'releases' / core.name / (attempt['id'] + '.json'), envelope)


def dispose_committed(row, core, signal_path):
    with gate(row):
        result_path = core / 'result.json'
        if not result_path.exists():
            return False
        result = load(result_path)
        receipt = result['receipt']
        archived = DESK / 'releases' / core.name / (receipt['id'] + '.json')
        if archived.exists():
            record = load(archived)
            if record['attempt'] != receipt or record['result']['reading'] != result['reading']:
                fail('release archive conflicts with committed result')
            if signal_path.exists():
                acknowledge(signal_path)
            return True
        if not signal_path.exists():
            return False
        release = release_input(row, 'manager', receipt['id'], core.name)
        if release is None:
            return False
        archive_release(core, release, {**result, 'unused': True}, receipt)
        if signal_path.exists():
            acknowledge(signal_path)
        return True


def returned_release(cell, job):
    records = sorted((DESK / 'releases').glob('*/' + job + '.json'))
    if not records:
        return False
    if len(records) != 1:
        fail('conflicting release records for job')
    record = load(records[0])
    metadata = {key: record[key] for key in ('id', 'core', 'hand', 'reason', 'unused')}
    metadata['record'] = str(records[0])
    atomic(cell / 'released' / (job + '.json'), metadata)
    return True


def collect(row, cell, job):
    with gate(row):
        return collect_locked(row, cell, job)


def collect_locked(row, cell, job):
    origin(cell, job)
    if returned_release(cell, job):
        return False
    accepted = cell / 'accepted' / (job + '.json')
    seen = False
    for path in existing(row, job):
        if not path.name.endswith(('.pub', '.end')):
            continue
        number = int(path.name.rsplit('.', 2)[1])
        saved = cell / 'attempts' / job / (str(number) + '.json')
        attempt = load(path / 'attempt.json') if (path / 'attempt.json').exists() else (load(saved) if saved.exists() else None)
        if path.name.endswith('.pub'):
            if (halt_path(row, 'manager').parent / job).exists():
                return False
            if accepted.exists():
                result = load(accepted)
                if result['receipt']['attempt'] != number:
                    fail('accepted attempt conflict')
                committed = Path(result['receipt']['core_dir']) / 'result.json'
                if committed.exists():
                    actual = load(committed)
                    if actual['receipt'] != result['receipt'] or actual['reading'] != result['reading']:
                        fail('accepted result conflict')
            else:
                meta = load(path / 'meta.json')
                result = load(Path(meta['core_dir']) / 'result.json')
                if result['receipt']['id'] != job or result['receipt']['cell'] != str(cell):
                    fail('result origin mismatch')
                result['unused'] = (cell / 'withdrawn' / (job + '.json')).exists()
                result.update(check_canaries(cell, job, result['reading']))
                atomic(accepted, result)
            attempt = result['receipt']
        if attempt:
            atomic(cell / 'attempts' / job / (str(attempt['attempt']) + '.json'), attempt)
        elif not accepted.exists():
            fail('missing attempt record')
        acknowledge(path)
        seen = True
    return seen


def cleanup(core):
    for path in core.iterdir():
        if path.name == '.worker.lock':
            continue
        if path.is_dir() and not path.is_symlink():
            shutil.rmtree(path)
        else:
            path.unlink()


def finish_end(row, core, claim):
    with gate(row):
        if not claim.exists():
            ended = claim
        elif not claim.name.endswith('.end'):
            record, meta = load(claim / 'attempt.json'), load(claim / 'meta.json')
            if (record['id'], record['attempt'], record['cell'], record['core']) != (meta['id'], meta['attempt'], meta['cell'], core.name) or record['end'] not in ('failed', 'lost', 'halted'):
                fail('held: invalid terminal attempt receipt')
            ended = claim.with_name(claim.name + '.end')
            os.rename(claim, ended)
        else:
            ended = claim
    if wait_ack(ended):
        cleanup(core)


def report_end(row, core, claim, state, end, exit_code='unknown', seconds='unknown'):
    with gate(row):
        meta = load(claim / 'meta.json')
        atomic(core / '.state.json', {**state, 'phase': 'ended', 'child': None}, replace=True)
        record = {**meta, 'core': core.name, 'end': end, 'exit': exit_code,
                  'seconds': seconds, 'started': state.get('started', False), **read_result(core)}
        atomic(claim / 'attempt.json', record)
    print(json.dumps({'reported': record}), flush=True)
    finish_end(row, core, claim)


def finish_signal(row, core, claim):
    with gate(row):
        result = load(core / 'result.json')
        record = result['receipt']
        expected = record['id'] + '.' + core.name + '.' + str(record['attempt'])
        if claim.name not in (expected, expected + '.pub'):
            fail('committed result differs from claim')
        if claim.exists():
            atomic(claim / 'attempt.json', record)
            pub = claim if claim.name.endswith('.pub') else claim.with_name(claim.name + '.pub')
            if pub != claim:
                os.rename(claim, pub)
        else:
            pub = claim
    if wait_ack(pub, row, core, committed=True):
        cleanup(core)


def recover(row, core):
    state = load(core / '.state.json') if (core / '.state.json').exists() else {}
    former_group = state.get('child') or state.get('group')
    if alive(state.get('child')) or group_members(former_group) or any(alive(who) for who in state.get('remaining', [])):
        fail('held: former child still exists; no retry or cleanup')
    action, claim = 'cleanup', None
    with gate(row):
        claims = list((row / 'claimed').glob('*.' + core.name + '.*'))
        if len(claims) > 1:
            fail('held: more than one outstanding core claim')
        if claims:
            claim = claims[0]
            job = claim.name.split('.' + core.name + '.', 1)[0]
        else:
            job = state.get('id')
        archived = DESK / 'releases' / core.name / (str(job) + '.json')
        if archived.exists():
            record = load(archived)
            if record['id'] != job or record['core'] != core.name:
                fail('held: release archive identity mismatch')
            if claim:
                number = int(claim.name.split('.' + core.name + '.', 1)[1].split('.')[0])
                if record['attempt']['attempt'] != number:
                    fail('held: release archive attempt mismatch')
                acknowledge(claim)
        elif (core / 'result.json').exists():
            action = 'committed'
        elif claim and (claim.name.endswith('.end') or (claim / 'attempt.json').exists()):
            action = 'ended'
        elif claim:
            if claim.name.endswith('.pub'):
                fail('held: committed signal has no result')
            meta = load(claim / 'meta.json')
            release = release_input(row, 'dl', meta['id'], core.name)
            if release is not None:
                started = 'unknown' if state.get('phase') == 'starting' else state.get('started', 'unknown')
                attempt = {**meta, 'core': core.name, 'end': 'lost', 'exit': 'unknown',
                           'seconds': 'unknown', 'started': started, **read_result(core)}
                archive_release(core, release, None, attempt)
                acknowledge(claim)
            elif state.get('phase') == 'starting':
                fail('held: interrupted start; former call status is unknown')
            else:
                action = 'lost'
        elif state.get('phase') == 'starting':
            fail('held: interrupted start; former call status is unknown')
    if action == 'committed':
        if claim:
            finish_signal(row, core, claim)
        else:
            dispose_committed(row, core, core / '.missing-signal')
            cleanup(core)
    elif action == 'ended':
        finish_end(row, core, claim)
    elif action == 'lost':
        report_end(row, core, claim, state, 'lost')
    else:
        cleanup(core)


def stop_child(child):
    if child.poll() is None:
        os.killpg(child.pid, signal.SIGTERM)
        try:
            child.wait(timeout=5)
        except subprocess.TimeoutExpired:
            os.killpg(child.pid, signal.SIGKILL)
            child.wait()


def launch(row, core, command, model, effort):
    global CHILD
    with gate(row):
        if STOP or is_halted(row):
            return None
        claim = None
        for ready in sorted((row / 'ready').iterdir()):
            if ready.name.startswith('.') or not ready.is_dir():
                continue
            try:
                meta = load(ready / 'meta.json')
                target = row / 'claimed' / (meta['id'] + '.' + core.name + '.' + str(meta['attempt']))
                os.rename(ready, target)
                claim = target
                break
            except FileNotFoundError:
                continue
            except OSError as e:
                if e.errno in (errno.ENOTEMPTY, errno.EEXIST):
                    fail('held: claim destination already exists')
                raise
        if claim is None:
            return None
        meta.update(core_dir=str(core), model=model, requested_effort=effort, effort_verified=False)
        atomic(claim / 'meta.json', meta, replace=True)
        state = {'phase': 'starting', 'started': False, 'id': meta['id']}
        atomic(core / '.state.json', state, replace=True)
        instructions = []
        for source in (ROOT / 'CLAUDE.md', ROOT / '.claude/skills/core/SKILL.md'):
            instructions.append({'path': str(source), 'sha256': hashlib.sha256(source.read_bytes()).hexdigest()})
        try:
            values, texts, prompt = call_inputs(core, claim, meta, instructions)
        except (RuntimeError, OSError, UnicodeError):
            return claim, meta, state, instructions, time.monotonic(), 'failed'
        env = os.environ.copy()
        env.update(MATRIX_SUBJECT=values['subject'], MATRIX_TEXTS=str(texts), MATRIX_PROMPT=prompt,
                   MATRIX_MODEL=model, MATRIX_EFFORT=effort,
                   MATRIX_JOB=str(claim / 'job.md'), MATRIX_DRAFT=str(core / '.draft.md'),
                   MATRIX_JOB_ID=meta['id'], MATRIX_ATTEMPT=str(meta['attempt']), MATRIX_CORE=core.name,
                   MATRIX_INSTRUCTIONS=json.dumps(instructions))
        begin = time.monotonic()
        if STOP or is_halted(row) or (claim / 'cancel.json').exists():
            return claim, meta, state, instructions, begin, 'halted'
        try:
            with (core / '.stream.jsonl').open('wb') as stream:
                CHILD = subprocess.Popen(command, cwd=core, env=env, start_new_session=True,
                                         stdin=subprocess.DEVNULL, stdout=stream, stderr=subprocess.DEVNULL)
        except OSError:
            return claim, meta, state, instructions, begin, 'failed'
        state.update(phase='running', started=True, child=identity(CHILD.pid),
                     group={'pid': CHILD.pid, 'boot': Path('/proc/sys/kernel/random/boot_id').read_text().strip()})
        atomic(core / '.state.json', state, replace=True)
        if state['child'] is None and CHILD.poll() is None:
            stop_child(CHILD)
            fail('held: could not establish child identity')
        return claim, meta, state, instructions, begin, None


def worker(row, core, command, model='stand-in', effort=''):
    global STOP
    if not re.fullmatch(r'[LR][0-2]', core.name) or row.name != 'row-' + core.name[-1]:
        fail('core name and row must agree')
    prepare(row)
    core.mkdir(parents=True, exist_ok=True)
    lock = (core / '.worker.lock').open('a')
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        fail('held: core already has a wrapper')
    def stopped(sig, frame):
        global STOP
        STOP = True
    signal.signal(signal.SIGTERM, stopped)
    signal.signal(signal.SIGINT, stopped)
    recover(row, core)
    while not STOP:
        launched = launch(row, core, command, model, effort)
        if launched is None:
            time.sleep(POLL)
            continue
        claim, meta, state, instructions, begin, launch_error = launched
        if launch_error:
            report_end(row, core, claim, state, launch_error)
            continue
        halted = False
        while CHILD.poll() is None:
            if STOP or is_halted(row):
                halted = True
                stop_child(CHILD)
                break
            time.sleep(POLL)
        exit_code = CHILD.wait()
        remaining = group_members(state.get('child') or state.get('group'))
        if remaining:
            state.update(phase='descendants', child=None, remaining=remaining)
            atomic(core / '.state.json', state, replace=True)
            fail('held: invocation left live process-group members')
        state.update(phase='ended', child=None)
        atomic(core / '.state.json', state, replace=True)
        seconds = round(time.monotonic() - begin, 6)
        draft = core / '.draft.md'
        text = draft.read_text() if draft.is_file() else ''
        head = ['job: ' + meta['id'], 'attempt: ' + str(meta['attempt']), 'core: ' + core.name]
        lines = text.splitlines()
        result = read_result(core)
        valid = (exit_code == 0 and result['is_error'] is False and lines[:3] == head and len(lines) >= 8 and
                 lines[3] in ('outcome: done', 'outcome: partial', 'outcome: failed') and
                 lines[-1:] == ['-- end ' + meta['id'] + ' --'] and
                 all(s in lines for s in ('reading:', 'facts:', 'open:')))
        with gate(row):
            if halted or STOP or is_halted(row):
                ending = 'halted'
            elif not valid:
                ending = 'failed'
            else:
                ending = None
                receipt = {**meta, 'core': core.name, 'end': 'committed', 'exit': exit_code,
                           'seconds': seconds, 'started': True, 'instructions': instructions, **result}
                atomic(core / 'result.json', {'reading': text, 'receipt': receipt})
        if ending:
            report_end(row, core, claim, state, ending, exit_code, seconds)
        else:
            finish_signal(row, core, claim)


def main():
    args = sys.argv[1:]
    if not args or args[0] not in ('init', 'halt', 'go', 'release', 'put', 'retry', 'collect', 'withdraw', 'worker'):
        fail('usage: init ROW | halt/go ROW manager|dl | put ROW CELL ID JOB.md | retry/collect/withdraw ROW CELL ID | worker ROW CORE -- PROGRAM ARG...')
    verb = args[0]
    if verb == 'init':
        if len(args) != 2:
            fail('init ROW')
        bootstrap(Path(args[1]).resolve())
        return
    if verb == 'release':
        if len(args) != 5 or args[2] not in ('manager', 'dl') or not args[4].strip():
            fail('release ROW manager|dl ID REASON')
        row, hand, job, reason = Path(args[1]).resolve(), args[2], args[3], args[4]
        check_id(job)
        with gate(row):
            matches = existing(row, job)
            if len(matches) != 1 or matches[0].parent.name != 'claimed':
                fail('release requires one claimed job')
            claim = matches[0]
            if hand == 'manager' and claim.name.endswith('.end'):
                fail('manager release requires an uncollected committed result')
            meta = load(claim / 'meta.json')
            core_dir = Path(meta['core_dir'])
            core = core_dir.name
            if hand == 'manager':
                result_path = core_dir / 'result.json'
                if not result_path.is_file():
                    fail('manager release requires an uncollected committed result')
                result = load(result_path)
                receipt = result['receipt']
                identity = (receipt['id'], receipt['core'], receipt['attempt'], receipt['cell'], receipt['end'])
                expected = (job, core, meta['attempt'], meta['cell'], 'committed')
                name = job + '.' + core + '.' + str(meta['attempt'])
                if identity != expected or claim.name not in (name, name + '.pub'):
                    fail('manager release requires the matching uncollected committed result')
            atomic(halt_path(row, hand).parent / job, {'id': job, 'core': core, 'hand': hand, 'reason': reason})
        return
    if verb in ('halt', 'go'):
        if len(args) != 3 or args[2] not in ('manager', 'dl'):
            fail('halt/go ROW manager|dl')
        row = Path(args[1]).resolve()
        with gate(row):
            flag = halt_path(row, args[2])
            if verb == 'halt':
                atomic(flag, {'halt': True})
            else:
                flag.unlink(missing_ok=True)
        return
    if verb == 'worker':
        if len(args) >= 5 and args[3] == '--':
            worker(Path(args[1]).resolve(), Path(args[2]).resolve(), args[4:])
        elif len(args) in (5, 6) and args[3] == '--claude':
            worker(Path(args[1]).resolve(), Path(args[2]).resolve(), ['bash', str(ROOT / 'scripts/core-call.sh')], args[4], args[5] if len(args) == 6 else '')
        else:
            fail('worker ROW CORE -- PROGRAM ARG... | --claude MODEL [EFFORT]')
        return
    if len(args) != (5 if verb == 'put' else 4):
        fail('wrong arguments')
    row, cell, job = Path(args[1]).resolve(), Path(args[2]).resolve(), args[3]
    check_id(job)
    prepare(row, cell)
    cell_lock = (cell / '.queue.lock').open('a')
    fcntl.flock(cell_lock, fcntl.LOCK_EX)
    if verb == 'put':
        text = Path(args[4]).read_text()
        if text.splitlines()[:1] != ['job: ' + job]:
            fail('job file must start with its job: ID line')
        submitted = cell / 'submitted' / (job + '.json')
        if submitted.exists():
            previous = load(submitted)
            if previous['original_text'] != text or previous['cell'] != str(cell):
                fail('conflicting immutable submitted job')
        else:
            canary = secrets.token_hex(16)
            atomic(submitted, {'id': job, 'cell': str(cell), 'original_text': text, 'canary': canary,
                               'text': text.rstrip('\n') + '\ncanary: ' + canary + '\n'})
        schedule = cell / 'schedule' / (job + '.json')
        if not schedule.exists():
            atomic(schedule, {'attempt': 1, 'status': 'reserved'})
        publish(row, cell, job, 1)
    elif verb == 'collect':
        collected = collect(row, cell, job)
        print(json.dumps({'collected': collected, 'released': (cell / 'released' / (job + '.json')).exists()}))
    elif verb == 'withdraw':
        origin(cell, job)
        with gate(row):
            atomic(cell / 'withdrawn' / (job + '.json'), {'id': job, 'withdrawn': True})
            ready = row / 'ready' / job
            cancelled = row / 'claimed' / (job + '.withdrawn')
            try:
                os.rename(ready, cancelled)
            except FileNotFoundError:
                pass
            if cancelled.exists():
                shutil.rmtree(cancelled)
            for claim in existing(row, job):
                atomic(claim / 'cancel.json', {'id': job, 'withdrawn': True})
        collect(row, cell, job)
    else:
        origin(cell, job)
        collect(row, cell, job)
        if (cell / 'released' / (job + '.json')).exists():
            fail('released job is terminal; a new request needs a new id')
        records = [load(p) for p in (cell / 'attempts' / job).glob('*.json')]
        if not records:
            fail('retry requires an ended reported call')
        if any(r['end'] == 'committed' for r in records):
            fail('committed result never runs again')
        starts = sum(r['started'] is not False for r in records)
        if starts >= 2:
            fail('two-call cap reached')
        attempt = max(r['attempt'] for r in records) + 1
        schedule = cell / 'schedule' / (job + '.json')
        planned = load(schedule)
        if planned['attempt'] < attempt:
            atomic(schedule, {'attempt': attempt, 'status': 'reserved'}, replace=True)
        publish(row, cell, job, attempt)


try:
    main()
except (RuntimeError, OSError, ValueError, KeyError) as e:
    print(str(e), file=sys.stderr)
    sys.exit(2)
PY
