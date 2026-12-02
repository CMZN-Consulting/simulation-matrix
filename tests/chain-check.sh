#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
exec python3 - << 'PY'
import os, re, subprocess, tempfile, threading, time
from pathlib import Path

ROOT = Path.cwd()
CHECK = ROOT / 'scripts/chain-check.sh'
checks = 0
began = time.monotonic()


def check(ok, label):
    global checks
    if not ok:
        raise AssertionError(label)
    checks += 1


with tempfile.TemporaryDirectory(prefix='matrix-chain-') as directory:
    store = Path(directory) / 'store'
    folders = {}
    number = [0]

    def folder(seat):
        if seat not in folders:
            folders[seat] = store / ('seat-' + str(len(folders)).zfill(2))
            for box in ('in', 'sent'):
                (folders[seat] / box).mkdir(parents=True)
        return folders[seat]

    def mail(at, sender, to, re=None, cc=None, body='a body\n', copies=True):
        number[0] += 1
        ident = '20261126T' + at.replace(':', '') + 'Z-' + str(number[0]).zfill(6)
        head = 'id: ' + ident + '\nat: 2026-11-26T' + at + 'Z\nfrom: ' + sender + '\nto: ' + to + '\n'
        head += ('cc: ' + cc + '\n' if cc else '') + ('re: ' + re + '\n' if re else '') + 'subject: s\n---\n'
        data = head.encode() + (body if isinstance(body, bytes) else body.encode())
        if copies:
            (folder(sender) / 'sent' / (ident + '.md')).write_bytes(data)
            for reader in [n.strip() for n in to.split(',')] + ([n.strip() for n in cc.split(',')] if cc else []):
                (folder(reader) / 'in' / (ident + '.md')).write_bytes(data)
        return ident

    joined = []
    first = mail('12:00:00', 'S Core (L0)', 'S Core (R0)')
    joined.append(mail('12:00:00', 'DA', 'S Manager'))
    joined.append(mail('12:01:00', 'S Manager', 'S Processor 0, S Processor 1'))
    joined.append(mail('12:01:30', 'S Manager', 'S Processor 2', cc='S Processor 3'))
    joined.append(mail('12:02:00', 'S Processor 0', 'S Manager'))
    joined.append(mail('12:03:00', 'S Manager', 'S Processor 0'))
    d1 = mail('12:04:00', 'S Processor 0', 'S Core (L0)')
    joined.append(d1)
    joined.append(mail('12:05:00', 'S Core (L0)', 'S Processor 0', re=d1, body='from: S Manager\nto: S Core (L1)\nre: nothing\n'))
    d2 = mail('12:06:00', 'S Processor 1', 'S Core (R2)')
    joined.append(d2)
    joined.append(mail('12:07:00', 'S Processor 1', 'S Core (R2)', re=d2))
    d3 = mail('12:08:00', 'S Processor 2', 'S Core (L1)')
    joined.append(d3)
    joined.append(mail('12:09:00', 'S Core (L1)', 'S Processor 2', re=d3, body=b'\xff\xfe not text \x00\n'))
    for p in (1, 2, 3):
        joined.append(mail('12:1' + str(p) + ':00', 'S Processor ' + str(p), 'S Manager'))
    joined.append(mail('12:20:00', 'S Manager', 'DA'))
    joined.append(mail('12:21:00', 'S Manager', 'DL'))
    joined.append(mail('12:22:00', 'DL', 'S Processor 3'))
    ignored = mail('12:23:00', 'DA', 'SW')
    listed = {
        mail('12:30:00', 'S Manager', 'S Core (L1)'): 1,
        mail('12:31:00', 'S Core (R0)', 'S Manager'): 2,
        mail('12:32:00', 'S Core (L1)', 'S Core (R1)'): 3,
        mail('12:33:00', 'S Processor 2', 'S Processor 3'): 4,
        mail('12:34:00', 'S Core (L2)', 'S Processor 1', re=d2): 5,
        mail('12:35:00', 'S Core (R1)', 'S Processor 0'): 5,
        mail('12:36:00', 'S Processor 3', 'DA'): 6,
        mail('12:37:00', 'S Manager', 'PR'): 6,
        mail('12:38:00', 'DA', 'S Processor 1'): 7,
    }
    mixed = mail('12:39:00', 'S Manager', 'S Processor 1, S Core (R0)')
    outside = [mail('11:59:59', 'S Processor 0', 'S Processor 1'), mail('13:00:00', 'S Core (L0)', 'S Core (R0)')]
    edge = mail('12:59:59', 'S Processor 1', 'S Processor 0')
    (folder('S Processor 0') / 'in' / '20261126T124000Z-800001.md').write_bytes(b'id: 20261126T124000Z-800001\nat: 2026-11-26T12:40:00Z\nfrom: S Core (L0)\nno line of dashes\n')
    (folder('S Processor 0') / 'in' / '.draft.md').write_bytes(b'not a mail\n')
    (folder('S Processor 0') / 'in' / 'notes.md').write_bytes(b'from: S Core (L0)\nto: S Core (R0)\n---\n')
    (folder('S Processor 0') / 'in' / '20261126T100000Z-700001.md').write_bytes(b'id: 20261126T100000Z-700001\nat: 2026-11-26T12:40:00Z\nfrom: S Core (L0)\nto: S Core (R0)\n---\n')
    conflict = mail('12:41:00', 'S Processor 2', 'S Manager')
    (folder('S Manager') / 'in' / (conflict + '.md')).write_bytes(b'id: ' + conflict.encode() + b'\nat: 2026-11-26T12:41:00Z\nfrom: S Processor 2\nto: S Core (L2)\nsubject: s\n---\n')
    fifo_id = '20261126T124200Z-900001'
    fifo = folder('S Manager') / 'in' / (fifo_id + '.md')
    os.mkfifo(fifo)
    held = threading.Event()

    def writer():
        with fifo.open('wb') as end:
            end.write(('id: ' + fifo_id + '\nat: 2026-11-26T12:42:00Z\nfrom: S Core (R2)\nto: S Manager\nsubject: s\n---\n').encode())
            end.flush()
            held.wait(20)

    holder = threading.Thread(target=writer, daemon=True)
    holder.start()
    start = time.monotonic()
    run = subprocess.run(['bash', str(CHECK), str(store), '2026-11-26T12:00:00Z', '2026-11-26T12:59:59Z'], cwd=ROOT,
                         capture_output=True, text=True, timeout=30)
    took = time.monotonic() - start
    held.set()
    holder.join(timeout=5)
    fifo.unlink()
    check(run.returncode == 0, 'the check runs: ' + run.stderr)
    out = run.stdout.splitlines()
    found = {}
    for line in out:
        row = re.fullmatch(r'  (\S+) (\S+) (.+) -> (.+) \(re: (\S+)\): kind ([0-9]), .+', line)
        if row:
            found.setdefault(row.group(1), []).append((row.group(3), row.group(4), int(row.group(6))))
    check(took < 10, 'a mail whose writer holds its body open does not hold the check: ' + str(round(took, 3)) + 's')
    check(all(ident not in found for ident in joined), 'every line of the chain passes: ' + repr([i for i in joined if i in found]))
    for ident, kind in listed.items():
        check(ident in found and [k for _, _, k in found[ident]] == [kind], 'kind ' + str(kind) + ' listed for ' + ident + ': ' + repr(found.get(ident)))
    check(sorted({k for k in listed.values()}) == [1, 2, 3, 4, 5, 6, 7], 'each of the six kinds and the seventh is exercised')
    check(found.get(mixed) == [('S Manager', 'S Core (R0)', 1)], 'a mail with two readers is listed for the one reader that the chain does not join')
    check(found.get(fifo_id) and found[fifo_id][0][2] == 2, 'the head of a mail is read up to its line of dashes, and no further')
    check(found.get(edge) and found[edge][0][2] == 4, 'the window holds its last second')
    check(found.get(first) == [('S Core (L0)', 'S Core (R0)', 3)], 'the window holds its first second')
    check('20261126T100000Z-700001' not in run.stdout, 'a file whose id stamp lies outside the window stays shut')
    check('files not named by a mail id, not opened, 1:' in out and any(line.strip().endswith('notes.md') for line in out), 'a file not named by a mail id is named, not opened')
    check('reader pairs 34, joined 21, not joined 13' in out[1], 'the counts of pairs: ' + out[1])
    check(all(ident not in found for ident in outside + [ignored]), 'mail outside the window or outside the office is not listed')
    check(any(line.strip().endswith('20261126T124000Z-800001.md') for line in out) and 'heads not read whole, 1:' in out, 'a head with no line of dashes is named, not guessed')
    check('copies whose heads differ, 1:' in out and any(conflict in line for line in out), 'copies of one mail whose heads differ are named')
    summary = next(line for line in out if line.startswith('by kind: '))
    check(summary == 'by kind: 1 2, 2 2, 3 2, 4 2, 5 2, 6 2, 7 1', 'the counts by kind: ' + summary)
    usage = subprocess.run(['bash', str(CHECK), str(store), 'yesterday', '2026-11-26T12:59:59Z'], cwd=ROOT, capture_output=True, text=True, timeout=30)
    check(usage.returncode == 2 and 'usage' in usage.stderr, 'a malformed time is a usage fault')
    named = subprocess.run(['bash', str(CHECK), str(store), '2026-11-26T12:00:00Z', '2026-11-26T12:59:59Z', '--da', 'S Director'], cwd=ROOT,
                           capture_output=True, text=True, timeout=30)
    check(named.returncode == 0 and joined[0] in named.stdout, 'the directing session is named by --da')
    print('PASS ' + str(checks) + ' chain-check assertions in ' + str(round(time.monotonic() - began, 3)) + 's over ' +
          str(number[0] + 2) + ' made-up mails; heads only')
PY
