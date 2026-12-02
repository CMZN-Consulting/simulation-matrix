#!/usr/bin/env bash
set -euo pipefail
MATRIX_DISPATCH_ENTRY="${BASH_SOURCE[0]}" exec python3 - "$@" << 'PY'
import contextlib, datetime, fcntl, hashlib, json, os, re, sys, time, unicodedata, uuid
from pathlib import Path

ROOT = Path(os.environ.get('MATRIX_PROTOCOL_ROOT', Path(os.environ['MATRIX_DISPATCH_ENTRY']).resolve().parent.parent)).resolve()
DESK = Path(os.environ.get('MATRIX_DESK', '../simulation-matrix-data'))
DESK = (DESK if DESK.is_absolute() else ROOT / DESK).resolve()
MAILBOX = Path(os.environ.get('MATRIX_MAILBOX', '/mailbox'))
# The recipient can have a different view of the filesystem from the sending processor.
core_mailbox = Path(os.environ.get('MATRIX_CORE_MAILBOX', '/mailbox'))
if not core_mailbox.is_absolute() or any(not c.isprintable() for c in str(core_mailbox)):
    sys.exit('MATRIX_CORE_MAILBOX must be an absolute, single-line path')
WAIT = float(os.environ.get('MATRIX_CARRIER_WAIT', '15'))
POLL = 0.05
CORES = ('L0', 'R0', 'L1', 'R1', 'L2', 'R2')
MANAGER = 'S Manager'
KB = 1024
LIMIT, LIMIT_MAX = 10, 30
DISPATCH_MAX, RETURN_ASK, HAND_IN_MAX, LINE_MAX = 32 * KB, 8 * KB, 12 * KB, 280
BUSY, AVAILABLE = 'busy until further notice', 'available until further notice'
EVAL = re.compile(r'E-[0-9]{4,}\Z')
FOOT = ('\n-- the rule of this dispatch --\n'
        'This mail is a dispatch: one job from the processor named on its from: line. '
        'This rule is your whole rule for it.\n'
        '1. Do the job above from this mail alone; open no other file for it.\n'
        '2. Answer with ONE mail, to the processor that sent this one. Make it with one Write of the file\n'
        + str(core_mailbox / 'out' / '.send-ID.md') + '\n'
        'with this text, your answer taking the place of its last line and as many lines as it needs:\n'
        'to: SENDER\n'
        're: ID\n'
        'subject: return ID\n'
        '---\n'
        'YOUR ANSWER\n'
        "Here ID is the value of this mail's id: line and SENDER the value of its from: line, each copied exactly.\n"
        '3. Keep that mail within 8 KB (8,192 bytes).\n'
        '4. Mail nobody else, and send no second mail about this job.\n'
        '5. If you cannot do the job, say so, and why, in that one mail.\n'
        '-- end of the rule --\n')


class Refused(Exception):
    pass


def fault(message):
    raise RuntimeError(message)


def utc(text):
    found = re.fullmatch(r'([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})(\.[0-9]{1,6})?Z', str(text))
    if not found:
        fault('a time is written in UTC, as 2000-01-01T00:00:00Z: ' + str(text))
    moment = datetime.datetime.strptime(found.group(1), '%Y-%m-%dT%H:%M:%S').replace(tzinfo=datetime.timezone.utc)
    return moment.replace(microsecond=int((found.group(2) or '.0')[1:].ljust(6, '0')))


def stamp(moment):
    return moment.strftime('%Y-%m-%dT%H:%M:%S') + ('.%06d' % moment.microsecond if moment.microsecond else '') + 'Z'


def clock():
    given = os.environ.get('MATRIX_NOW')
    if given:
        return utc(given)
    return datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def seat(p):
    return 'S Processor ' + str(p)


def core_seat(key):
    return 'S Core (' + key + ')'


def cell(p):
    return DESK / 'cells' / ('processor-' + str(p))


def log_path(p, ev):
    return cell(p) / 'dispatch' / (ev + '.jsonl')


def assignment_path(ev):
    return DESK / 'cells' / 'manager' / 'dispatch' / (ev + '.assign.json')


def processor(arg):
    found = re.fullmatch(r'P([0-3])', arg)
    if not found:
        fault('a processor is P0, P1, P2 or P3: ' + arg)
    return int(found.group(1))


def eval_id(arg):
    if not EVAL.fullmatch(arg):
        fault('an eval is named as E-0001: ' + arg)
    return arg


