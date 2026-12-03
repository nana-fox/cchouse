#!/usr/bin/env bash
# Development-process gates (docs/dev-process.md): fixture cases, mutants, wrappers, workflow safety.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT

# Every acceptance case runs green, then each mutant of the rules must turn its target case red.
python3 -I -B "$ROOT/scripts/tests/dev_process_cases.py" --workdir "$work"

# The shell wrappers reach devflow through a real `gh` subprocess; bodies never enter argv.
mkdir "$work/bin"
cat >"$work/bin/gh" <<'MOCK'
#!/bin/bash
printf '%s\n' "$*" >>"$GH_LOG"
case "$*" in
  "repo view"*) echo o/r ;;
  *"repos/o/r/issues/5?"*|*"repos/o/r/issues/5/"*) echo '[]' ;;
  *"repos/o/r/issues/5") echo '{"number":5,"state":"open","labels":[]}' ;;
  *) echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;;
esac
MOCK
chmod +x "$work/bin/gh"
export GH_LOG="$work/gh.log" PATH="$work/bin:$PATH" DEVFLOW_RETRY_SLEEP=0
unset GITHUB_REPOSITORY
out="$("$ROOT/scripts/dev/dispatch.sh" 5 design --model model-a)"
case "$out" in *'"kind": "dispatch-release"'*'"role": "design"'*) ;; *) echo "RED: design dispatch not released: $out" >&2; exit 1 ;; esac
if "$ROOT/scripts/dev/dispatch.sh" 5 implement --model model-a 2>"$work/err"; then
  echo "RED: implement released without an approval" >&2; exit 1
fi
grep -q '拒绝' "$work/err"
set +e
"$ROOT/scripts/dev/merge.sh" >/dev/null 2>&1; usage=$?
"$ROOT/scripts/dev/merge.sh" 404 >/dev/null 2>&1; missing=$?
set -e
[ "$usage" = 2 ] && [ "$missing" = 2 ] || { echo "RED: merge.sh exit codes $usage/$missing" >&2; exit 1; }
if grep -q -- '-f body\|-F body\|--body' "$GH_LOG"; then
  echo "RED: a comment body reached gh argv" >&2; exit 1
fi

for script in "$ROOT"/scripts/dev/*.sh; do bash -n "$script"; done

# Workflow safety: default-branch code only, minimal permissions, no event text in shell.
ruby -ryaml - "$ROOT" <<'RUBY'
root = ARGV.fetch(0)
def check(condition, message)
  abort("RED dev-process: #{message}") unless condition
end
load = ->(name) { YAML.safe_load(File.read(File.join(root, '.github', 'workflows', name))) }
design, verify = load.call('design-gate.yml'), load.call('verify-gate.yml')
check(design.fetch('on').keys.sort == %w[issue_comment issues pull_request_target], 'design-gate triggers')
check(design.dig('on', 'pull_request_target', 'types').sort == %w[edited opened ready_for_review reopened synchronize],
      'design-gate PR event types')
check(design.dig('on', 'issue_comment', 'types').sort == %w[created deleted edited], 'design-gate comment types')
check(verify.fetch('on').keys.sort == %w[issues pull_request_target], 'verify-gate triggers')
check(verify.dig('on', 'issues', 'types') == ['closed'] && verify.dig('on', 'pull_request_target', 'types') == ['closed'],
      'verify-gate event types')
expected = {
  design => { 'gate' => { 'contents' => 'read', 'issues' => 'read', 'pull-requests' => 'read', 'statuses' => 'write' } },
  verify => { 'closed-issue' => { 'contents' => 'read', 'issues' => 'write', 'pull-requests' => 'read' },
              'post-merge' => { 'contents' => 'read', 'issues' => 'write', 'pull-requests' => 'read' } },
}
expected.each do |workflow, jobs|
  check(workflow.fetch('permissions') == {}, "#{workflow['name']} top-level permissions are not empty")
  check(workflow.fetch('jobs').keys.sort == jobs.keys.sort, "#{workflow['name']} jobs changed")
  jobs.each do |id, permissions|
    job = workflow.dig('jobs', id)
    check(job.fetch('permissions') == permissions, "#{workflow['name']}/#{id} permissions")
    checkout = job.fetch('steps').find { |step| step['uses'].to_s.start_with?('actions/checkout@') }
    check(checkout.dig('with', 'ref') == '${{ github.event.repository.default_branch }}', "#{id} checks out non-default code")
    check(checkout.dig('with', 'persist-credentials') == false, "#{id} persists credentials")
    runs = job.fetch('steps').map { |step| step['run'] }.compact.join("\n")
    check(!runs.include?('${{'), "#{id} interpolates expressions into shell")
    check(runs.include?('python3 -I scripts/dev/devflow.py'), "#{id} does not use the shared rules")
    env = job.fetch('steps').map { |step| step['env'] }.compact.reduce({}, :merge).values.join("\n")
    check(!env.match?(/\.(body|title|head_ref|label)\b|comment\./), "#{id} passes event text through env")
  end
end
check(verify.dig('jobs', 'post-merge', 'if').include?('merged == true'), 'post-merge must only follow merged PRs')
puts 'dev-process: workflows read the default branch with minimal permissions'
RUBY
echo 'dev-process: fixtures, mutants, wrappers and workflows passed'
