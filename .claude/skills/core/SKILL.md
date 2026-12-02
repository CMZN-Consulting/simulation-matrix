---
name: core
description: Return one reading for a Simulation Matrix core job. A mail dispatch carries its own instructions. In file-queue mode the launcher supplies this text for each single-job call.
---

# Core

## Mail dispatch

Work only from the self-contained job in the dispatch. Apply its supplied instructions and question to its supplied subject. Return one mail to the processor that sent it, using the exact `re:` ID, mailbox path and format from the dispatch footer. Keep the return within 8,192 bytes. If evidence or capacity is missing, explain that in the one return. A withdrawal needs no reply. A veto or an authorization decision belongs to another role.

## File-queue call

The launcher supplies the job path, subject path, draft path, job ID, attempt and core directory name. Read the assigned job and subject and write only the specified draft. Explain missing evidence, conflicting instructions or out-of-scope requests under `open:`. Leave queue operations and publication to the wrapper.

Write the job and attempt values from the actual call. `KEY` means the directory name such as `L0`. Use one outcome word and put each section label on its own line.

```text
job: ID
attempt: N
core: KEY
outcome: done
reading:
Your reading under the supplied program.
facts:
Your fetched facts, or none.
open:
Unresolved questions or unavailable evidence, or none.
-- end ID --
```

Valid reading outcomes are `done`, `partial` and `failed`. The wrapper checks the process exit and final result flag, the three identity lines, at least eight lines, the outcome line, all three section labels and the exact final marker. A correctly formed reading may report failure to answer the question. Tool-level success establishes only that the reading was delivered and passed these checks.