def read_log(path):
    try:
        data = path.read_bytes()
    except FileNotFoundError:
        return []
    # A line without its newline was cut by an interrupted write and is not part of the log.
    return [json.loads(line) for line in data.split(b'\n')[:-1]]


def write_line(path, event):
    path.parent.mkdir(parents=True, exist_ok=True)
    data = (json.dumps(event, sort_keys=True, ensure_ascii=False) + '\n').encode()
    fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_APPEND, 0o666)
    try:
        size = os.fstat(fd).st_size
        if size and os.pread(fd, 1, size - 1) != b'\n':
            os.ftruncate(fd, os.pread(fd, size, 0).rfind(b'\n') + 1)
        view = memoryview(data)
        while view:
            view = view[os.write(fd, view):]
        os.fsync(fd)
    finally:
        os.close(fd)


def head_of(data):
    fields = {}
    for raw in data.split(b'\n'):
        line = raw.decode('utf-8', 'replace').rstrip('\r')
        if line == '---':
            return fields
        key, sep, value = line.partition(':')
        if sep and key.strip() and key.strip() not in fields:
            fields[key.strip()] = value.strip()
    return fields


def compose(to, subject, body, re_mail=None):
    head = 'to: ' + to + '\n' + ('re: ' + re_mail + '\n' if re_mail else '') + 'subject: ' + subject + '\n---\n'
    return head + body


def request_free(request):
    if (MAILBOX / 'out' / (request + '.md')).exists() or (MAILBOX / 'answers' / (request + '.md')).exists():
        fault('held: the request name ' + request + ' is in use in your mailbox')


def send(request, data):
    out = MAILBOX / 'out'
    draft = out / ('.' + request + '.' + uuid.uuid4().hex)
    with draft.open('xb') as f:
        f.write(data)
        f.flush()
        os.fsync(f.fileno())
    os.rename(draft, out / (request + '.md'))


def read_answer(request):
    try:
        text = (MAILBOX / 'answers' / (request + '.md')).read_text(encoding='utf-8', errors='replace')
    except FileNotFoundError:
        return None
    found = re.match(r'\s*ok\s+([A-Za-z0-9._-]+)', text)
    if found:
        return {'answer': 'ok', 'mail_id': found.group(1), 'text': text}
    if re.match(r'\s*refused\b', text):
        return {'answer': 'refused', 'text': text}
    return {'answer': 'unreadable', 'text': text} if text.strip() else None


def await_answer(request):
    end = time.monotonic() + WAIT
    while True:
        answer = read_answer(request)
        if answer and answer['answer'] in ('ok', 'refused'):
            return answer
        if time.monotonic() >= end:
            return None
        time.sleep(POLL)


def confirm_read(mail_id, data):
    out = MAILBOX / 'out'
    draft = out / ('.workplace-read.' + uuid.uuid4().hex[:8])
    with draft.open('x') as f:
        f.write(digest(data) + '  -\n')
        f.flush()
        os.fsync(f.fileno())
    os.replace(draft, out / ('.workplace-read-' + mail_id))


def own_file(p, arg):
    path = Path(arg).resolve()
    home = cell(p).resolve()
    if home not in path.parents:
        raise Refused(str(path) + ' is not in your cell ' + str(home))
    if not path.is_file():
        raise Refused('no file at ' + str(path))
    return path


@contextlib.contextmanager
def locked():
    # The one lock that all four processors share: an flock on processor 0's cell directory, opened read-only.
    # Every processor's view holds that directory itself, since each writes all four cells; nothing is written to it.
    fd = os.open(cell(0), os.O_RDONLY | os.O_DIRECTORY)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        os.close(fd)


