#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
exec python3 - << 'PY'
import datetime, hashlib, json, os, subprocess, sys, tempfile, threading, time
from pathlib import Path

ROOT = Path.cwd()
PROGRAM = ROOT / 'scripts/dispatch.sh'
CORES = ('L0', 'R0', 'L1', 'R1', 'L2', 'R2')
E = 'E-0001'
FOOT = """
-- the rule of this dispatch --
This mail is a dispatch: one job from the processor named on its from: line. This rule is your whole rule for it.
1. Do the job above from this mail alone; open no other file for it.
2. Answer with ONE mail, to the processor that sent this one. Make it with one Write of the file
/mailbox/out/.send-ID.md
with this text, your answer taking the place of its last line and as many lines as it needs:
to: SENDER
re: ID
subject: return ID
---
YOUR ANSWER
Here ID is the value of this mail's id: line and SENDER the value of its from: line, each copied exactly.
3. Keep that mail within 8 KB (8,192 bytes).
4. Mail nobody else, and send no second mail about this job.
5. If you cannot do the job, say so, and why, in that one mail.
-- end of the rule --
"""
counts = {}
heads = 0
worlds = []
began = time.monotonic()


def check(ok, label, mark='other'):
    if not ok:
        raise AssertionError(mark + ': ' + label)
    counts[mark] = counts.get(mark, 0) + 1


def seat(p):
    return 'S Processor ' + str(p)


def core_seat(key):
    return 'S Core (' + key + ')'


def wait(test, label, seconds=5):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        if test():
            return
        time.sleep(0.01)
    raise AssertionError(label)


class World:
    def __init__(self, base, name):
        self.base = base / name
        self.root = self.base / 'repo'
        (self.root / 'jobs').mkdir(parents=True)
        self.desk = self.base / 'desk'
        for name_ in ['manager'] + ['processor-' + str(p) for p in range(4)]:
            (self.desk / 'cells' / name_).mkdir(parents=True)
        self.boxes = {}
        for name_ in ['S Manager'] + [seat(p) for p in range(4)] + [core_seat(k) for k in CORES]:
            box = self.base / 'mail' / str(len(self.boxes))
            for sub in ('in', 'out', 'answers', 'sent'):
                (box / sub).mkdir(parents=True)
            self.boxes[name_] = box
        self.clock = '2026-11-26T11:00:00Z'
        self.count, self.jobs = 0, 0
        self.refuse, self.hold = set(), set()
        self.delivered, self.confirmed = [], {}
        self.stopping = False
        self.thread = threading.Thread(target=self.carry, daemon=True)
        self.thread.start()
        worlds.append(self)

    def carry(self):
        while not self.stopping:
            for name, box in list(self.boxes.items()):
                for path in sorted((box / 'out').iterdir()):
                    if path.name.startswith('.workplace-read-'):
                        self.confirmed[(name, path.name[len('.workplace-read-'):])] = path.read_text()
                        path.unlink()
                    elif not path.name.startswith('.') and path.name.endswith('.md') and path.name[:-3] not in self.hold:
                        self.deliver(name, box, path)
            time.sleep(0.005)

    def deliver(self, sender, box, path):
        text = path.read_text()
        fields = {}
        for line in text.split('\n---\n', 1)[0].split('\n'):
            key, _, value = line.partition(': ')
            fields[key] = value
        readers = [name.strip() for name in fields['to'].split(',')]
        if any(reader in self.refuse or reader not in self.boxes for reader in readers):
            reply = 'refused the reach of ' + sender + ' does not include ' + ', '.join(readers) + '\n'
        else:
            self.count += 1
            mail_id = self.clock.replace('-', '').replace(':', '') + '-' + str(self.count).zfill(6)
            delivered = 'id: ' + mail_id + '\nat: ' + self.clock + '\nfrom: ' + sender + '\n' + text
            for reader in readers:
                (self.boxes[reader] / 'in' / (mail_id + '.md')).write_text(delivered)
            (box / 'sent' / (mail_id + '.md')).write_text(delivered)
            self.delivered.append({'id': mail_id, 'from': sender, 'to': readers, 're': fields.get('re'),
                                   'request': path.name[:-3], 'text': delivered, 'sent': text})
            reply = 'ok ' + mail_id + '\n'
        draft = box / 'answers' / ('.' + path.name)
        draft.write_text(reply)
        draft.rename(box / 'answers' / path.name)
        path.unlink()

    def at(self, moment):
        self.clock = '2026-11-26T' + (moment + ':00' if len(moment) == 5 else moment) + 'Z'

    def env(self, p=None, wait=3):
        env = {**os.environ, 'MATRIX_PROTOCOL_ROOT': str(self.root), 'MATRIX_DESK': str(self.desk),
               'MATRIX_NOW': self.clock, 'MATRIX_CARRIER_WAIT': str(wait)}
        env.pop('MATRIX_CORE_MAILBOX', None)
        if hasattr(self, 'core_mount'):
            env['MATRIX_CORE_MAILBOX'] = self.core_mount
        if p is not None:
            env['MATRIX_MAILBOX'] = str(self.boxes[seat(p)])
        return env

    def run(self, *args, p=None, wait=3, status=None):
        result = subprocess.run(['bash', str(PROGRAM), *map(str, args)], cwd=ROOT, env=self.env(p, wait),
                                capture_output=True, text=True, timeout=30)
        if status is None and result.returncode == 2:
            raise AssertionError('fault in ' + ' '.join(map(str, args)) + ':\n' + result.stdout + result.stderr)
        return result

    def act(self, verb, p, *args, wait=3):
        global heads
        result = self.run(verb, 'P' + str(p), E, *args, p=p, wait=wait)
        lines = result.stdout.split('\n')
        if [line.split(' ', 1)[0] for line in lines[:6]] != list(CORES) or not lines[6].startswith(seat(p) + ' at '):
            raise AssertionError('output does not open with the six lines and the count:\n' + result.stdout)
        heads += 1
        return result

    def job(self, text='job: read the subject below and answer the question\nsubject: a short text\n'):
        self.jobs += 1
        path = self.base / ('job-' + str(self.jobs) + '.md')
        path.write_text(text)
        return path

    def freeze(self, p, text='my frozen reading\n'):
        path = self.desk / 'cells' / ('processor-' + str(p)) / (E + '.frozen.md')
        path.write_text(text)
        return self.act('freeze', p, path)

    def log(self, p):
        path = self.desk / 'cells' / ('processor-' + str(p)) / 'dispatch' / (E + '.jsonl')
        return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []

    def next_ident(self, p):
        return E + '.P' + str(p) + '.' + str(1 + sum(1 for e in self.log(p) if e['kind'] == 'dispatch')).zfill(2)

    def last_ident(self, p, key):
        return [e['id'] for e in self.log(p) if e['kind'] == 'dispatch' and e['core'] == key][-1]

    def dispatch(self, p, key, minutes=None, text=None, wait=3):
        args = [key, self.job() if text is None else self.job(text)] + ([minutes] if minutes is not None else [])
        return self.act('dispatch', p, *args, wait=wait)

    def mail_of(self, request):
        return next(m for m in self.delivered if m['request'] == request)

    def core_returns(self, key, p, ident=None, body='my reading\n', sender=None, named=None, to=None, name=None, size=None):
        ident = ident or self.last_ident(p, key)
        named = self.mail_of('dispatch-' + ident)['id'] if named is None else named
        box = self.boxes[sender or core_seat(key)]
        name = name or named or ident + '.noreply'
        text = 'to: ' + (to or seat(p)) + '\n' + ('re: ' + named + '\n' if named else '') + 'subject: return ' + str(named) + '\n---\n'
        text += body if size is None else 'r' * (size - len(text.encode()) - 1) + '\n'
        draft = box / 'out' / ('.' + name + '.draft')
        draft.write_text(text)
        draft.rename(box / 'out' / (name + '.md'))
        answer = box / 'answers' / (name + '.md')
        wait(answer.exists, 'core return not carried: ' + name)
        return answer.read_text().split()[1]

    def release(self, p, key, how):
        request = 'dispatch-' + self.last_ident(p, key)
        if how == 'refused':
            self.refuse.add(core_seat(key))
        self.hold.discard(request)
        wait((self.boxes[seat(p)] / 'answers' / (request + '.md')).exists, 'carrier did not answer ' + request)
        self.refuse.discard(core_seat(key))

    def stop(self):
        self.stopping = True
        self.thread.join(timeout=2)


