#!/usr/bin/env bash
set -euo pipefail
exec python3 - "$@" << 'PY'
import datetime, re, sys
from pathlib import Path

MANAGER = 'S Manager'
PROCESSORS = tuple('S Processor ' + str(n) for n in range(4))
CORES = tuple('S Core (' + key + ')' for key in ('L0', 'R0', 'L1', 'R1', 'L2', 'R2'))
OFFICE = (MANAGER,) + PROCESSORS + CORES
KINDS = {
    1: 'the Manager to a core',
    2: 'a core to the Manager',
    3: 'a core to a core',
    4: 'a processor to a processor',
    5: 'a core to a processor whose dispatch it did not hold',
    6: 'a seat of the office to a seat outside it, other than the Manager to the DA or to the desk lead',
    7: 'an outside seat to an office seat other than the Manager',
}
USAGE = 'usage: chain-check.sh STORE FROM TO [--da NAME] [--dl NAME]'
NAME = re.compile(r'([0-9]{8}T[0-9]{6}Z)-[0-9]+\.md\Z')
FIELDS = ('id', 'at', 'from', 'to', 'cc', 're')


def utc(text):
    found = re.fullmatch(r'([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})Z', text or '')
    if not found:
        return None
    return datetime.datetime.strptime(found.group(1), '%Y-%m-%dT%H:%M:%S').replace(tzinfo=datetime.timezone.utc)


def head(path):
    # Unbuffered, one byte at a time: nothing after the head's line of three dashes is read.
    fields = {}
    with path.open('rb', buffering=0) as f:
        for _ in range(64):
            raw = f.readline(4096)
            if not raw.endswith(b'\n'):
                return None
            line = raw.rstrip(b'\r\n')
            if line == b'---':
                return fields
            try:
                text = line.decode('utf-8')
            except UnicodeDecodeError:
                return None
            key, sep, value = text.partition(':')
            if sep and key.strip() in FIELDS and key.strip() not in fields:
                fields[key.strip()] = value.strip()
    return None


def names(value):
    return [name.strip() for name in (value or '').split(',') if name.strip()]


def main():
    args = sys.argv[1:]
    da, dl = 'DA', 'DL'
    while len(args) > 3 and args[-2] in ('--da', '--dl'):
        if args[-2] == '--da':
            da = args[-1]
        else:
            dl = args[-1]
        args = args[:-2]
    if len(args) != 3 or utc(args[1]) is None or utc(args[2]) is None:
        print(USAGE + '; times as 2026-11-26T11:00:00Z', file=sys.stderr)
        return 2
    store, start, stop = Path(args[0]), utc(args[1]), utc(args[2])
    if not store.is_dir():
        print('no mail store at ' + str(store), file=sys.stderr)
        return 2
    mails, unreadable, conflicts, unnamed, files = {}, [], [], [], 0
    for folder in sorted(store.iterdir()):
        for box in ('in', 'sent'):
            if not (folder / box).is_dir():
                continue
            for path in sorted((folder / box).iterdir()):
                if path.name.startswith('.') or not path.name.endswith('.md') or path.is_dir():
                    continue
                # A delivered mail's file is named by its id, whose stamp is its time: outside the window, it stays shut.
                named = NAME.fullmatch(path.name)
                if not named:
                    unnamed.append(str(path))
                    continue
                stamp = datetime.datetime.strptime(named.group(1), '%Y%m%dT%H%M%SZ').replace(tzinfo=datetime.timezone.utc)
                if not start <= stamp <= stop:
                    continue
                files += 1
                fields = head(path)
                if fields is None or not fields.get('id') or not fields.get('from') or utc(fields.get('at')) is None:
                    unreadable.append(str(path))
                    continue
                mail = {'id': fields['id'], 'at': fields['at'], 'from': fields['from'],
                        'readers': names(fields.get('to')) + names(fields.get('cc')), 're': fields.get('re')}
                prior = mails.setdefault(mail['id'], mail)
                if prior != mail:
                    conflicts.append(mail['id'] + ': ' + str(path))
    sent_to = {(m['id'], m['from'], reader) for m in mails.values() for reader in m['readers']}

    def judge(sender, reader, named):
        if sender == dl:
            return 0
        if (sender, reader) == (da, MANAGER) or (sender == MANAGER and reader in (da, dl)):
            return 0
        if (sender == MANAGER and reader in PROCESSORS) or (sender in PROCESSORS and reader in (MANAGER,) + CORES):
            return 0
        if sender in CORES and reader in PROCESSORS:
            return 0 if (named, reader, sender) in sent_to else 5
        if sender == MANAGER and reader in CORES:
            return 1
        if sender in CORES and reader == MANAGER:
            return 2
        if sender in CORES and reader in CORES:
            return 3
        if sender in PROCESSORS and reader in PROCESSORS:
            return 4
        if sender in OFFICE and reader not in OFFICE:
            return 6
        return 7

    window = sorted((m for m in mails.values() if start <= utc(m['at']) <= stop), key=lambda m: (m['at'], m['id']))
    office, pairs, listed = 0, 0, []
    for m in window:
        if m['from'] not in OFFICE and not any(reader in OFFICE for reader in m['readers']):
            continue
        office += 1
        for reader in m['readers']:
            if m['from'] not in OFFICE and reader not in OFFICE:
                continue
            pairs += 1
            kind = judge(m['from'], reader, m['re'])
            if kind:
                listed.append((m, reader, kind))
    out = ['chain check of ' + str(store) + ' from ' + args[1] + ' to ' + args[2],
           'heads read: ' + str(files) + ' files, ' + str(len(mails)) + ' mails; in the window ' + str(len(window)) +
           ', of the office ' + str(office) + '; reader pairs ' + str(pairs) + ', joined ' + str(pairs - len(listed)) +
           ', not joined ' + str(len(listed))]
    out += ['  ' + m['id'] + ' ' + m['at'] + ' ' + m['from'] + ' -> ' + reader + ' (re: ' + str(m['re'] or 'none') + '): kind ' +
            str(kind) + ', ' + KINDS[kind] for m, reader, kind in listed]
    out.append('by kind: ' + ', '.join(str(k) + ' ' + str(sum(1 for _, _, kind in listed if kind == k)) for k in KINDS))
    if unreadable:
        out.append('heads not read whole, ' + str(len(unreadable)) + ':')
        out += ['  ' + path for path in unreadable]
    if unnamed:
        out.append('files not named by a mail id, not opened, ' + str(len(unnamed)) + ':')
        out += ['  ' + path for path in unnamed]
    if conflicts:
        out.append('copies whose heads differ, ' + str(len(conflicts)) + ':')
        out += ['  ' + text for text in conflicts]
    print('\n'.join(out))
    return 0


sys.exit(main())
PY