class World:
    def __init__(self):
        self.events = {}
        for p in range(4):
            folder = cell(p) / 'dispatch'
            self.events[p] = [e for path in sorted(folder.glob('E-*.jsonl')) for e in read_log(path)] if folder.is_dir() else []
        everything = [e for found in self.events.values() for e in found]
        self.seq = max((e['seq'] for e in everything), default=0)
        latest = max((utc(e['at']) for e in everything), default=None)
        now = clock()
        # Records keep the clock's order: a clock behind the last record reads as that record's time.
        self.now = max(now, latest) if latest else now
        self.build()

    def build(self):
        self.dispatches, by_request = {}, {}
        for p, found in self.events.items():
            for e in found:
                if e['kind'] == 'dispatch':
                    d = {'rec': e, 'p': p, 'carrier': None, 'returns': [], 'withdraw': None}
                    self.dispatches[e['id']] = by_request[e['request']] = d
        for p, found in self.events.items():
            for e in found:
                if e['kind'] == 'return':
                    self.dispatches[e['of']]['returns'].append(e)
                elif e['kind'] == 'withdraw':
                    self.dispatches[e['of']]['withdraw'] = e
                elif e['kind'] == 'carrier' and e['request'] in by_request:
                    by_request[e['request']]['carrier'] = e

    def append(self, p, ev, kind, **fields):
        self.seq += 1
        event = {**fields, 'seq': self.seq, 'at': stamp(self.now), 'eval': ev, 'kind': kind}
        write_line(log_path(p, ev), event)
        self.events[p].append(event)
        self.build()
        return event

    def end(self, d):
        found = []
        answer = d['carrier']
        deadline = utc(d['rec']['deadline'])
        if answer and answer['answer'] == 'refused':
            # The mail never reached the core, so a refusal recorded after the time limit ends it at that limit.
            refused = utc(answer['at'])
            found.append(((refused, 1, answer['seq']) if refused < deadline else (deadline, 0, -1), "the carrier's refusal"))
        if d['withdraw']:
            found.append(((utc(d['withdraw']['at']), 1, d['withdraw']['seq']), 'withdrawal'))
        for r in d['returns']:
            found.append(((utc(r['at']), 1, r['seq']), 'return'))
        if deadline <= self.now:
            found.append(((deadline, 0, 0), 'time limit'))
        return min(found, key=lambda item: item[0]) if found else None

    def core(self, key):
        mine = sorted((d for d in self.dispatches.values() if d['rec']['core'] == key), key=lambda d: d['rec']['seq'])
        held = [d for d in mine if self.end(d) is None]
        if len(held) > 1:
            fault('held: ' + key + ' holds more than one open dispatch: ' + ', '.join(d['rec']['id'] for d in held))
        if held:
            return 'busy', utc(held[0]['rec']['at']), held[0]
        if not mine:
            return 'available', None, None
        last = mine[-1]
        ended, how = self.end(last)
        since = [utc(r['at']) for d in mine for r in d['returns'] if (utc(r['at']), 1, r['seq']) > ended]
        if how == 'time limit' and not since:
            return 'silent', ended[0], last
        return 'available', ended[0], last

    def count(self, p):
        steps, mine = [], []
        for d in self.dispatches.values():
            if d['p'] != p:
                continue
            steps.append(((utc(d['rec']['at']), 1, d['rec']['seq']), 1))
            ended = self.end(d)
            if ended:
                steps.append((ended[0], -1))
            else:
                mine.append(d)
        steps.sort(key=lambda step: step[0])
        held, draining = 0, False
        for _, step in steps:
            held += step
            if held >= 2:
                draining = True
            if held == 0:
                draining = False
        return held, draining, sorted(mine, key=lambda d: d['rec']['seq'])

    def freeze(self, p, ev):
        return next((e for e in self.events[p] if e['kind'] == 'freeze' and e['eval'] == ev), None)

    def lines(self, p=None):
        out = []
        for key in CORES:
            state, since, d = self.core(key)
            if state == 'busy':
                r = d['rec']
                text = key + ' busy since ' + r['at'] + ' for ' + seat(d['p']) + ', ' + r['id'] + ' until ' + r['deadline']
                if d['carrier'] is None:
                    text += ', the carrier not yet answered'
            elif state == 'silent':
                text = key + ' silent since ' + stamp(since) + ': ' + d['rec']['id'] + ' ended by its time limit with no return'
            elif since is None:
                text = key + ' available, no dispatch on record'
            else:
                text = key + ' available since ' + stamp(since)
            out.append(text)
        if p is None:
            return out + ['at ' + stamp(self.now)]
        held, draining, mine = self.count(p)
        names = ' (' + ', '.join(d['rec']['id'] + ' on ' + d['rec']['core'] for d in mine) + ')' if mine else ''
        if draining:
            rule = 'draining: no dispatch until ' + ('both are' if held == 2 else 'it is') + ' free'
        elif held >= 2:
            rule = 'no dispatch at two open'
        else:
            rule = 'you may dispatch'
        return out + [seat(p) + ' at ' + stamp(self.now) + ': ' + str(held) + ' open' + names + '; ' + rule]

    def carrier(self, p, event, answer, notes):
        fields = {'request': event['request'], 'answer': answer['answer'], 'text': answer['text']}
        if answer['answer'] == 'ok':
            fields['mail_id'] = answer['mail_id']
            copy = MAILBOX / 'sent' / (answer['mail_id'] + '.md')
            if copy.is_file():
                fields['sender'] = head_of(copy.read_bytes()).get('from')
                if fields['sender'] != seat(p):
                    notes.append('warning: the carrier names the sender of ' + answer['mail_id'] + ' ' + str(fields['sender']) + ', not ' + seat(p))
        self.append(p, event['eval'], 'carrier', **fields)
        if event['kind'] == 'dispatch' and answer['answer'] == 'ok' and self.end(self.dispatches[event['id']]) is None:
            self.append(p, event['eval'], 'line', room='cores', topic='busy', writer=event['seat'], text=BUSY, of=event['id'])

    def settle(self, p, notes):
        answered = {e['request'] for e in self.events[p] if e['kind'] == 'carrier'}
        for event in list(self.events[p]):
            if event['kind'] not in ('dispatch', 'withdraw', 'hand-in') or event['request'] in answered:
                continue
            answer = read_answer(event['request'])
            if answer is None:
                continue
            if answer['answer'] == 'unreadable':
                notes.append('the carrier answered ' + event['request'] + ' with neither ok nor refused: ' + answer['text'].strip().splitlines()[0])
                continue
            self.carrier(p, event, answer, notes)

    def chat(self, p, ev):
        seen = {s for e in self.events[p] if e['kind'] == 'seen' and e['eval'] == ev for s in e['seqs']}
        frozen = self.freeze(p, ev) is not None
        fresh, withheld = [], 0
        for q in range(4):
            if q == p:
                continue
            for e in self.events[q]:
                if e['eval'] != ev or e['kind'] not in ('line', 'freeze') or e['seq'] in seen:
                    continue
                if e['kind'] == 'line' and e['topic'] == 'subject' and not frozen:
                    withheld += 1
                    continue
                fresh.append(e)
        fresh.sort(key=lambda e: (utc(e['at']), e['seq']))
        out = []
        for room in ('processors', 'cores'):
            shown = [e for e in fresh if e['room'] == room]
            out.append('room-chat of the ' + room + ' in ' + ev + ', ' + str(len(shown)) + ' unseen line' + ('' if len(shown) == 1 else 's'))
            out += ['  ' + chat_line(e) for e in shown]
        if withheld:
            out.append(str(withheld) + ' line' + (' about the subject is' if withheld == 1 else 's about the subject are') + ' withheld until your freeze')
        if fresh:
            self.append(p, ev, 'seen', seqs=[e['seq'] for e in fresh])
        return out


