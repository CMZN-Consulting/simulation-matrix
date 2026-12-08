# Simulation Matrix

Simulation Matrix gives several model sessions the same question and records how they reached their answers. A manager assigns up to four processors independent reading instructions. Each processor saves its first reading before discussing the subject or asking one of six shared cores for help. The manager then writes a single synthesis, preserving disagreements and missing evidence.

For example, imagine a proposed ferry timetable. Give the same timetable to three processors. One reads it as a passenger catching the last boat, one checks tide and turnaround constraints, and one looks for an itinerary that the proposal makes impossible. A core can independently check a disputed connection using the two timetable rows supplied in its job. A missing tide table remains an open question in the final answer.

The [evaluation protocol](protocol/eval.md) defines what counts as an independent reading, a hand-in and a completed evaluation. The repository supplies the protocol, role instructions, dispatch and audit tools, a separate file-queue implementation, and offline tests using synthetic messages and stand-in processes; it does not include worked example evaluations or recorded model transcripts. A live deployment supplies the model sessions, their launch settings and the mail carrier.

## Use as a Tmux Workplace office

The [office export](workplace/STRUCTURE.typify) installs one office named Simulation-Matrix. Coordination holds S Manager, Simulation holds four processors and Cores holds six readers. Manager and processors request Opus. The core rows request Sonnet at xhigh, high and medium effort respectively. The office launches the mail-oriented core role. The file queue remains available separately.