def expect(result, want, label, mark):
    if want == 'ok':
        check(result.returncode == 0, label + ': exit 0\n' + result.stdout, mark)
    elif want.startswith('refused: '):
        check(result.returncode == 1 and want[len('refused: '):] in result.stdout, label + ': ' + want + '\n' + result.stdout, mark)
    else:
        check(result.returncode == 0 and want in result.stdout, label + ': ' + want + '\n' + result.stdout, mark)


def play(world, steps, label, mark):
    for number, (moment, p, action, want) in enumerate(steps, 1):
        world.at(moment)
        verb, *rest = action.split()
        name = label + ', step ' + str(number) + ' (' + moment + ' P' + str(p) + ' ' + action + ')'
        if verb == 'dispatch':
            result = world.dispatch(p, rest[0], *rest[1:])
        elif verb == 'dispatch-held':
            world.hold.add('dispatch-' + world.next_ident(p))
            result = world.dispatch(p, rest[0], wait=0.2)
        elif verb == 'release':
            world.release(p, rest[0], rest[1])
            continue
        elif verb == 'return':
            mail_id = world.core_returns(rest[0], p)
            result = world.act('return', p, mail_id)
        elif verb == 'withdraw':
            result = world.act('withdraw', p, world.last_ident(p, rest[0]))
        else:
            result = world.act(verb, p, *rest)
        expect(result, want, name, mark)