def chat_line(e):
    if e['kind'] == 'freeze':
        return e['at'] + ' ' + e['writer'] + ' [freeze] froze its reading: sha256 ' + e['sha256'] + ', ' + e['path']
    return e['at'] + ' ' + e['writer'] + ' [' + e['topic'] + '] ' + e['text']


def act_state(w, p, ev, args):
    return [], False


def act_read(w, p, ev, args):
    return [], True


def act_freeze(w, p, ev, args):
    path = own_file(p, args[0])
    data = path.read_bytes()
    prior = w.freeze(p, ev)
    if prior:
        if prior['sha256'] == digest(data):
            return ['your freeze of ' + ev + ' stands since ' + prior['at'] + ': sha256 ' + prior['sha256']], False
        raise Refused('your freeze of ' + ev + ' stands since ' + prior['at'] + ' with sha256 ' + prior['sha256'] + ', and a freeze is not changed')
    w.append(p, ev, 'freeze', room='processors', writer=seat(p), sha256=digest(data), bytes=len(data), path=str(path))
    return ['froze your reading of ' + ev + ': sha256 ' + digest(data) + ', ' + str(len(data)) + ' bytes, ' + str(path)], False


def act_say(w, p, ev, args):
    topic, text = args
    if topic not in ('cores', 'subject'):
        fault('a line is about the cores or about the subject: ' + topic)
    size = len(text.encode('utf-8'))
    if not text.strip():
        raise Refused('a line holds some text')
    if any(unicodedata.category(c) in ('Cc', 'Zl', 'Zp') for c in text):
        raise Refused('a line is one line of text, with no control character')
    if size > LINE_MAX:
        raise Refused('a line holds at most 280 bytes, and this one holds ' + str(size))
    if topic == 'subject' and w.freeze(p, ev) is None:
        raise Refused('a line about the subject waits for your freeze')
    w.append(p, ev, 'line', room='processors', topic=topic, writer=seat(p), text=text)
    return ['said in the room-chat of ' + ev + ', about the ' + topic + ', ' + str(size) + ' bytes'], False