Use a Foundation site with Start version 3 or later. It selects a version 1 seat adapter and passes the Matrix role’s arguments to Claude Code. From the site root, install the method in the directory the seats will use and copy its office programs into the site configuration. The Foundation guide installs both Matrix offices on one floor. [Worked example](https://github.com/CMZN-Consulting/tmux-workplace-foundation/blob/c78c8d33069a106a5fd869adc56c97c4a3c12126/examples/matrix-offices.md)

```sh
mkdir -p matrices config/offices
git clone https://github.com/CMZN-Consulting/simulation-matrix matrices/simulation-matrix
cp -R matrices/simulation-matrix/workplace config/offices/simulation
```

If you redistribute the copied office separately from the method checkout, include `matrices/simulation-matrix/LICENSE.md` in the distribution’s licenses directory beside the office configuration.

Add `{ "source": "offices/simulation", "floor": "foundation" }` to `config/workplace.json` under an `offices` array (creating the key if absent). The two Matrix offices can share that floor and the same Claude adapter. Create or update `config/programs/KINDS.typify` so it declares `kind : claude` once. Run the following in the Foundation site (Python 3 is required on the host for office imports and adapter checks) and place the printed line once in `config/programs/HARNESSES.typify` (creating the file if absent, or alongside any existing bindings).

```sh
./workplace help > /dev/null
adapter=$(realpath -e -- frame/adapters/claude/bin/workplace-adapt-claude) &&
  jq -nr --arg adapter "$adapter" '"claude : " + ([$adapter, "--workplace-seat-v1"] | tojson)'
```

The site supplies the adapter executable and a `claude` executable on the seat’s `PATH`. Each exported seat supplies its native Claude arguments, including its session name, model, effort and project skill. Run `./workplace plan` and inspect the roster before building. The seats start in `matrices/simulation-matrix` so Claude can load the method’s skills. The adapter reports process readiness and uses Claude's interactive approvals. Mail pointers are manual. An operator can prompt a seated reader to check its inbox.

For API billing on an enforced seat, configure a seat view and declare `auth : claude-api` in its `RUNTIME.typify`. Provide `ANTHROPIC_API_KEY` through the site’s private runtime configuration. The shared formatter checks the office programs after assembly in Foundation. Use `bun install --frozen-lockfile` and `bun run format:check` for the method checkout. [Workplace office imports](https://github.com/CMZN-Consulting/tmux-workplace/blob/main/docs/offices.md)

For a site on the earlier direct-command interface, use the matching revisions of the [office export](https://github.com/CMZN-Consulting/simulation-matrix/tree/2c7e2015f47fb875079cf0482f6d1d08538027cb/workplace) and [Foundation starter](https://github.com/CMZN-Consulting/tmux-workplace-foundation/tree/6c78b09ccc220ef37802a91de51b53f194c31c80), and insert `"--"` before the final `"/core ..."` argument in all six `workplace/OFFICE[simulation]/ROOM[cores]/SEAT[*]/run/START.typify` files so Claude Code's variadic `--tools` flag does not consume the role prompt (later fixed on the adapter interface in commit `98e6b0a`).

For the mail route, provide the processor and core mailboxes, record directories and reach described under **Mail integration** below. The operator starts and points the readers for this office. The core file queue can also run independently with the configured workers described below.

## Run the offline checks

From the repository root on Linux with Bash, Python 3 and `/proc`, run:

```sh
bash tests/dispatch.sh
bash tests/chain-check.sh
bash tests/core-queue.sh
```

These tests use temporary directories, synthetic messages and stand-in processes. They exercise dispatch limits, ordering, recovery and result handling without starting a model session. To check formatting, install Bun and run:

```sh
bun install --frozen-lockfile
bun run format:check
```

## Roles and first run

| Role              | Instructions                                                                                           | Responsibility                                                                        |
| ----------------- | ------------------------------------------------------------------------------------------------------ | ------------------------------------------------------------------------------------- |
| Directing session | This README and the protocol                                                                           | Supply the question, source material and budget. Receive the final record.            |
| Manager           | Shared instructions, protocol and [manager skill](.claude/skills/manager/SKILL.md)                     | Size the evaluation, write programs, wait for hand-ins and synthesize once.           |
| Processor         | Shared instructions, protocol and [processor skill](.claude/skills/processor/SKILL.md)                 | Read the subject, freeze independently and account for any peer or core contribution. |
| Core              | The self-contained mail dispatch, or the [core skill](.claude/skills/core/SKILL.md) in file-queue mode | Return one reading under the instructions supplied with its job.                      |

The [shared instructions](CLAUDE.md) define counting and evidence conventions. Programs can assign different reading instructions to each processor. A program name alone carries no instructions.

Use a separate non-public directory for evaluation subjects, private mail and records. Run the following in Bash from the checkout root to initialize a new empty layout:

```bash
export MATRIX_DESK="$(realpath -m ../simulation-matrix-data)"
mkdir -p "$MATRIX_DESK"/cells/manager "$MATRIX_DESK"/cells/processor-{0,1,2,3}
mkdir -p "$MATRIX_DESK"/{in,evals} "$MATRIX_DESK"/releases/{L0,R0,L1,R1,L2,R2}
mkdir -p cores/{L0,R0,L1,R1,L2,R2}
for row in 0 1 2; do
  bash scripts/core-queue.sh init "jobs/row-$row"
done
```

Keep each original subject in `$MATRIX_DESK/in/E-0001.md` or the corresponding fresh eval ID. Each reader owns its cell under `cells/`. Use an `E-0001.` prefix within the cell for frozen and final readings, vetoes and results. The manager writes the closed evaluation to `evals/E-0001.md`. Retain the records and their hashes across restarts.

### Mail integration

The sending processor uses `MATRIX_MAILBOX` for its own mailbox. Set `MATRIX_CORE_MAILBOX` to the absolute path where each receiving core sees its own mailbox. Both default to `/mailbox`. They may differ because the two sessions can have different filesystem views. `MATRIX_DESK` selects the shared record directory. `MATRIX_PROTOCOL_ROOT` selects the method checkout when an explicit root is needed.

The carrier must connect requests in `out/` with delivery in `in/`, acknowledgements in `answers/`, and sent copies in `sent/`. The request uses `to:`, `subject:`, an optional `re:` and a line containing `---` before the body. Core returns use the exact one-write format embedded in their dispatch. Validate the integration with a synthetic job and its matching return before using private material. Confirm that delivery actually starts a recipient turn when unattended operation is needed.

For the frame’s regular enforced mailbox, declare the visible mail path (for example `mail : /mailbox`) in a mail-enabled site with seat views. The frame mounts each seat's own `in`, `out`, `sent` and `answers` at that same path. In this example both variables are `/mailbox`. Each core has only Read and Write; neither this repository nor `tmux-workplace` ships a Claude mailbox publishing hook, so the operator must supply a site-local hook implementing the draft-publishing convention noted in the frame's [seat instructions](https://github.com/CMZN-Consulting/tmux-workplace/blob/main/share/seat-page.md) (publishing a completed hidden `out/.send-ID.md` draft as `out/ID.md`). Without such a hook the return stays a draft. The processor protocol needs all four ordinary directories; an endpoint with only `client-*` directories requires a site adapter.

The manager's `assign` records the processor IDs and deadline in the private record. The manager then sends each assignment. For example, with the frame’s `workplace-mail` helper on PATH and `MATRIX_MAILBOX` set in the manager seat:

```sh
bash scripts/dispatch.sh assign E-0001 0 15
workplace-mail --box "$MATRIX_MAILBOX" --to 'S Processor 0' --subject 'E-0001 assignment' < "$MATRIX_DESK/in/E-0001.md"
```

Supply the reading program and subject path in the assignment. The processor freezes its independent reading before issuing its first core job. Keep manager-to-processor and processor-to-core mail reachable in both directions. Check the first delivered core request, its matching published return and the eventual processor hand-in before starting unattended work. A delivery receipt records transport; proof that a model read the letter needs a separate observation.

The normal addresses are `S Manager`, `S Processor 0` through `S Processor 3`, and `S Core (L0)`, `S Core (R0)` through row 2. Seat identity and access grants come from the deployment. Supply each processor with write access to its own cell, sufficient read access for permitted peer reads, and a common view of the processor 0 cell directory used for file locking. Role instructions govern when a reader may open peer work.

### Dispatch commands

Run `bash scripts/dispatch.sh` with the arguments in the table. Here `P` is a processor ID such as `P0`, `E` an eval ID such as `E-0001`, and `CORE` one of `L0 R0 L1 R1 L2 R2`.

| Arguments                                    | Operation                                                                                                                                                                 |
| -------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `assign E USED MINUTES`                      | Manager records the used processors and the assignment deadline. For two readers use `0,1`. The manager separately sends the assignments.                                 |
| `state P E`, `read P E`                      | Inspect core availability. The latter also shows the processor its unseen room-chat lines.                                                                                |
| `freeze P E READING`                         | Record the digest of the processor's frozen reading.                                                                                                                      |
| `say P E cores TEXT`, `say P E subject TEXT` | Coordinate core use, or discuss the subject after freezing.                                                                                                               |
| `dispatch P E CORE JOB [MINUTES]`            | Send one complete job to one core. Default 10 minutes, range 1–30.                                                                                                        |
| `return P E MAIL_ID`                         | Record the received return against its dispatch and sender.                                                                                                               |
| `withdraw P E DISPATCH_ID`                   | End an open dispatch and send its withdrawal notice.                                                                                                                      |
| `hand-in P E RESULT [NOTE]`                  | Send the manager the digest and location of the processor's result; optional `NOTE` is a path to a UTF-8 text file placed at the start of the mail's body (if non-blank). |
| `record E`                                   | Read the dispatch and room-chat record for synthesis.                                                                                                                     |

A dispatch occupies one core and contains at most 32,768 bytes including its envelope and instructions. The core is asked to reply once within 8,192 bytes. The processor records and flags an oversized return. A hand-in is at most 12,288 bytes. A processor can hold two dispatches concurrently. Once it reaches two, it waits until both end before issuing another. The CLI uses exit status 0 for completion, 1 for refusal and 2 for a fault. A timeout waiting for the carrier can leave a request awaiting settlement. Reconcile its ID with `read` before further action.

The directing session can audit the mail chain over the interval from the order to the result. Run `bash scripts/chain-check.sh STORE FROM TO [--da NAME] [--dl NAME]` outside the seats. Supply UTC timestamps in `YYYY-MM-DDTHH:MM:SSZ` form and a store with per-seat `in/` and `sent/` directories. The two optional names identify the directing session and lead. The report reads message headers, checks sender/recipient combinations and identifies unreadable or conflicting records. Review its findings in context.

## File queue

A separate transport implements durable jobs on a local filesystem. Each of the two cores in a row competes for its row's queued jobs. The mail dispatch protocol addresses an individual core. Choose one transport for a given job.

Use `bash scripts/core-queue.sh` with the following commands. `ROW` is `jobs/row-0`, `jobs/row-1` or `jobs/row-2`. `CORE` is its matching directory, such as `cores/L0`, and `CELL` is the originating processor's cell.

| Arguments                                    | Operation                                                                                                     |
| -------------------------------------------- | ------------------------------------------------------------------------------------------------------------- |
| `init ROW`                                   | Initialize queue, lock and halt locations.                                                                    |
| `worker ROW CORE -- PROGRAM [ARG...]`        | Start a worker using the supplied executable and arguments for each core call.                                |
| `worker ROW CORE --claude MODEL [EFFORT]`    | Start a worker using a separately installed, configured Claude Code client.                                   |
| `put ROW CELL ID JOB.md`                     | Publish an immutable job, identified by eval, processor and sequence, such as `E-0001.P0.01`.                 |
| `collect ROW CELL ID`, `retry ROW CELL ID`   | Collect a return or authorize an eligible retry after an ended attempt.                                       |
| `withdraw ROW CELL ID`                       | Withdraw a queued job or arrange disposal of its eventual unopened return.                                    |
| `halt ROW manager\|dl`, `go ROW manager\|dl` | Apply or remove the named authority's own halt.                                                               |
| `release ROW manager\|dl ID REASON`          | Release a matching uncollected result or, with outside authority and verified call termination, a held claim. |

A queue job starts with `job: ID` and contains exactly one whole `subject: PATH` line. The file supplies its stance, question, budget and expected return. Bundle multiple authorized inputs into a single subject file when needed. The wrapper supplies the job, subject and draft paths, core identity and attempt number to the call. The [core skill](.claude/skills/core/SKILL.md) defines the draft layout.

Persist the intention to publish before `put` and keep its disposition afterwards. The queue retains attempts, receipts and accepted or released results. A live or uncertain former call can block recovery. Verify its end before an operator releases the claim. An already committed result stays terminal. Keep raw queues, prompts, model output and per-run receipts in private storage.

## License

Copyright © 2026 CMZN LTD. Simulation Matrix is distributed under the MIT license. [License](LICENSE.md)
