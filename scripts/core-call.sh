#!/usr/bin/env bash
set -euo pipefail
: "${MATRIX_PROMPT:?}"
: "${MATRIX_JOB:?}"
: "${MATRIX_SUBJECT:?}"
: "${MATRIX_DRAFT:?}"
: "${MATRIX_TEXTS:?}"
: "${MATRIX_MODEL:?}"
export CLAUDE_CODE_DISABLE_CLAUDE_MDS=1
export CLAUDE_CODE_DISABLE_AUTO_MEMORY=1
export CLAUDE_CODE_SKIP_PROMPT_HISTORY=1
args=(
  -p "$MATRIX_PROMPT"
  --model "$MATRIX_MODEL"
  --tools Read,Write
  --permission-mode dontAsk
  --allowedTools "Read(//${MATRIX_JOB#/})" "Read(//${MATRIX_SUBJECT#/})" "Edit(//${MATRIX_DRAFT#/})"
  --disable-slash-commands
  --append-system-prompt-file "$MATRIX_TEXTS"
  --no-session-persistence
  --settings '{"crossSessionInbound":"refuse"}'
  --output-format stream-json
  --verbose
)
if [[ -n ${MATRIX_EFFORT:-} ]]; then
  args+=(--effort "$MATRIX_EFFORT")
fi
exec claude "${args[@]}"