def act_dispatch(w, p, ev, args):
    key, job = args[0], args[1]
    if key not in CORES:
        fault('a core is L0, R0, L1, R1, L2 or R2: ' + key)
    minutes = LIMIT
    if len(args) == 3:
        if not re.fullmatch(r'[0-9]+', args[2]):
            fault('a time limit is a whole number of minutes: ' + args[2])
        minutes = int(args[2])
    if not 1 <= minutes <= LIMIT_MAX:
        raise Refused('a time limit is 1 to 30 minutes')
    try:
        task = Path(job).read_text(encoding='utf-8')
    except (OSError, UnicodeError) as e:
        raise Refused('the job file cannot be read as UTF-8 text: ' + str(e))
    if not task.strip():
        raise Refused('the job file is empty')
    if w.freeze(p, ev) is None:
        raise Refused('your first dispatch comes after your freeze')
    halts = [hand for hand in ('manager', 'dl') if (ROOT / 'jobs' / ('row-' + key[1] + '-halt-' + hand) / 'HALT').exists()]
    if halts:
        raise Refused('row ' + key[1] + ' stands halted (' + ' and '.join(halts) + ')')
    state, since, d = w.core(key)
    if state == 'busy':
        raise Refused(key + ' is busy since ' + d['rec']['at'] + ' for ' + seat(d['p']))
    held, draining, mine = w.count(p)
    if draining:
        raise Refused('you hold ' + str(held) + ' open and are draining: no dispatch until ' + ('both are' if held == 2 else 'it is') + ' free')
    if held >= 2:
        raise Refused('you hold two open dispatches')
    number = 1 + max((int(e['id'].rsplit('.', 1)[1]) for e in w.events[p] if e['kind'] == 'dispatch' and e['eval'] == ev), default=0)
    ident = ev + '.P' + str(p) + '.' + str(number).zfill(2)
    request = 'dispatch-' + ident
    deadline = w.now + datetime.timedelta(minutes=minutes)
    subject = 'dispatch ' + ident + ': answer within ' + str(minutes) + ' minutes, by ' + stamp(deadline)
    mail = compose(core_seat(key), subject, task if task.endswith('\n') else task + '\n') + FOOT
    data = mail.encode('utf-8')
    if len(data) > DISPATCH_MAX:
        raise Refused('a dispatch holds at most 32 KB (32,768 bytes), and this one holds ' + str(len(data)))
    request_free(request)
    warning = [key + ' is silent since ' + stamp(since) + ', and this dispatch goes to it'] if state == 'silent' else []
    record = w.append(p, ev, 'dispatch', id=ident, core=key, seat=core_seat(key), processor=seat(p), minutes=minutes,
                      deadline=stamp(deadline), request=request, bytes=len(data), sha256=digest(data),
                      job_file=str(Path(job).resolve()), silent=state == 'silent', mail=mail)
    # The head and any warning stand printed before the mail is written.
    REPORT.say(warning + ['writing ' + ident + ' to ' + core_seat(key) + ', ' + str(len(data)) + ' bytes, with a time limit of ' + str(minutes) + ' minutes, until ' + stamp(deadline)])
    send(request, data)
    return ['dispatched ' + ident] + answer_lines(w, p, record, await_answer(request)), True


def answer_lines(w, p, event, answer):
    notes = []
    if answer is None:
        return ['the carrier has not answered ' + event['request'] + ' yet; its answer is recorded at your next act']
    w.carrier(p, event, answer, notes)
    if answer['answer'] == 'ok':
        return notes + ['the carrier delivered it as mail ' + answer['mail_id']]
    return notes + ['the carrier refused it: ' + answer['text'].strip()]


