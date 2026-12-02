# Evaluation protocol

An evaluation, or **eval**, addresses one question about a fixed subject. Save the original order, its exact bytes and its digest. A changed subject receives a new ID. Each used processor receives one assignment, and the manager synthesizes the results once.

## Size the evaluation

The manager records which independent choices could change the answer and which biases a reader might miss in its own interpretation. Give each used processor a program that covers a choice or provides an independent check where a shared bias matters. Explain why the set is sufficient. Record which processors remained unused and any shared model, prior context or evidence that limits the claimed independence.

Use up to four processors numbered from 0. Each program says what to read, how to work, what to leave aside and what to return. Supply the program name, source references and digests, question, constraints, deadline and return form in the assignment. Keep the assignment within 4 KiB. If necessary, include a pointer to the exact program in the manager's cell with its SHA-256 digest. Include a request to coordinate the shared cores. Each program and the original eval order end with the literal directive `<u define this>`. It delegates the answers to the assigned reader and requests the three closing items below.

If four normal processors cannot supply the needed independent views, record **“This ask is not optimal for this unit typed Matrix Unit”** and explain the missing capability. The included tools support four processors and six cores. A larger topology requires separate implementation and validation. Repeated readings in one conversation share the earlier context.

## Run one assignment

1. The directing session issues the order to the manager, who reserves an eval ID. The manager records its sizing decision, the programs and a common deadline. It records the used processors through `dispatch.sh assign`, then mails each one its assignment.
2. Each processor reads the full assigned subject and saves its own first reading. It marks the freeze through `dispatch.sh freeze`. Before that mark, processors may coordinate use of the cores. Subject discussion, peer readings and core dispatch begin only after the processor's own freeze.
3. After freezing, processors can open the other processors' named frozen readings and use the processor room-chat. They share the six cores. A dispatch contains everything the chosen core may use. A core returns once to its originating processor.
4. Each processor retains two distinct parts in its final result. First comes its reading under the assigned program. Second comes its interpretation of the peer readings and room-chat it actually saw. Record unavailable peer work, evidence, uncertainty, and any core contributions.
5. The processor hands in once after its open dispatches end. Hand-in also requires every used processor's freeze, unless the assignment deadline has passed. A dispatch ends on recorded return, withdrawal, expiry or carrier refusal. If a late return is used, record that decision. An uncertain delivery remains identifiable and must be reconciled.
6. When every used processor has handed in or the deadline arrives, the manager reads their submissions, the room-chat and the dispatch record, then writes one synthesis. Identify missed hand-ins, silent cores and open obligations. Stop new simulation at the deadline. Account for all outstanding work before closing.
7. Return a pointer to the final eval with its SHA-256 digest in at most fifteen lines. The directing session retains the outside record, audits the mail chain over the eval window and reports measured costs when available.

An explicit overall budget takes precedence. The defaults are 150 minutes for an eval and 45 minutes for an assignment. The assignment deadline is the earlier of assignment time plus its budget and the overall deadline. A core dispatch defaults to 10 minutes and accepts 1–30. Preserve exact UTC deadlines, partial results and holds on recovery. Keep an existing eval on its initial protocol edition. Between evals, a new edition takes effect after the manager and all four processors reload the agreed source revision and record acknowledgements.

## Veto and synthesis

If the eval proposes an act, assign exactly one used processor to write a veto reading examining damage the record predicts from that act. Name the act and conditions it covers. Its author writes it independently before any core return. Preserve its bytes through hand-in and synthesis. If it is missing, or a revision changes the act or conditions, record an unresolved hold. Only the authorized lead can lift a veto. An eval can end without proposing an act.

In the synthesis, say which contributions came from which programs and where the manager exercised judgment. Preserve disagreement and separate observations from assumptions. End every answer, including a partial or an exit, with:

1. **Marks.** Identify parts grounded in the subject, a specimen or a measurement as confidently specific, naming their grounds. Mark choices supplied by the reader as knowingly arbitrary.
2. **Count.** Count choices under each mark over a stated span. Give the previous iteration's pair when comparable. Record the absence of a comparable predecessor on a first iteration.
3. **One specimen.** Name the single example, statement, yes/no answer or measurement that would resolve the most remaining choices.

## Influence and cost

Each processor's result header contains `eval`, `processor`, `stance` (its actual program name), `outcome` (done, partial, failed or halted), `row0`, `row1`, `row2` and `shift`. Each row has `jobs=N read=K changed=M`. Count all dispatches to its two cores in N, returns opened before the final reading in K, and returns credited with a change in M. Retain the dispatch IDs for each attribution. Count each credited return once. Check M ≤ K ≤ N. An unused row has three zero counts when it had no jobs, and may have jobs with zero reads when returns never entered the reading.

Measure `shift` as insertion/deletion line distance between the frozen and final reading bodies: `lines(A) + lines(B) - 2 × LCS(A,B)`. Split UTF-8 text on LF, ignore one final LF and preserve case, blanks and spaces. A replacement counts as two. A claimed change with zero shift requires investigation. Shift by itself cannot establish a contribution's cause or value.

The directing session can count influence across ten closed normal evals, including every used processor's header. A row is used if any return was read. A used row with zero credited changes throughout the window is eligible for retirement. The directing session owns that decision. Track attempt cost, token counts, elapsed time and influence separately. Unmeasured values are unknown. Later cost measurements can be appended as dated addenda.