with tempfile.TemporaryDirectory(prefix='matrix-dispatch-') as directory:
    base = Path(directory)
    try:
        # C1. The cap of two and the drain, over a table of cases; each case runs in a world of its own.
        two_of = {
            'return': [('11:01', 0, 'return L0', 'ok'), ('11:02', 0, 'return R0', 'ok')],
            'withdrawal': [('11:01', 0, 'withdraw L0', 'ok'), ('11:02', 0, 'withdraw R0', 'ok')],
            'time limit': [('11:01', 0, 'state', '1 open'), ('11:02', 0, 'state', '0 open')],
            "the carrier's refusal": [('11:01', 0, 'release L0 refused', ''), ('11:02', 0, 'release R0 refused', '')],
        }
        holds = {'return': ('dispatch L0', 'dispatch R0'), 'withdrawal': ('dispatch L0', 'dispatch R0'),
                 'time limit': ('dispatch L0 1', 'dispatch R0 2'), "the carrier's refusal": ('dispatch-held L0', 'dispatch-held R0')}
        cases = [
            ('one core held, freed by its return, held again', [
                ('11:00', 0, 'dispatch L0', 'ok'),
                ('11:00', 0, 'state', '1 open (E-0001.P0.01 on L0); you may dispatch'),
                ('11:01', 0, 'return L0', 'ok'),
                ('11:01', 0, 'state', '0 open; you may dispatch'),
                ('11:01', 0, 'dispatch L0', 'ok'),
                ('11:01', 0, 'state', '1 open (E-0001.P0.02 on L0); you may dispatch'),
            ]),
            ('a busy core refuses every other processor', [
                ('11:00', 0, 'dispatch L0', 'ok'),
                ('11:00', 1, 'dispatch L0', 'refused: L0 is busy since 2026-11-26T11:00:00Z for S Processor 0'),
                ('11:00', 1, 'dispatch R0', 'ok'),
            ]),
            ('a time limit that ends at the moment of the next dispatch ends first', [
                ('11:00', 0, 'dispatch L0 1', 'ok'),
                ('11:01', 0, 'dispatch R0', 'ok'),
                ('11:01', 0, 'state', '1 open (E-0001.P0.02 on R0); you may dispatch'),
                ('11:01', 0, 'dispatch L1', 'ok'),
                ('11:01', 0, 'state', '2 open (E-0001.P0.02 on R0, E-0001.P0.03 on L1); draining'),
            ]),
            ('draining binds only the processor that holds two', [
                ('11:00', 0, 'dispatch L0', 'ok'),
                ('11:00', 0, 'dispatch R0', 'ok'),
                ('11:00', 1, 'dispatch L1', 'ok'),
                ('11:00', 1, 'state', '1 open (E-0001.P1.01 on L1); you may dispatch'),
            ]),
        ]
        for how, ends in two_of.items():
            first, second = holds[how]
            cases.append(('two cores held, freed by ' + how, [
                ('11:00', 0, first, 'ok'),
                ('11:00', 0, second, 'ok'),
                ('11:00', 0, 'state', '2 open (E-0001.P0.01 on L0, E-0001.P0.02 on R0); draining: no dispatch until both are free'),
                ('11:00', 0, 'dispatch L1', 'refused: draining'),
                ends[0],
                ('11:01', 0, 'state', '1 open (E-0001.P0.02 on R0); draining: no dispatch until it is free'),
                ('11:01', 0, 'dispatch L1', 'refused: draining'),
                ends[1],
                ('11:02', 0, 'state', '0 open; you may dispatch'),
                ('11:02', 0, 'dispatch L1', 'ok'),
            ]))
            single = {'return': [('11:01', 0, 'return L0', 'ok')], 'withdrawal': [('11:01', 0, 'withdraw L0', 'ok')],
                      'time limit': [], "the carrier's refusal": [('11:01', 0, 'release L0 refused', '')]}[how]
            cases.append(('one core held, freed by ' + how + ', never draining', [
                ('11:00', 0, first, 'ok'),
                ('11:00', 0, 'state', '1 open (E-0001.P0.01 on L0); you may dispatch'),
            ] + single + [
                ('11:01', 0, 'state', '0 open; you may dispatch'),
                ('11:01', 0, 'dispatch L0', 'ok'),
            ]))
        for number, (label, steps) in enumerate(cases):
            world = World(base, 'c1-' + str(number))
            for p in range(4):
                world.freeze(p)
            play(world, steps, 'C1 ' + label, 'C1')
            world.stop()
        c1_cases = len(cases)

        # C2. Two dispatches for one core at the same moment: one wins, the other is refused.
        world = World(base, 'c2')
        for p in range(4):
            world.freeze(p)
        start = datetime.datetime(2026, 11, 26, 11, 0, tzinfo=datetime.timezone.utc)
        together = 0
        for trial in range(200):
            world.clock = (start + datetime.timedelta(minutes=31 * trial)).strftime('%Y-%m-%dT%H:%M:%SZ')
            key, pair = CORES[trial % 6], (trial % 4, (trial + 1) % 4)
            runs = [(p, subprocess.Popen(['bash', str(PROGRAM), 'dispatch', 'P' + str(p), E, key, str(world.job())], cwd=ROOT,
                                         env=world.env(p), stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)) for p in pair]
            together += all(run.poll() is None for _, run in runs)
            ended = [(p,) + run.communicate(timeout=30) for p, run in runs]
            ended = [(p, run.returncode, out, err) for (p, out, err), (_, run) in zip(ended, runs)]
            won = [p for p, status, out, err in ended if status == 0 and 'dispatched ' in out]
            lost = [p for p, status, out, err in ended if status == 1 and 'refused: ' + key + ' is busy since ' + world.clock in out]
            check(len(won) == 1 and len(lost) == 1, 'trial ' + str(trial) + ': ' + repr(ended), 'C2')
        made = [e for p in range(4) for e in world.log(p) if e['kind'] == 'dispatch']
        check(len(made) == 200 and len({e['at'] for e in made}) == 200, 'one dispatch recorded per trial', 'C2')
        world.stop()
        world = World(base, 'c1-race')
        world.freeze(0)
        for trial in range(50):
            world.clock = (start + datetime.timedelta(minutes=31 * trial)).strftime('%Y-%m-%dT%H:%M:%SZ')
            expect(world.dispatch(0, 'L0'), 'ok', 'C1 cap race ' + str(trial) + ', first core', 'C1')
            runs = [subprocess.Popen(['bash', str(PROGRAM), 'dispatch', 'P0', E, key, str(world.job())], cwd=ROOT, env=world.env(0),
                                     stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) for key in ('R0', 'L1')]
            ended = [run.communicate(timeout=30) + (run.returncode,) for run in runs]
            check(sorted(status for _, _, status in ended) == [0, 1] and any('draining' in out for out, _, status in ended if status == 1),
                  'C1 cap race ' + str(trial) + ': two dispatches at once from a processor holding one core: ' + repr(ended), 'C1')
        check(sum(1 for e in world.log(0) if e['kind'] == 'dispatch') == 100, 'two dispatches recorded per cap race', 'C1')
        world.stop()

        # C3. The three states of a core, with a late return.
        world = World(base, 'c3')
        for p in range(4):
            world.freeze(p)
        check('L0 available, no dispatch on record' in world.act('state', 2).stdout, 'available before any dispatch', 'C3')
        world.dispatch(1, 'L0', 1)
        world.at('11:00:30')
        check('L0 busy since 2026-11-26T11:00:00Z for S Processor 1, E-0001.P1.01 until 2026-11-26T11:01:00Z' in world.act('state', 2).stdout, 'busy, for its dispatcher, seen by another processor', 'C3')
        world.at('11:02')
        check('L0 silent since 2026-11-26T11:01:00Z: E-0001.P1.01 ended by its time limit with no return' in world.act('state', 2).stdout, 'silent after its time limit', 'C3')
        world.at('11:03')
        late = world.act('return', 1, world.core_returns('L0', 1))
        check(late.returncode == 0 and 'it is late, after the time limit at 2026-11-26T11:01:00Z' in late.stdout, 'a return after the time limit is recorded late', 'C3')
        check('L0 available since 2026-11-26T11:01:00Z' in world.act('state', 2).stdout, 'a late return makes a silent core available since its last end', 'C3')
        recorded = [e for e in world.log(1) if e['kind'] == 'return'][-1]
        check(recorded['late'] is True and recorded['after'] == 'time limit' and recorded['arrived'] == '2026-11-26T11:03:00Z', 'the late return keeps its end and its arrival', 'C3')
        world.at('11:04')
        world.dispatch(2, 'R0', 1)
        world.at('11:06')
        warning = 'R0 is silent since 2026-11-26T11:05:00Z, and this dispatch goes to it'
        world.hold.add('dispatch-E-0001.P3.01')
        run = subprocess.Popen(['bash', str(PROGRAM), 'dispatch', 'P3', E, 'R0', str(world.job())], cwd=ROOT, env=world.env(3, wait=8),
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        early = []
        for line in run.stdout:
            early.append(line)
            if warning in line:
                break
        waiting = run.poll() is None
        world.hold.discard('dispatch-E-0001.P3.01')
        rest = run.communicate(timeout=30)[0]
        text = ''.join(early) + rest
        check(waiting and early[0].startswith('L0 ') and any(warning in line for line in early), 'the program says that the core is silent before the carrier has its mail', 'C3')
        check(run.returncode == 0 and text.find(warning) < text.find('dispatched E-0001.P3.01'), 'a silent core may be dispatched to, and the warning comes before the send', 'C3')
        check('R0 busy since 2026-11-26T11:06:00Z for S Processor 3' in text, 'the silent core is busy for its new dispatcher', 'C3')
        world.at('11:07')
        crossed = world.act('return', 2, world.core_returns('R0', 2))
        check('it is late' in crossed.stdout and 'R0 busy since 2026-11-26T11:06:00Z for S Processor 3' in crossed.stdout, 'a late return leaves the core busy for its new dispatcher', 'C3')
        check(not any(e['kind'] == 'line' and e['topic'] == 'available' for e in world.log(2)), 'and writes no available line for a busy core', 'C3')
        world.dispatch(0, 'L1')
        world.at('11:08')
        world.act('withdraw', 0, world.last_ident(0, 'L1'))
        world.at('11:09')
        after = world.act('return', 0, world.core_returns('L1', 0))
        check('it is late, after the withdrawal at 2026-11-26T11:08:00Z' in after.stdout and 'L1 available since 2026-11-26T11:08:00Z' in after.stdout, 'a return after a withdrawal is late too', 'C3')
        world.stop()

        # C4. A halted row refuses a dispatch.
        world = World(base, 'c4')
        world.freeze(0)
        manager, lead = world.root / 'jobs/row-1-halt-manager', world.root / 'jobs/row-1-halt-dl'
        manager.mkdir()
        lead.mkdir()
        (manager / 'HALT').write_text('{"halt": true}\n')
        expect(world.dispatch(0, 'L1'), 'refused: row 1 stands halted (manager)', 'C4 the Manager halt refuses L1', 'C4')
        expect(world.dispatch(0, 'R1'), 'refused: row 1 stands halted (manager)', 'C4 the Manager halt refuses R1', 'C4')
        (lead / 'HALT').write_text('{"halt": true}\n')
        expect(world.dispatch(0, 'L1'), 'refused: row 1 stands halted (manager and dl)', 'C4 both halts', 'C4')
        (manager / 'HALT').unlink()
        expect(world.dispatch(0, 'R1'), 'refused: row 1 stands halted (dl)', "C4 the lead's halt stands alone", 'C4')
        for row in '02':
            halt = world.root / ('jobs/row-' + row + '-halt-manager')
            halt.mkdir()
            (halt / 'HALT').write_text('{"halt": true}\n')
            for side in 'LR':
                expect(world.dispatch(0, side + row), 'refused: row ' + row + ' stands halted (manager)', 'C4 row ' + row + ' halted', 'C4')
            (halt / 'HALT').unlink()
        expect(world.dispatch(0, 'L0'), 'ok', 'C4 another row is not halted', 'C4')
        (lead / 'HALT').unlink()
        expect(world.dispatch(0, 'L1'), 'ok', 'C4 a row whose halts are lifted takes a dispatch', 'C4')
        check([e['core'] for e in world.log(0) if e['kind'] == 'dispatch'] == ['L0', 'L1'], 'a refused dispatch leaves no record', 'C4')
        world.stop()

        # C5. The room-chat.
        world = World(base, 'c5')
        lines = [('11:01', 0, 'P0 needs one core for 20 minutes'), ('11:02', 2, 'P2 can wait'), ('11:03', 1, 'P1 takes R1 now'),
                 ('11:04', 3, 'P3 needs none'), ('11:05', 0, 'P0 is done with L0')]
        for moment, p, text in lines:
            world.at(moment)
            expect(world.act('say', p, 'cores', text), 'ok', 'C5 a line about the cores before any freeze', 'C5')
        world.at('11:06')
        for reader in (1, 3):
            shown = world.act('read', reader).stdout.splitlines()
            got = [line.split(' [cores] ', 1)[1] for line in shown if ' [cores] ' in line]
            want = [text for moment, p, text in lines if p != reader]
            check(got == want, 'four logs merge by time for P' + str(reader) + ': ' + repr(got), 'C5')
            check(all(seat(reader) + ' [cores]' not in line for line in shown), 'a reader is not shown its own lines', 'C5')
        world.at('11:07')
        check(world.act('read', 1).stdout.count(' [cores] ') == 0, 'a line is shown to a reader once', 'C5')
        expect(world.act('say', 0, 'cores', 'x' * 280), 'ok', 'C5 280 bytes', 'C5')
        expect(world.act('say', 0, 'cores', 'x' * 281), 'refused: at most 280 bytes, and this one holds 281', 'C5 281 bytes', 'C5')
        expect(world.act('say', 0, 'cores', 'é' * 140), 'ok', 'C5 280 bytes in 140 characters', 'C5')
        expect(world.act('say', 0, 'cores', 'é' * 140 + 'x'), 'refused: this one holds 281', 'C5 281 bytes in 141 characters', 'C5')
        expect(world.act('say', 0, 'cores', 'one\ntwo'), 'refused: one line of text', 'C5 two lines', 'C5')
        expect(world.act('say', 0, 'cores', 'one\u2028two'), 'refused: one line of text', 'C5 a line separator', 'C5')
        expect(world.act('say', 0, 'subject', 'the subject reads as a farewell'), 'refused: waits for your freeze', 'C5 a line about the subject before the writer freezes', 'C5')
        world.at('11:08')
        world.freeze(0)
        world.freeze(2)
        world.at('11:09')
        expect(world.act('say', 0, 'subject', 'the subject reads as a farewell'), 'ok', 'C5 a line about the subject after the freeze', 'C5')
        world.at('11:10')
        before = world.act('read', 1).stdout
        check('the subject reads as a farewell' not in before and '1 line about the subject is withheld until your freeze' in before, 'withheld from a reader before its freeze', 'C5')
        check(' [freeze] froze its reading: sha256 ' in before, 'the freeze marks stand in the chat for every reader', 'C5')
        frozen = world.act('read', 2).stdout
        check('S Processor 0 [subject] the subject reads as a farewell' in frozen, 'shown to a reader whose freeze stands', 'C5')
        world.at('11:11')
        world.freeze(1)
        after = world.act('read', 1).stdout
        check(after.count('the subject reads as a farewell') == 1 and 'withheld' not in after, 'shown to the reader after its own freeze', 'C5')
        check('farewell' not in world.act('read', 1).stdout and 'farewell' not in world.act('read', 2).stdout, 'and shown once', 'C5')
        world.at('11:12')
        world.act('say', 3, 'cores', 'P3 asks for L2 next')
        shown = world.dispatch(1, 'L2').stdout
        check('S Processor 3 [cores] P3 asks for L2 next' in shown and shown.find('dispatched ') < shown.find('P3 asks'), 'unseen lines follow a dispatch', 'C5')
        check('P3 asks for L2 next' not in world.act('read', 1).stdout, 'and are not shown again', 'C5')
        world.at('11:13')
        cores_room = world.act('read', 0).stdout
        check('room-chat of the cores in E-0001, 1 unseen line' in cores_room and 'S Core (L2) [busy] busy until further notice' in cores_room, "the cores' room shows the busy line of a dispatch", 'C5')
        world.act('return', 1, world.core_returns('L2', 1))
        check('S Core (L2) [available] available until further notice' in world.act('read', 0).stdout, "the cores' room shows the available line of a return", 'C5')
        world.stop()

        # C6. The hand-in.
        world = World(base, 'c6')
        check(world.run('assign', E, '0,1,2', '30').returncode == 0, 'the Manager records the assignment', 'C6')
        stands = world.run('assign', E, '0,1,3', '30')
        check(stands.returncode == 1 and 'stands since' in stands.stdout, 'an assignment record is not changed', 'C6')
        result = world.desk / 'cells/processor-0' / (E + '.result.md')
        result.write_text('the result of processor 0\n')
        world.freeze(0)
        world.freeze(1)
        world.dispatch(0, 'L0')
        expect(world.act('hand-in', 0, result), 'refused: you hold 1 open dispatch: E-0001.P0.01', 'C6 refused with an open dispatch', 'C6')
        world.act('return', 0, world.core_returns('L0', 0))
        expect(world.act('hand-in', 0, result), 'refused: the freeze of S Processor 2 is missing, and the assignment runs until 2026-11-26T11:30:00Z', 'C6 refused while a used processor has not frozen', 'C6')
        outside = world.base / 'result.md'
        outside.write_text('not in a cell\n')
        world.at('11:30')
        expect(world.act('hand-in', 0, outside), 'refused: is not in your cell', 'C6 the result stands in the processor cell', 'C6')
        expect(world.act('hand-in', 3, outside), 'refused: the assignment of E-0001 does not use S Processor 3', 'C6 an unused processor hands in nothing', 'C6')
        handed = world.act('hand-in', 0, result)
        expect(handed, 'ok', 'C6 allowed when the assignment time is up', 'C6')
        mail = world.mail_of('hand-in-' + E + '.P0')
        check(mail['to'] == ['S Manager'] and 'sha256: ' + hashlib.sha256(result.read_bytes()).hexdigest() in mail['text'] and 'S Processor 2' in mail['text'], 'the hand-in names its result with its sha256 and the missing freeze', 'C6')
        expect(world.act('hand-in', 0, result), 'refused: a processor hands in once', 'C6 once', 'C6')
        mine = world.desk / 'cells/processor-1' / (E + '.result.md')
        mine.write_text('the result of processor 1\n')
        note = world.base / 'note.md'
        note.write_text('n' * 13000)
        big = world.act('hand-in', 1, mine, note)
        size = int(big.stdout.split('this one holds ')[1].split()[0])
        note.write_text('n' * (13000 - (size - 12289)))
        expect(world.act('hand-in', 1, mine, note), 'refused: a hand-in holds at most 12 KB (12,288 bytes), and this one holds 12289', 'C6 12,289 bytes', 'C6')
        note.write_text('n' * (13000 - (size - 12288)))
        expect(world.act('hand-in', 1, mine, note), '12288 bytes of mail', 'C6 12,288 bytes', 'C6')
        check(len(world.mail_of('hand-in-' + E + '.P1')['sent'].encode()) == 12288, 'the carrier received 12,288 bytes', 'C6')
        world.stop()
        world = World(base, 'c6-early')
        world.run('assign', E, '0,1', '30')
        world.freeze(0)
        world.freeze(1)
        world.at('11:05')
        early = world.desk / 'cells/processor-0' / (E + '.result.md')
        early.write_text('done early\n')
        expect(world.act('hand-in', 0, early), 'ok', 'C6 allowed before the time is up when every used freeze stands', 'C6')
        world.at('11:06')
        world.dispatch(1, 'L0', 30)
        world.at('11:31')
        late = world.desk / 'cells/processor-1' / (E + '.result.md')
        late.write_text('done late\n')
        expect(world.act('hand-in', 1, late), 'refused: you hold 1 open dispatch: E-0001.P1.01', 'C6 an open dispatch refuses after the time is up too', 'C6')
        world.act('withdraw', 1, 'E-0001.P1.01')
        world.refuse.add('S Manager')
        expect(world.act('hand-in', 1, late), 'the carrier refused it', 'C6 a hand-in that the carrier refuses', 'C6')
        world.refuse.discard('S Manager')
        expect(world.act('hand-in', 1, late), 'ok', 'C6 may be sent again', 'C6')
        check(world.mail_of('hand-in-' + E + '.P1.2')['to'] == ['S Manager'], 'under a new request name', 'C6')
        world.stop()

        # C7. The 32 KB of a dispatch, and the fixed foot byte for byte.
        world = World(base, 'c7')
        world.freeze(0)
        world.freeze(3)
        big = world.dispatch(0, 'L0', text='j' * 40000 + '\n')
        size = int(big.stdout.split('this one holds ')[1].split()[0])
        expect(world.dispatch(0, 'L0', text='j' * (40000 - (size - 32769)) + '\n'), 'refused: a dispatch holds at most 32 KB (32,768 bytes), and this one holds 32769', 'C7 32,769 bytes', 'C7')
        expect(world.dispatch(0, 'L0', text='j' * (40000 - (size - 32768)) + '\n'), '32768 bytes', 'C7 32,768 bytes', 'C7')
        check(len(world.mail_of('dispatch-E-0001.P0.01')['sent'].encode()) == 32768, 'the carrier received 32,768 bytes', 'C7')
        task = 'job: read the poem below as a farewell\nsubject:\nthe sea is calm tonight\n'
        world.dispatch(3, 'R2', 15, text=task)
        sent = world.mail_of('dispatch-E-0001.P3.01')['sent']
        check(sent == 'to: S Core (R2)\nsubject: dispatch E-0001.P3.01: answer within 15 minutes, by 2026-11-26T11:15:00Z\n---\n' + task + FOOT, 'the dispatch is its head, the job whole and the foot, byte for byte', 'C7')
        check(world.mail_of('dispatch-E-0001.P0.01')['sent'].endswith(FOOT), 'the same foot ends a dispatch of another processor to another core', 'C7')
        world.stop()

        world = World(base, 'portable-mailbox')
        world.core_mount = '/matrix/core mailbox'
        world.freeze(0)
        expect(world.dispatch(0, 'R0'), 'ok', 'custom recipient mount', 'C7')
        sent = world.mail_of('dispatch-E-0001.P0.01')['sent']
        check(sent.endswith(FOOT.replace('/mailbox/out/', '/matrix/core mailbox/out/')), 'footer uses the recipient mount', 'C7')
        check(str(world.boxes[seat(0)]) not in sent, 'sender mailbox path stays local', 'C7')
        world.stop()

        # The time limit, the return's checks, the withdrawal, a silent carrier and the read confirmation.
        world = World(base, 'acts')
        world.freeze(0)
        world.freeze(1)
        expect(world.dispatch(2, 'L2'), 'refused: your first dispatch comes after your freeze', 'a dispatch before the freeze', 'limits')
        check(not world.log(2), 'leaves no record', 'limits')
        expect(world.dispatch(0, 'L0', 31), 'refused: a time limit is 1 to 30 minutes', 'time limit 31', 'limits')
        expect(world.dispatch(0, 'L0', 0), 'refused: a time limit is 1 to 30 minutes', 'time limit 0', 'limits')
        expect(world.dispatch(0, 'L0', 30), 'until 2026-11-26T11:30:00Z', 'time limit 30', 'limits')
        expect(world.dispatch(0, 'R0'), 'until 2026-11-26T11:10:00Z', 'ten minutes unless the processor says otherwise', 'limits')
        named = world.mail_of('dispatch-E-0001.P0.01')['id']
        wrong = world.core_returns('L0', 0, sender=core_seat('R0'), named=named, name='wrong-sender')
        expect(world.act('return', 0, wrong), 'refused: comes from S Core (R0), and E-0001.P0.01 went to S Core (L0)', 'a return from another core', 'returns')
        unnamed = world.core_returns('L0', 0, named='', name='no-re')
        expect(world.act('return', 0, unnamed), 'refused: has no re: line', 'a return without re:', 'returns')
        stray = world.core_returns('L0', 0, named='20261126T000000Z-999999', name='stray')
        expect(world.act('return', 0, stray), 'refused: re: 20261126T000000Z-999999 names no dispatch of yours', 'a return naming no dispatch', 'returns')
        foreign = world.core_returns('L0', 0, named=named, to=seat(1), name='to-another')
        expect(world.act('return', 1, foreign), 'refused: names no dispatch of yours', 'a return of another processor dispatch', 'returns')
        world.at('11:01')
        big = world.core_returns('L0', 0, body='r' * 9000 + '\n')
        recorded = world.act('return', 0, big)
        expect(recorded, 'over the 8 KB that the dispatch asked', 'a return over 8 KB is recorded and marked', 'returns')
        data = (world.boxes[seat(0)] / 'in' / (big + '.md')).read_bytes()
        wait(lambda: (seat(0), big) in world.confirmed, 'read confirmation not written')
        check(world.confirmed[(seat(0), big)] == hashlib.sha256(data).hexdigest() + '  -\n', 'the read is confirmed as the mailbox page says, by the sha256 of the letter', 'returns')
        expect(world.act('return', 0, big), 'stands recorded since 2026-11-26T11:01:00Z', 'the same return twice', 'returns')
        second = world.core_returns('L0', 0, name='second')
        expect(world.act('return', 0, second), 'refused: is a second mail', 'a second return', 'returns')
        withdrawn = world.act('withdraw', 0, world.last_ident(0, 'R0'))
        expect(withdrawn, 'withdrew E-0001.P0.02', 'withdraw', 'withdrawal')
        told = world.mail_of('withdraw-E-0001.P0.02')
        check(told['to'] == [core_seat('R0')] and told['re'] == world.mail_of('dispatch-E-0001.P0.02')['id'] and 'Send no answer to this mail.' in told['text'], 'the core is told by one mail that asks for no answer', 'withdrawal')
        expect(world.act('withdraw', 0, 'E-0001.P0.02'), 'refused: has ended by its withdrawal', 'withdraw twice', 'withdrawal')
        expect(world.act('withdraw', 1, 'E-0001.P0.01'), 'refused: is no dispatch of yours', 'withdraw another processor dispatch', 'withdrawal')
        world.at('11:02')
        world.hold.add('dispatch-E-0001.P1.01')
        pending = world.dispatch(1, 'L1', wait=0.2)
        expect(pending, 'the carrier has not answered dispatch-E-0001.P1.01 yet', 'a carrier that does not answer', 'carrier')
        check('L1 busy since 2026-11-26T11:02:00Z for S Processor 1, E-0001.P1.01 until 2026-11-26T11:12:00Z, the carrier not yet answered' in pending.stdout, 'the core shows busy while the answer is awaited', 'carrier')
        world.hold.discard('dispatch-E-0001.P1.01')
        wait((world.boxes[seat(1)] / 'answers/dispatch-E-0001.P1.01.md').exists, 'held answer')
        settled = world.act('state', 1)
        check('the carrier not yet answered' not in settled.stdout and any(e['kind'] == 'carrier' and e['answer'] == 'ok' for e in world.log(1)), 'a late answer is recorded at the next act', 'carrier')
        world.stop()

        world = World(base, 'bounds')
        world.freeze(0)
        world.dispatch(0, 'L0')
        world.dispatch(0, 'R0')
        exact = world.act('return', 0, world.core_returns('L0', 0, size=8192))
        check('8192 bytes as the core wrote it' in exact.stdout and 'over the 8 KB' not in exact.stdout, 'a return of 8,192 bytes as written keeps to the 8 KB', '8 KB')
        over = world.act('return', 0, world.core_returns('R0', 0, size=8193))
        check('8193 bytes as the core wrote it, over the 8 KB' in over.stdout, 'a return of 8,193 bytes is marked over', '8 KB')
        check([(e['written'], e['over']) for e in world.log(0) if e['kind'] == 'return'] == [(8192, False), (8193, True)], 'and the records say so', '8 KB')
        world.hold.add('dispatch-E-0001.P0.03')
        world.dispatch(0, 'L2', 1, wait=0.2)
        world.at('11:03')
        world.release(0, 'L2', 'refused')
        settled = world.act('state', 0).stdout
        check('L2 available since 2026-11-26T11:01:00Z' in settled and 'silent' not in settled, 'a refusal recorded after the time limit ends the dispatch as refused, not silent', 'carrier')
        wrong = world.run('state', 'P1', E, p=0, status=2)
        check(wrong.returncode == 2 and 'this mailbox sends as S Processor 0, not as S Processor 1' in wrong.stderr, "a processor acts only from its own seat's mailbox", 'identity')
        world.stop()

        # The record of an eval, for the Manager's one synthesis pass.
        world = World(base, 'record')
        world.run('assign', E, '0,1', '45')
        world.freeze(0)
        world.dispatch(0, 'R2', 1)
        world.act('say', 0, 'cores', 'R2 is mine for a minute')
        world.at('11:05')
        shown = world.run('record', E).stdout
        check('cores that stayed silent: R2 (E-0001.P0.01)' in shown and 'R2 is mine for a minute' in shown and 'assignment: processors 0,1' in shown, 'the record names the silent core, the assignment and the chat', 'record')
        check(world.run('dispatch', 'P0', E, status=2).returncode == 2 and world.run('say', 'P9', E, 'cores', 'x', status=2).returncode == 2, 'malformed calls are faults', 'record')
        world.stop()

        check(heads > 0, 'every processor output opens with the six lines and the count', 'heads')
        print('PASS ' + str(sum(counts.values())) + ' stand-in dispatch assertions in ' + str(round(time.monotonic() - began, 3)) + 's; ' +
              ', '.join(k + ' ' + str(v) for k, v in sorted(counts.items())) + '; ' + str(heads) + ' outputs open with the six lines; C1 ' +
              str(c1_cases) + ' cases; C2 200 trials, ' + str(together) + ' with both processes alive at once; no seat, mailbox or pane')
    finally:
        for world in worlds:
            world.stopping = True
PY