def act_return(w, p, ev, args):
    mail_id = args[0]
    if not re.fullmatch(r'[A-Za-z0-9._-]+', mail_id):
        fault('a mail is named by its id, as 20000101T000000Z-000001: ' + mail_id)
    path = MAILBOX / 'in' / (mail_id + '.md')
    if not path.is_file():
        raise Refused('no mail ' + mail_id + ' in your inbox')
    data = path.read_bytes()
    head = head_of(data)
    if head.get('id') != mail_id:
        raise Refused('mail ' + mail_id + ' names itself ' + str(head.get('id')))
    named, sender = head.get('re'), head.get('from')
    if not named:
        raise Refused('mail ' + mail_id + ' has no re: line, where a return names its dispatch')
    matches = [d for d in w.dispatches.values() if d['p'] == p and d['carrier'] and d['carrier'].get('mail_id') == named]
    if not matches:
        raise Refused('re: ' + named + ' names no dispatch of yours')
    d = matches[0]
    ident = d['rec']['id']
    if d['rec']['eval'] != ev:
        raise Refused(ident + ' belongs to ' + d['rec']['eval'])
    if sender != d['rec']['seat']:
        raise Refused('mail ' + mail_id + ' comes from ' + str(sender) + ', and ' + ident + ' went to ' + d['rec']['seat'])
    for r in d['returns']:
        if r['mail_id'] == mail_id:
            confirm_read(mail_id, data)
            return ['the return of ' + ident + ' stands recorded since ' + r['at'] + ': mail ' + mail_id], True
        raise Refused('the return of ' + ident + ' stands recorded since ' + r['at'] + ' as mail ' + r['mail_id'] + ', and mail ' + mail_id + ' is a second mail')
    ended = w.end(d)
    # The core's mail as it wrote it: the delivered file less the id:, at: and from: lines that the workplace adds.
    lines = data.split(b'\n', 3)
    added = sum(len(line) + 1 for line in lines[:3]) if [line.split(b':', 1)[0] for line in lines[:3]] == [b'id', b'at', b'from'] else 0
    written = len(data) - added
    w.append(p, ev, 'return', of=ident, mail_id=mail_id, sender=sender, re=named, arrived=head.get('at'), bytes=len(data),
             written=written, sha256=digest(data), over=written > RETURN_ASK, late=ended is not None, after=ended[1] if ended else None)
    if w.core(d['rec']['core'])[0] != 'busy':
        w.append(p, ev, 'line', room='cores', topic='available', writer=d['rec']['seat'], text=AVAILABLE, of=ident)
    confirm_read(mail_id, data)
    text = 'recorded the return of ' + ident + ' from ' + sender + ': mail ' + mail_id + ', ' + str(written) + ' bytes as the core wrote it'
    if written > RETURN_ASK:
        text += ', over the 8 KB that the dispatch asked'
    if ended:
        text += '; it is late, after the ' + ended[1] + ' at ' + stamp(ended[0][0])
    return [text], True


def act_withdraw(w, p, ev, args):
    ident = args[0]
    d = w.dispatches.get(ident)
    if d is None or d['p'] != p or d['rec']['eval'] != ev:
        raise Refused(ident + ' is no dispatch of yours in ' + ev)
    ended = w.end(d)
    if ended:
        raise Refused(ident + ' has ended by its ' + ended[1] + ' at ' + stamp(ended[0][0]))
    request = 'withdraw-' + ident
    request_free(request)
    mail_id = d['carrier']['mail_id'] if d['carrier'] else None
    body = 'The dispatch ' + ident + (', mail ' + mail_id + ',' if mail_id else '') + ' is withdrawn by ' + seat(p) + '. Stop work on it. Send no answer to this mail.\n'
    mail = compose(d['rec']['seat'], 'withdrawn: dispatch ' + ident, body, mail_id)
    data = mail.encode('utf-8')
    event = w.append(p, ev, 'withdraw', of=ident, request=request, bytes=len(data), sha256=digest(data), mail=mail)
    send(request, data)
    out = ['withdrew ' + ident + '; ' + d['rec']['core'] + ' is free, and ' + d['rec']['seat'] + ' is told so']
    return out + answer_lines(w, p, event, await_answer(request)), False


