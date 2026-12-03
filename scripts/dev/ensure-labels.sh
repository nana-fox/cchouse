#!/usr/bin/env bash
# Create or update the labels used by docs/dev-process.md. Safe to rerun; the coordinator runs it.
set -euo pipefail
repo="${1:-}"
args=()
if [ -n "$repo" ]; then
  args=(--repo "$repo")
fi
while IFS='|' read -r name color description; do
  gh label create "$name" --color "$color" --description "$description" --force ${args[@]+"${args[@]}"}
done <<'LABELS'
status:triage|ededed|待分诊
status:design|c5def5|待设计
status:design-review|bfd4f2|设计审查中
status:approved|0e8a16|设计已批准
status:implementing|fbca04|实现中
status:verify|d93f0b|待验证
decision-needed|b60205|待维护者拍板
blocked|000000|被阻塞
hotfix|e11d21|紧急修复：审查与实现并行，合并仍需批准
LABELS