def act_hand_in(w, p, ev, args):
    try:
        assigned = json.loads(assignment_path(ev).read_text())
    except FileNotFoundError:
        raise Refused("the Manager's cell holds no assignment record of " + ev)
    if p not in assigned['used']:
        raise Refused('the assignment of ' + ev + ' does not use ' + seat(p))
    prior = [e for e in w.events[p] if e['kind'] == 'hand-in' and e['eval'] == ev]
    for e in prior:
        answer = next((a for a in w.events[p] if a['kind'] == 'carrier' and a['request'] == e['request']), None)
        if answer is None or answer['answer'] == 'ok':
            raise Refused('you handed in ' + ev + ' at ' + e['at'] + ', and a processor hands in once')
    held, _, mine = w.count(p)
    if mine:
        raise Refused('you hold ' + str(held) + ' open dispatch' + ('' if held == 1 else 'es') + ': ' + ', '.join(d['rec']['id'] for d in mine))
    until = utc(assigned['until'])
    missing = [q for q in assigned['used'] if q != p and w.freeze(q, ev) is None]
    if missing and w.now < until:
        raise Refused('the freeze of ' + ', '.join(seat(q) for q in missing) + ' is missing, and the assignment runs until ' + stamp(until))
    path = own_file(p, args[0])
    result = path.read_bytes()
    note = ''
    if len(args) == 2:
        try:
            note = Path(args[1]).read_text(encoding='utf-8')
        except (OSError, UnicodeError) as e:
            raise Refused('the note cannot be read as UTF-8 text: ' + str(e))
    body = (note.rstrip('\n') + '\n\n' if note.strip() else '') + 'hand-in: ' + ev + '\nresult: ' + str(path) + '\nsha256: ' + digest(result) + '\nbytes: ' + str(len(result)) + '\n'
    if missing:
        body += 'missing freezes, the assignment having ended at ' + stamp(until) + ': ' + ', '.join(seat(q) for q in missing) + '\n'
    request = 'hand-in-' + ev + '.P' + str(p) + ('.' + str(len(prior) + 1) if prior else '')
    mail = compose(MANAGER, 'hand-in ' + ev + ' from ' + seat(p), body)
    data = mail.encode('utf-8')
    if len(data) > HAND_IN_MAX:
        raise Refused('a hand-in holds at most 12 KB (12,288 bytes), and this one holds ' + str(len(data)))
    request_free(request)
    event = w.append(p, ev, 'hand-in', request=request, result=str(path), sha256=digest(result), result_bytes=len(result),
                     bytes=len(data), mail=mail)
    send(request, data)
    return ['handed in ' + ev + ' to ' + MANAGER + ': ' + str(path) + ', sha256 ' + digest(result) + ', ' + str(len(data)) + ' bytes of mail'] + answer_lines(w, p, event, await_answer(request)), True


class Report:
    # Prints the six lines and the processor's count once, at the head of everything the program prints.
    def __init__(self, w, p, notes):
        self.w, self.p, self.notes, self.headed = w, p, notes, False

    def say(self, lines):
        if not self.headed:
            self.headed = True
            lines = self.w.lines(self.p) + self.notes + lines
        if lines:
            print('\n'.join(lines), flush=True)


REPORT = None
ACTS = {'state': (act_state, 0, 0), 'read': (act_read, 0, 0), 'freeze': (act_freeze, 1, 1), 'say': (act_say, 2, 2),
        'dispatch': (act_dispatch, 2, 3), 'return': (act_return, 1, 1), 'withdraw': (act_withdraw, 1, 1),
        'hand-in': (act_hand_in, 1, 2)}
USAGE = ('usage: state|read P E | freeze P E READING | say P E cores|subject TEXT | dispatch P E CORE JOB [MINUTES] | '
         'return P E MAIL_ID | withdraw P E DISPATCH_ID | hand-in P E RESULT [NOTE] | assign E USED MINUTES | record E')


def assign(args):
    if len(args) != 3:
        fault('assign E USED MINUTES')
    ev = eval_id(args[0])
    if not re.fullmatch(r'[0-3](,[0-3])*', args[1]) or len(set(args[1].split(','))) != len(args[1].split(',')):
        fault('USED names the processors as 0,1,2,3: ' + args[1])
    if not re.fullmatch(r'[1-9][0-9]*', args[2]):
        fault('MINUTES is a whole number above 0: ' + args[2])
    used, minutes, now = sorted(int(n) for n in args[1].split(',')), int(args[2]), clock()
    path = assignment_path(ev)
    if path.exists():
        prior = json.loads(path.read_text())
        if (prior['used'], prior['minutes']) == (used, minutes):
            print('the assignment record of ' + ev + ' stands since ' + prior['at'] + ': processors ' + ','.join(map(str, used)) + ' until ' + prior['until'])
            return 0
        print('refused: the assignment record of ' + ev + ' stands since ' + prior['at'] + ' with processors ' + ','.join(map(str, prior['used'])) + ' and ' + str(prior['minutes']) + ' minutes')
        return 1
    record = {'eval': ev, 'used': used, 'at': stamp(now), 'minutes': minutes, 'until': stamp(now + datetime.timedelta(minutes=minutes))}
    path.parent.mkdir(parents=True, exist_ok=True)
    draft = path.parent / ('.' + path.name + '.' + uuid.uuid4().hex)
    try:
        draft.write_text(json.dumps(record, sort_keys=True) + '\n')
        os.link(draft, path)
    finally:
        draft.unlink(missing_ok=True)
    print('recorded the assignment of ' + ev + ': processors ' + ','.join(map(str, used)) + ', ' + str(minutes) + ' minutes, until ' + record['until'])
    return 0


def record(args):
    if len(args) != 1:
        fault('record E')
    ev = eval_id(args[0])
    w = World()
    out = w.lines()
    path = assignment_path(ev)
    assigned = json.loads(path.read_text()) if path.exists() else None
    out.append('assignment: ' + ('none recorded' if assigned is None else 'processors ' + ','.join(map(str, assigned['used'])) + ' at ' + assigned['at'] + ', until ' + assigned['until']))
    for p in range(4):
        frozen = w.freeze(p, ev)
        handed = [e for e in w.events[p] if e['kind'] == 'hand-in' and e['eval'] == ev]
        answers = {e['request']: e for e in w.events[p] if e['kind'] == 'carrier'}
        text = seat(p) + ': freeze ' + (frozen['at'] + ' sha256 ' + frozen['sha256'] if frozen else 'none')
        for e in handed:
            a = answers.get(e['request'])
            text += '; hand-in ' + e['at'] + ' ' + e['result'] + ' sha256 ' + e['sha256'] + ', ' + ('the carrier not answered' if a is None else a['answer'] + ' ' + a.get('mail_id', a['text'].strip()))
        out.append(text + ('' if handed else '; no hand-in'))
    silent = []
    for d in sorted(w.dispatches.values(), key=lambda d: d['rec']['seq']):
        r = d['rec']
        if r['eval'] != ev:
            continue
        ended = w.end(d)
        a = d['carrier']
        text = r['id'] + ' ' + r['processor'] + ' to ' + r['core'] + ' at ' + r['at'] + ', ' + str(r['minutes']) + ' minutes, ' + str(r['bytes']) + ' bytes; carrier ' + ('not answered' if a is None else a['answer'] + ' ' + a.get('mail_id', ''))
        text += '; open' if ended is None else '; ended by its ' + ended[1] + ' at ' + stamp(ended[0][0])
        for ret in d['returns']:
            text += '; return ' + ret['mail_id'] + ' ' + str(ret['bytes']) + ' bytes at ' + ret['at'] + (' (late)' if ret['late'] else '') + (' (over 8 KB)' if ret['over'] else '')
        if ended and ended[1] == 'time limit' and not d['returns']:
            silent.append(r['core'] + ' (' + r['id'] + ')')
        out.append(text)
    out.append('cores that stayed silent: ' + (', '.join(silent) if silent else 'none'))
    lines = sorted((e for found in w.events.values() for e in found if e['eval'] == ev and e['kind'] in ('line', 'freeze')), key=lambda e: (utc(e['at']), e['seq']))
    for room in ('processors', 'cores'):
        shown = [e for e in lines if e['room'] == room]
        out.append('room-chat of the ' + room + ' in ' + ev + ', ' + str(len(shown)) + ' lines')
        out += ['  ' + chat_line(e) for e in shown]
    print('\n'.join(out))
    return 0


def main():
    args = sys.argv[1:]
    if not args:
        fault(USAGE)
    verb = args[0]
    if verb == 'assign':
        return assign(args[1:])
    if verb == 'record':
        return record(args[1:])
    if verb not in ACTS or len(args) < 3:
        fault(USAGE)
    act, least, most = ACTS[verb]
    if not least <= len(args) - 3 <= most:
        fault(USAGE)
    p, ev = processor(args[1]), eval_id(args[2])
    for q in sorted({0, p}):
        if not cell(q).is_dir():
            fault('held: the desk has no cell ' + str(cell(q)))
    if not all((MAILBOX / name).is_dir() for name in ('in', 'out', 'answers')):
        fault('held: no mailbox with in, out and answers at ' + str(MAILBOX))
    copies = sorted(path for path in (MAILBOX / 'sent').glob('*.md')) if (MAILBOX / 'sent').is_dir() else []
    if copies:
        sender = head_of(copies[-1].read_bytes()).get('from')
        if sender and sender != seat(p):
            fault('held: this mailbox sends as ' + sender + ', not as ' + seat(p))
    global REPORT
    with locked():
        w, notes = World(), []
        w.settle(p, notes)
        REPORT = Report(w, p, notes)
        try:
            lines, chat = act(w, p, ev, args[3:])
            status = 0
        except Refused as e:
            lines, chat, status = ['refused: ' + str(e)], False, 1
        except (RuntimeError, OSError, ValueError, KeyError) as e:
            lines, chat, status = ['fault: ' + str(e)], False, 2
        REPORT.say(lines + (w.chat(p, ev) if chat else []))
    return status


try:
    sys.exit(main())
except (RuntimeError, OSError, ValueError, KeyError) as e:
    print(str(e), file=sys.stderr)
    sys.exit(2)
PY
