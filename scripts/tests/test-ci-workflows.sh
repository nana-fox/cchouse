#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
ruby -ryaml -ropen3 -rtmpdir -rfileutils -rjson - "$ROOT" <<'RUBY'
root = ARGV.fetch(0)
def require_check(condition, message)
  abort("RED CI: #{message}") unless condition
end
paths = %w[ci macos-verify scheduled-verify].map { |file| File.join(root, '.github', 'workflows', "#{file}.yml") }
paths.each { |path| require_check(File.file?(path), "missing #{File.basename(path)}") }
daily, macos_verify, scheduled = paths.map { |path| YAML.safe_load(File.read(path), aliases: true) }
require_check(daily.fetch('on') == {'push' => {'branches' => ['main']}, 'pull_request' => nil},
              'required checks must run for all PRs and main pushes')
require_check(daily.fetch('permissions') == {'contents' => 'read', 'actions' => 'read'},
              'workflow must keep least-privilege read permissions for contents and actions')
daily_jobs = daily.fetch('jobs')
require_check(daily_jobs.transform_values { |job| job.values_at('name', 'runs-on') } == {
                'preflight' => ['Preflight & privacy', 'ubuntu-latest'],
                'shell-linux' => ['Shell checks (Linux)', 'ubuntu-latest'],
                'guestd-linux' => ['Linux guest daemon', 'ubuntu-latest'],
                'gate' => ['CI gate', 'ubuntu-latest'],
              }, 'required check names or runners changed')
require_check(daily_jobs.none? { |_id, job| job['runs-on'].to_s.start_with?('macos') },
              'ci.yml must stay Linux-only with zero macOS runners')
preflight = daily_jobs.fetch('preflight')
require_check(!preflight.key?('if') && !preflight.key?('needs') && preflight['timeout-minutes'] == 5,
              'preflight must start unconditionally with a five-minute timeout')
# Each exact job condition defines which scopes can request its runner.
{
  'shell-linux' => "needs.preflight.outputs.kind != 'docs' && needs.preflight.outputs.kind != 'version-bump' && needs.preflight.outputs.kind != 'swift'",
  'guestd-linux' => "needs.preflight.outputs.kind != 'docs' && needs.preflight.outputs.kind != 'version-bump' && needs.preflight.outputs.kind != 'scripts' && needs.preflight.outputs.kind != 'swift'",
}.each do |job_id, condition|
  job = daily_jobs.fetch(job_id)
  require_check(job['needs'] == 'preflight' && job['if'] == condition,
                "#{job_id} must require successful preflight with exact condition #{condition}")
end
gate = daily_jobs.fetch('gate')
other_job_ids = daily_jobs.keys - ['gate']
require_check(gate['if'] == '${{ always() }}' &&
              gate['needs'].is_a?(Array) &&
              gate['needs'].uniq == gate['needs'] &&
              gate['needs'].sort == other_job_ids.sort &&
              gate['timeout-minutes'].is_a?(Integer) && gate['timeout-minutes'] > 0 && gate['timeout-minutes'] <= 5,
              'gate must run always() on Ubuntu after every other CI job with a short timeout')
gate_steps = gate.fetch('steps')
require_check(gate_steps.length == 1, 'gate must contain a single verification step')
gate_step = gate_steps.first
gate_env = gate_step.fetch('env')
expected_result_refs = other_job_ids.map { |id| "${{ needs.#{id}.result }}" }.sort
require_check(!gate_step.key?('if') && !gate_step.key?('continue-on-error') &&
              gate_env.is_a?(Hash) && gate_env.values.sort == expected_result_refs,
              'gate step must run unconditionally and read every needed job result via env')
gate_env_by_job = other_job_ids.to_h do |id|
  key, = gate_env.find { |_k, v| v == "${{ needs.#{id}.result }}" }
  [id, key]
end
gate_script = gate_step.fetch('run')
conditional_jobs = other_job_ids - ['preflight']
run_gate = lambda do |results|
  env = results.each_with_object({}) { |(job_id, result), acc| acc[gate_env_by_job.fetch(job_id)] = result }
  Open3.capture2e(env, 'bash', '-euo', 'pipefail', '-c', gate_script)
end
all_success = other_job_ids.to_h { |id| [id, 'success'] }
{
  'all success' => [all_success, true],
  'docs/version-bump skip all conditional jobs' => [all_success.merge(conditional_jobs.to_h { |id| [id, 'skipped'] }), true],
  'scripts skips guestd-linux' => [all_success.merge('guestd-linux' => 'skipped'), true],
  'swift-only skips shell-linux and guestd-linux' => [all_success.merge('shell-linux' => 'skipped', 'guestd-linux' => 'skipped'), true],
  'preflight failure' => [all_success.merge(conditional_jobs.to_h { |id| [id, 'skipped'] }).merge('preflight' => 'failure'), false],
  'preflight cancelled' => [all_success.merge(conditional_jobs.to_h { |id| [id, 'skipped'] }).merge('preflight' => 'cancelled'), false],
  'preflight skipped' => [all_success.merge(conditional_jobs.to_h { |id| [id, 'skipped'] }).merge('preflight' => 'skipped'), false],
  'preflight empty' => [all_success.merge('preflight' => ''), false],
}.each do |label, (results, should_pass)|
  output, status = run_gate.call(results)
  require_check(status.success? == should_pass, "gate check for #{label} expected #{should_pass ? 'pass' : 'fail'}: #{output}")
end
conditional_jobs.each do |job_id|
  %w[failure cancelled timed_out].push('').each do |bad_result|
    output, status = run_gate.call(all_success.merge(job_id => bad_result))
    require_check(!status.success?, "gate must fail when #{job_id}=#{bad_result.inspect}: #{output}")
  end
end
require_check(daily_jobs.values.none? { |job| job.key?('permissions') },
              'jobs must inherit the workflow read-only permissions')
concurrency = daily.fetch('concurrency')
require_check(concurrency.fetch('group').include?('|| github.run_id') &&
              concurrency.fetch('cancel-in-progress').include?("github.event_name == 'pull_request'"),
              'a later push could cancel a main CI run')
daily_steps = daily_jobs.values.flat_map { |job| job.fetch('steps') }
daily_commands = daily_steps.map { |step| step['run'] }.compact.join("\n")
require_check(daily_steps.all? { |step| !step['uses'].to_s.start_with?('actions/') || step['uses'].match?(/@[0-9a-f]{40}\z/) },
              'actions must remain pinned to commit SHAs')
preflight_steps = preflight.fetch('steps')
checkout = preflight_steps.first
require_check(checkout['uses'].to_s.start_with?('actions/checkout@') && !checkout.key?('if') &&
              checkout.dig('with', 'fetch-depth') == 0 && checkout.dig('with', 'persist-credentials') == false,
              'preflight must check out full history without persisting credentials')
audit = preflight_steps.find { |step| step['run'] == 'scripts/privacy-audit.sh' }
require_check(audit && !audit.key?('if') && !audit.key?('continue-on-error'),
              'every PR and main push must pass the worktree privacy audit')
history_audit = preflight_steps.find { |step| step['name'] == 'Audit commit history' }
require_check(history_audit && !history_audit.key?('if') && !history_audit.key?('continue-on-error') &&
              history_audit.fetch('run').include?('scripts/privacy-audit.sh --git-history') &&
              history_audit.fetch('run').include?('${PR_BASE}..${PR_HEAD}') &&
              history_audit.fetch('run').include?('${PUSH_BEFORE}..${PUSH_AFTER}'),
              'preflight must audit commit-range history for every PR and main push')
scope = preflight_steps.find { |step| step['id'] == 'scope' }
require_check(scope && !scope.key?('if') &&
              preflight_steps.index(audit) < preflight_steps.index(history_audit) &&
              preflight_steps.index(history_audit) < preflight_steps.index(scope) &&
              scope.fetch('run').include?('scripts/ci-scope.py') &&
              preflight.fetch('outputs') == {'kind' => '${{ steps.scope.outputs.kind }}'} &&
              daily_steps.count { |step| step['id'] == 'scope' } == 1,
              'scope must run once after the worktree and history privacy audits and export only kind to downstream jobs')
tier = preflight_steps.find { |step| step['name'] == 'Print release tier for the PR candidate' }
require_check(tier && tier['if'] == "github.event_name == 'pull_request'" &&
              tier.fetch('run').include?('scripts/release-tier.sh --head "$PR_HEAD"'),
              'preflight must report release tier for every PR')
validate_plist = preflight_steps.find { |step| step['name'] == 'Validate Info.plist' }
require_check(validate_plist && validate_plist['if'] == "steps.scope.outputs.kind == 'version-bump'" &&
              validate_plist.fetch('run').start_with?('python3 -I '),
              'version-bump Info.plist validation must run with isolated Python on Ubuntu')
linux_steps = daily_jobs.fetch('guestd-linux').fetch('steps')
linux_test = linux_steps.find { |step| step['name'] == 'Test Linux guestd with systemd cgroup delegation' }
require_check(linux_test && !linux_test.key?('if') &&
              linux_test.fetch('run').include?('--property=Delegate=yes') &&
              linux_test.fetch('run').include?('CCH_TEST_DELEGATED_CGROUP=1') &&
              linux_test.fetch('run').include?('test --manifest-path rust/Cargo.toml -p cch-guestd --locked'),
              'Linux guestd must run locked tests in a delegated cgroup outside fast scopes')
linux_lint = linux_steps.find { |step| step['name'] == 'Lint Linux guestd and its tests' }
require_check(linux_lint && !linux_lint.key?('if') &&
              linux_lint.fetch('run').include?('clippy --manifest-path rust/Cargo.toml -p cch-guestd --all-targets --locked -- -D warnings'),
              'Linux guestd must run locked Clippy on all targets outside fast scopes')
shell_tests = daily_jobs.fetch('shell-linux').fetch('steps').find { |step| step['name'] == 'Run Linux shell tests' }
require_check(shell_tests && !shell_tests.key?('if') &&
              shell_tests.dig('env', 'CCH_HOSTILE') == '1' &&
              shell_tests.fetch('run').include?('zstd') &&
              shell_tests.fetch('run').include?('python3 -I scripts/run-shell-tests.py --lane linux'),
              'shell-linux must ensure zstd and run the Linux shell test lane')
require_check(!daily_commands.include?('soak-disk.sh'), 'the real VM disk soak reached push CI')
require_check(!daily_commands.match?(/verify-release-base|build-dmg|build-app/), 'heavy release work reached the push workflow')

# Non-blocking macos-verify.yml: schedule + workflow_dispatch only, pinned actions, isolated SwiftPM repo cache.
require_check(macos_verify.fetch('on').keys.sort == %w[schedule workflow_dispatch],
              'macos-verify.yml must only trigger on schedule and workflow_dispatch, never pull_request or push')
require_check(macos_verify.dig('on', 'schedule') == [{'cron' => '17 19 * * *'}],
              'macos-verify.yml schedule cron changed')
require_check(macos_verify.fetch('permissions') == {'contents' => 'read'},
              'macos-verify.yml must keep least-privilege contents: read permissions')
require_check(macos_verify.dig('concurrency', 'cancel-in-progress') == false,
              'macos-verify.yml concurrency must not cancel in-progress runs')
macos_jobs = macos_verify.fetch('jobs')
require_check(macos_jobs.transform_values { |job| job.values_at('name', 'runs-on') } == {
                'native' => ['Rust, App and CLI', 'macos-15'],
                'cold-download' => ['Runtime component download', 'macos-15'],
              }, 'macos-verify.yml must define the macos-15 native and cold-download jobs')
macos_native = macos_jobs.fetch('native')
require_check(macos_native['timeout-minutes'] == 30,
              'macos-verify.yml native job must have a 30-minute timeout')
macos_steps = macos_native.fetch('steps')
# A failing App test must not keep the download from running, so it has a job of its own.
cold_job = macos_jobs.fetch('cold-download')
require_check(cold_job['timeout-minutes'] == 60 && %w[needs if continue-on-error].none? { |key| cold_job.key?(key) },
              'the cold download must not depend on another job')
require_check(cold_job.fetch('steps').none? { |step| step['uses'].to_s.include?('cache') }, 'the cold download must not use a cache')
cold = cold_job.fetch('steps').last
require_check(cold['timeout-minutes'] == 35 && cold.dig('env', 'CCH_COLD_DOWNLOAD') == '1' &&
              cold['run'].to_s.include?('--filter ColdDownloadTests') && !cold.key?('if') && !cold.key?('continue-on-error'),
              'the cold-download job must end with the uncached download of every pinned runtime component')
# Run the step as GitHub does (bash -e, no pipefail): it passes only when the test passes and prints its marker.
[[0, true, true], [1, true, false], [0, false, false]].each do |status, marker, passes|
  Dir.mktmpdir do |dir|
    File.write(File.join(dir, 'swift'), "#!/bin/sh\n#{'echo Cold download verified 3 components' if marker}\nexit #{status}\n")
    File.chmod(0o755, File.join(dir, 'swift'))
    _, result = Open3.capture2e({'PATH' => "#{dir}:#{ENV.fetch('PATH')}"}, 'bash', '-e', '-c', cold['run'], chdir: dir)
    require_check(result.success? == passes, "cold download step with swift exit #{status}, marker #{marker} must #{passes ? 'pass' : 'fail'}")
  end
end
macos_commands = macos_steps.map { |step| step['run'] }.compact.join("\n")
require_check((macos_steps + cold_job.fetch('steps')).all? { |step| !step.key?('uses') || step['uses'].to_s.match?(/@[0-9a-f]{40}\z/) },
              'all actions in macos-verify.yml must be pinned to 40-char commit SHAs')
require_check(macos_steps.any? { |step| step['uses'].to_s.start_with?('Swatinem/rust-cache@') },
              'Rust cache is missing from macos-verify.yml')
repo_cache = macos_steps.find { |step| step['name'] == 'Cache SwiftPM dependency repositories' }
require_check(repo_cache && repo_cache['uses'].to_s.start_with?('actions/cache@') &&
              repo_cache.dig('with', 'path').to_s.include?('~/Library/Caches/org.swift.swiftpm') &&
              repo_cache.dig('with', 'path').to_s.include?('app/.build/repositories') &&
              repo_cache.dig('with', 'path').to_s.include?('cli/.build/repositories') &&
              repo_cache.dig('with', 'key').to_s.include?('Package.resolved') &&
              !repo_cache.dig('with', 'key').to_s.include?('rust/*/src/**'),
              'macos-verify.yml must cache SwiftPM dependency repositories keyed only on Package.resolved')
%w[app cli].each do |package|
  require_check(macos_steps.any? { |step| step['uses'].to_s.start_with?('actions/cache@') && step.dig('with', 'path') == "#{package}/.build" },
                "#{package}/.build cache is missing from macos-verify.yml")
end
app_cache = macos_steps.find { |step| step.dig('with', 'path') == 'app/.build' }.fetch('with')
require_check(app_cache.fetch('key').include?('rust/*/src/**') &&
              app_cache.fetch('restore-keys').include?('rust/Cargo.lock') &&
              app_cache.fetch('restore-keys').include?('rust/*/src/**'),
              'App .build cache key and restore-keys must remain bound to Rust sources and lockfiles')
macos_test = macos_steps.find { |step| step['name'] == 'Build and test from the checked-in lockfiles' }
require_check(macos_test && !macos_test.key?('if') &&
              macos_test.dig('env', 'CCH_CI_MAC_SHELL') == '1' &&
              macos_test.dig('env', 'CCH_HOSTILE') == '1' &&
              macos_test.fetch('run').include?('bash scripts/ci-native.sh test'),
              'macos-verify.yml must run ci-native.sh test with CCH_CI_MAC_SHELL=1 and CCH_HOSTILE=1')
require_check(!macos_commands.include?('soak-disk.sh'), 'the real VM disk soak reached macos-verify.yml')
require_check(!macos_commands.match?(/verify-release-base|build-dmg|build-app/), 'heavy release work reached macos-verify.yml')
require_check(scheduled.fetch('on').keys.sort == %w[schedule workflow_dispatch], 'scheduled/manual triggers are missing')
require_check(scheduled.dig('on', 'schedule').map { |entry| entry['cron'] }.sort == ['23 3 * * 0,2-6', '23 3 * * 1'] &&
              !scheduled.dig('jobs', 'runtime-sources').key?('if') &&
              scheduled.dig('jobs', 'latest-xcode', 'if') == "github.event_name == 'workflow_dispatch' || github.event.schedule == '23 3 * * 1'",
              'check runtime sources daily and compile latest Xcode weekly or manually')
require_check(scheduled.fetch('jobs').fetch('latest-xcode')['runs-on'] == 'xcode-27', 'latest job is not on the Xcode runner')
scheduled_commands = scheduled.fetch('jobs').values.flat_map { |job| job.fetch('steps') }.map { |step| step['run'] }.compact.join("\n")
scheduled_latest_steps = scheduled.fetch('jobs').fetch('latest-xcode').fetch('steps')
scheduled_build_idx = scheduled_latest_steps.index { |step| step['run'].to_s.include?('scripts/ci-native.sh build') }
scheduled_hooks_idx = scheduled_latest_steps.index { |step| step['run'].to_s.include?('scripts/check-release-test-hooks.sh') }
require_check(scheduled_commands.include?('scripts/select-latest-xcode.sh') && scheduled_build_idx, 'latest Xcode compile job is missing')
require_check(scheduled_hooks_idx && scheduled_hooks_idx > scheduled_build_idx,
              'scheduled release build must run scripts/check-release-test-hooks.sh after ci-native.sh build')
require_check(scheduled_commands.include?('scripts/check-runtime-sources.py app/Resources/runtime-manifest.json'), 'runtime source verification is missing')

Dir.mktmpdir do |repo|
  Dir.chdir(repo) do
    def git(*args)
      output, status = Open3.capture2('git', *args)
      require_check(status.success?, "fixture git #{args.first} failed")
      output.strip
    end
    def add(path, executable: false, content: "fixture\n")
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, content)
      File.chmod(executable ? 0o755 : 0o644, path)
      git('add', '--', path)
      git('commit', '-qm', 'change path')
      git('rev-parse', 'HEAD')
    end
    def add_files(entries)
      entries.each do |path, opts|
        executable = opts.is_a?(Hash) ? !!opts[:executable] : false
        content = opts.is_a?(Hash) && opts.key?(:content) ? opts[:content] : "fixture\n"
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, content)
        File.chmod(executable ? 0o755 : 0o644, path)
        git('add', '--', path)
      end
      git('commit', '-qm', 'change paths')
      git('rev-parse', 'HEAD')
    end
    def add_symlink(path, target)
      FileUtils.mkdir_p(File.dirname(path))
      File.symlink(target, path)
      git('add', '--', path)
      git('commit', '-qm', 'add symlink')
      git('rev-parse', 'HEAD')
    end
    def write_plist(short_ver, build_ver, bundle_id: 'com.cchouse.app', extra: '', executable: false)
      path = 'app/Resources/Info.plist'
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, <<~XML)
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
          <key>CFBundleIdentifier</key>
          <string>#{bundle_id}</string>
          <key>CFBundleShortVersionString</key>
          <string>#{short_ver}</string>
          <key>CFBundleVersion</key>
          <string>#{build_ver}</string>
          #{extra}
        </dict>
        </plist>
      XML
      File.chmod(executable ? 0o755 : 0o644, path)
      git('add', '--', path)
      git('commit', '-qm', 'update plist')
      git('rev-parse', 'HEAD')
    end

    api_state_file = File.join(repo, 'api-state.json')
    File.write(api_state_file, '{}')
    mock_server_py = <<~'PY'
      import http.server, json, sys, urllib.parse
      state_path = sys.argv[1]
      class Handler(http.server.BaseHTTPRequestHandler):
          def log_message(self, *args): pass
          def do_GET(self):
              state = json.load(open(state_path))
              parsed = urllib.parse.urlsplit(self.path)
              qs = urllib.parse.parse_qs(parsed.query)
              if parsed.path == "/repos/nana-fox/cchouse/actions/workflows/ci.yml/runs":
                  sha = qs.get("head_sha", [""])[0]
                  payload = state.get("runs", {}).get(sha)
                  if payload is None:
                      payload = {"workflow_runs": []}
                  if isinstance(payload, int):
                      self.send_response(payload); self.end_headers(); return
                  body = json.dumps(payload).encode()
                  self.send_response(200); self.send_header("Content-Type", "application/json"); self.end_headers(); self.wfile.write(body)
                  return
              if parsed.path.startswith("/repos/nana-fox/cchouse/actions/runs/") and parsed.path.endswith("/jobs"):
                  run_id = parsed.path.split("/")[-2]
                  payload = state.get("jobs", {}).get(run_id, {"jobs": []})
                  body = json.dumps(payload).encode()
                  self.send_response(200); self.send_header("Content-Type", "application/json"); self.end_headers(); self.wfile.write(body)
                  return
              self.send_response(404); self.end_headers()
      srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
      print(srv.server_address[1], flush=True)
      srv.serve_forever()
    PY

    api_io = IO.popen(['python3', '-u', '-c', mock_server_py, api_state_file])
    api_port = api_io.gets&.strip
    require_check(api_port && api_port.match?(/\A[0-9]+\z/), 'failed to start mock GitHub API server')

    def make_ci_state(anchor_sha, status: 'completed', conclusion: 'success', worktree_conc: 'success', history_conc: 'success', shell_job: 'Shell checks (Linux)', shell_step: 'Run Linux shell tests', shell_conc: 'success', linux_test_conc: 'success', linux_lint_conc: 'success', branch: 'main', event: 'push')
      {
        'runs' => {
          anchor_sha => {
            'workflow_runs' => [{
              'id' => 9001, 'head_sha' => anchor_sha, 'head_branch' => branch,
              'event' => event, 'status' => status, 'conclusion' => conclusion
            }]
          }
        },
        'jobs' => {
          '9001' => {
            'jobs' => [
              {'name' => 'Preflight & privacy', 'status' => 'completed', 'conclusion' => 'success',
               'steps' => [
                 {'name' => 'Audit the worktree', 'status' => 'completed', 'conclusion' => worktree_conc},
                 {'name' => 'Audit commit history', 'status' => 'completed', 'conclusion' => history_conc},
               ]},
              {'name' => shell_job, 'status' => 'completed', 'conclusion' => 'success',
               'steps' => [{'name' => shell_step, 'status' => 'completed', 'conclusion' => shell_conc}]},
              {'name' => 'Linux guest daemon', 'status' => 'completed', 'conclusion' => 'success',
               'steps' => [
                 {'name' => 'Test Linux guestd with systemd cgroup delegation', 'status' => 'completed', 'conclusion' => linux_test_conc},
                 {'name' => 'Lint Linux guestd and its tests', 'status' => 'completed', 'conclusion' => linux_lint_conc},
               ]}
            ]
          }
        }
      }
    end

    begin
      git('init', '-q')
      git('config', 'user.name', 'Fixture')
      git('config', 'user.email', 'fixture')
      add('README.md')
      origin = write_plist('0.1.12', '13')
      base = add('rust/base-only.rs')

      base_env = {
        'GITHUB_WORKSPACE' => root,
        'GITHUB_REPOSITORY' => 'nana-fox/cchouse',
        'GITHUB_API_URL' => "http://127.0.0.1:#{api_port}",
        'GH_TOKEN' => 'test-token',
      }

      def check_scope(repo, script, env, expected_kind, label)
        output = File.join(repo, 'scope.txt')
        File.write(output, '')
        _, status = Open3.capture2(env.merge('GITHUB_OUTPUT' => output), 'bash', '-e', '-c', script)
        actual = File.read(output).lines.map(&:strip).reject(&:empty?).to_h { |line| line.split('=', 2) }
        expected = {'kind' => expected_kind}
        require_check(status.success? && actual == expected,
                      "wrong scope for #{label}: got #{actual.inspect}, expected #{expected.inspect}")
      end

      scope_script = scope.fetch('run')
      {
        "docs/中文\n名称.md" => 'docs', 'docs/screenshots/product.png' => 'docs',
        'docs/releases/README.md' => 'scripts', 'README.en.md' => 'scripts',
        'docs/ux/README.md' => 'full', 'docs/ux/matrix.md' => 'full', 'docs/ux/matrix/overview.png' => 'full',
        'docs/contracts/desktop-app.md' => 'full', 'docs/contracts/desktop-wire.tsv' => 'full',
        'docs/contracts/README.md' => 'full', 'docs/contracts/nested/spec.md' => 'full',
        'guest-image/README.md' => 'full', 'guest-image/build.sh' => 'full',
        'guest-image/scripts/write-manifest.py' => 'full', 'guest-image/files/claude' => 'full',
        'scripts/privacy-audit.py' => 'scripts', 'scripts/release-tier-allowlist.txt' => 'scripts',
        'guest-image/tests/test-ime-bridge.py' => 'scripts',
        'scripts/ci-scope.py' => 'full', 'scripts/ci-native.sh' => 'full',
        'scripts/with-case-sensitive-apfs.sh' => 'full', 'scripts/m1-gate-manifest.swift' => 'full',
        '.github/workflows/ci.yml' => 'full', '.github/workflows/scheduled-verify.yml' => 'full',
        'install.sh' => 'full', 'app/scripts/build-app.sh' => 'full',
        'app/Resources/runtime-manifest.json' => 'full',
        'app/Sources/CCHCore/BaseManifest.swift' => 'swift',
        'app/Sources/CCHCore/Core.swift' => 'swift', 'cli/Tests/CLITests.swift' => 'swift',
        'app/Package.swift' => 'full', 'rust/other.rs' => 'full', 'unknown.txt' => 'full',
      }.each do |path, expected_kind|
        git('checkout', '--quiet', '--detach', origin)
        head = add(path)
        check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'pull_request', 'PR_BASE' => base, 'PR_HEAD' => head), expected_kind, "PR #{path.inspect}")
      end

      git('checkout', '--quiet', '--detach', origin)
      readme_head = add('README.md', content: "updated readme\n")
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'pull_request', 'PR_BASE' => base, 'PR_HEAD' => readme_head), 'scripts', 'PR "README.md"')

      # PR executable scripts (100755), including guest tests from both lanes
      {
        'scripts/release.sh' => 'scripts',
        'scripts/tests/test-release.sh' => 'scripts',
        'scripts/githooks/pre-commit' => 'scripts',
        'guest-image/tests/test-color-scheme.sh' => 'scripts',
        'guest-image/tests/test-write-manifest.sh' => 'scripts',
        'guest-image/tests/test-data-root-guard.sh' => 'scripts',
        'guest-image/tests/test-first-use-claude.sh' => 'scripts',
        'guest-image/tests/test-future-unlisted.sh' => 'scripts',
      }.each do |path, expected_kind|
        git('checkout', '--quiet', '--detach', origin)
        head = add(path, executable: true)
        check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'pull_request', 'PR_BASE' => base, 'PR_HEAD' => head), expected_kind, "PR 100755 #{path.inspect}")
      end

      git('checkout', '--quiet', '--detach', origin)
      showcase_head = add_files(
        'README.md' => {content: "zh\n"},
        'README.en.md' => {content: "en\n"},
        'docs/screenshots/overview.png' => {content: "png1\n"},
        'docs/screenshots/terminal.png' => {content: "png2\n"},
      )
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'pull_request', 'PR_BASE' => base, 'PR_HEAD' => showcase_head), 'scripts', 'PR pure showcase README+screenshots')

      # Rust + App PR requires full scope
      git('checkout', '--quiet', '--detach', origin)
      rust_app_head = add_files(
        'rust/cch-guestd/src/main.rs' => {content: "fn main() {}\n"},
        'rust/cch-nethelper/src/lib.rs' => {content: "pub fn x() {}\n"},
        'app/Sources/CCHCore/Core.swift' => {content: "struct X {}\n"},
      )
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'pull_request', 'PR_BASE' => base, 'PR_HEAD' => rust_app_head), 'full', 'PR Rust+App')

      # Invalid/missing PR refs fail closed to full
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'pull_request', 'PR_BASE' => 'bad', 'PR_HEAD' => rust_app_head), 'full', 'PR invalid base SHA fails closed')

      # Mixed script / README + native / workflow / plist combinations must stay full
      [
        ['script + swift', {'scripts/tests/test-release.sh' => {executable: true}, 'app/Sources/CCHCore/Core.swift' => {}}],
        ['script + rust', {'scripts/privacy-audit.py' => {}, 'rust/other.rs' => {}}],
        ['script + workflow', {'scripts/privacy-audit.py' => {}, '.github/workflows/ci.yml' => {}}],
        ['README + swift', {'README.md' => {content: "updated\n"}, 'app/Sources/CCHCore/Core.swift' => {}}],
      ].each do |label, files|
        git('checkout', '--quiet', '--detach', origin)
        head = add_files(files)
        check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'pull_request', 'PR_BASE' => base, 'PR_HEAD' => head), 'full', "PR mixed #{label}")
      end

      git('checkout', '--quiet', '--detach', origin)
      ver_head = write_plist('0.1.13', '14')
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'pull_request', 'PR_BASE' => origin, 'PR_HEAD' => ver_head), 'version-bump', 'PR version-bump')
      plist_script = validate_plist.fetch('run')
      plist_path = 'app/Resources/Info.plist'
      valid_plist = File.read(plist_path)
      {
        'valid' => valid_plist,
        'valid prerelease' => valid_plist.sub('0.1.13', '0.1.13-rc.1'),
        'wrong bundle identifier' => valid_plist.sub('com.cchouse.app', 'com.example.other'),
        'missing version' => valid_plist.sub(%r{<key>CFBundleVersion</key>\s*<string>14</string>}, ''),
        'duplicate version' => valid_plist.sub('</dict>', '<key>CFBundleVersion</key><string>14</string></dict>'),
        'invalid short version' => valid_plist.sub('0.1.13', '0.1'),
        'invalid build string' => valid_plist.sub('<string>14</string>', '<string>01</string>'),
        'build number has wrong type' => valid_plist.sub('<string>14</string>', '<integer>14</integer>'),
        'unknown plist element' => valid_plist.sub('</dict>', '<unknown/></dict>'),
        'malformed XML' => valid_plist.sub('</dict>', ''),
      }.each do |label, content|
        File.write(plist_path, content)
        details, status = Open3.capture2e(base_env, 'bash', '-e', '-c', plist_script)
        require_check(status.success? == label.start_with?('valid'), "plist validation for #{label}: #{details}")
      end
      File.write(plist_path, valid_plist)

      git('checkout', '--quiet', '--detach', origin)
      write_plist('0.1.13', '14')
      plist_script = add('scripts/privacy-audit.py')
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'pull_request', 'PR_BASE' => origin, 'PR_HEAD' => plist_script), 'full', 'PR plist mixed with script')

      git('checkout', '--quiet', '--detach', origin)
      write_plist('0.1.13', '14')
      plist_contract = add('docs/contracts/desktop-app.md', content: "contract\n")
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'pull_request', 'PR_BASE' => origin, 'PR_HEAD' => plist_contract), 'full', 'PR plist mixed with docs/contracts')

      git('checkout', '--quiet', '--detach', base)
      contract_push = add('docs/contracts/desktop-app.md', content: "contract push\n")
      File.write(api_state_file, JSON.generate(make_ci_state(base)))
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'push', 'PUSH_BEFORE' => base, 'PUSH_AFTER' => contract_push), 'full', 'push docs/contracts stays full')

      git('checkout', '--quiet', '--detach', origin)
      write_plist('0.1.13', '14')
      plist_readme = add('README.md', content: "updated\n")
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'pull_request', 'PR_BASE' => origin, 'PR_HEAD' => plist_readme), 'full', 'PR plist mixed with README')

      # Existing script edits vs mode flips and symlinks
      git('checkout', '--quiet', '--detach', origin)
      script_base = add_files(
        'scripts/helper.py' => {executable: false, content: "v1\n"},
        'scripts/run.sh' => {executable: true, content: "v1\n"},
      )
      git('checkout', '--quiet', '--detach', script_base)
      edit_exec = add('scripts/run.sh', executable: true, content: "v2\n")
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'pull_request', 'PR_BASE' => script_base, 'PR_HEAD' => edit_exec), 'scripts', 'PR existing 100755 script edit')

      git('checkout', '--quiet', '--detach', script_base)
      flip_exec = add('scripts/helper.py', executable: true, content: "v1\n")
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'pull_request', 'PR_BASE' => script_base, 'PR_HEAD' => flip_exec), 'full', 'PR 100644 -> 100755 mode flip')

      git('checkout', '--quiet', '--detach', script_base)
      flip_nonexec = add('scripts/run.sh', executable: false, content: "v1\n")
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'pull_request', 'PR_BASE' => script_base, 'PR_HEAD' => flip_nonexec), 'full', 'PR 100755 -> 100644 mode flip')

      git('checkout', '--quiet', '--detach', origin)
      exec_readme = add('README.md', executable: true, content: "exec\n")
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'pull_request', 'PR_BASE' => origin, 'PR_HEAD' => exec_readme), 'full', 'PR 100755 README mode')

      [
        ['scripts symlink', 'scripts/link.sh', 'other.sh'],
        ['guest-image test symlink', 'guest-image/tests/link.sh', 'other.sh'],
        ['docs symlink', 'docs/link.md', 'other.md'],
      ].each do |label, link_path, target|
        git('checkout', '--quiet', '--detach', origin)
        sym_head = add_symlink(link_path, target)
        check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'pull_request', 'PR_BASE' => origin, 'PR_HEAD' => sym_head), 'full', "PR #{label}")
      end

      # PR mode/duplicate/content edge cases
      git('checkout', '--quiet', '--detach', origin)
      dup_plist = write_plist('0.1.13', '14', extra: '<key>CFBundleVersion</key><string>15</string>')
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'pull_request', 'PR_BASE' => origin, 'PR_HEAD' => dup_plist), 'full', 'PR duplicate plist key')

      git('checkout', '--quiet', '--detach', origin)
      exec_plist = write_plist('0.1.13', '14', executable: true)
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'pull_request', 'PR_BASE' => origin, 'PR_HEAD' => exec_plist), 'full', 'PR 100755 plist mode')

      git('checkout', '--quiet', '--detach', origin)
      exec_doc = add('docs/exec.md', executable: true, content: "hi\n")
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'pull_request', 'PR_BASE' => origin, 'PR_HEAD' => exec_doc), 'full', 'PR 100755 doc mode')

      git('checkout', '--quiet', '--detach', origin)
      bad_id = write_plist('0.1.13', '14', bundle_id: 'com.example.other')
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'pull_request', 'PR_BASE' => origin, 'PR_HEAD' => bad_id), 'full', 'plist bundle id change')

      git('checkout', '--quiet', '--detach', origin)
      write_plist('0.1.13', '14')
      mixed = add('app/Sources/CCHCore/Core.swift')
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'pull_request', 'PR_BASE' => origin, 'PR_HEAD' => mixed), 'full', 'plist mixed with swift')

      # Push provenance checks: code(base) -> docs(d1) -> version-bump(v1)
      git('checkout', '--quiet', '--detach', base)
      d1 = add('docs/release-note.md')
      v1 = write_plist('0.1.13', '14')

      File.write(api_state_file, JSON.generate(make_ci_state(base)))
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'push', 'PUSH_BEFORE' => base, 'PUSH_AFTER' => d1), 'docs', 'push docs with full anchor CI')
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'push', 'PUSH_BEFORE' => d1, 'PUSH_AFTER' => v1), 'version-bump', 'push stacked docs+version-bump with full anchor CI')
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'push', 'PUSH_BEFORE' => base, 'PUSH_AFTER' => v1), 'version-bump', 'push range with full anchor CI')
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'push', 'PUSH_BEFORE' => '0' * 40, 'PUSH_AFTER' => v1), 'full', 'push zero before')
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'push', 'PUSH_BEFORE' => ver_head, 'PUSH_AFTER' => v1), 'full', 'push non-ancestor')

      # Legacy pre-split anchor job name fails closed back to full
      File.write(api_state_file, JSON.generate(make_ci_state(base, shell_job: 'Privacy and shell checks', shell_step: 'Run shell tests')))
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'push', 'PUSH_BEFORE' => base, 'PUSH_AFTER' => d1), 'full', 'push with legacy anchor job name fails closed')

      # Push scripts & showcase provenance checks
      git('checkout', '--quiet', '--detach', base)
      s1 = add('scripts/tests/test-release.sh', executable: true, content: "s1\n")
      s2 = add_files(
        'README.md' => {content: "showcase zh\n"},
        'README.en.md' => {content: "showcase en\n"},
        'docs/screenshots/overview.png' => {content: "img\n"},
      )
      s3_doc = add('docs/note.md')
      File.write(api_state_file, JSON.generate(make_ci_state(base)))
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'push', 'PUSH_BEFORE' => base, 'PUSH_AFTER' => s1), 'scripts', 'push scripts with full anchor CI')
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'push', 'PUSH_BEFORE' => s1, 'PUSH_AFTER' => s2), 'scripts', 'push stacked scripts+showcase with full anchor CI')
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'push', 'PUSH_BEFORE' => s2, 'PUSH_AFTER' => s3_doc), 'scripts', 'push docs stacked on scripts still runs scripts scope')

      git('checkout', '--quiet', '--detach', s1)
      s_ver = write_plist('0.1.14', '15')
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'push', 'PUSH_BEFORE' => s1, 'PUSH_AFTER' => s_ver), 'full', 'push version-bump stacked on scripts stays full')

      git('checkout', '--quiet', '--detach', base)
      s_wf = add('.github/workflows/ci.yml')
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'push', 'PUSH_BEFORE' => base, 'PUSH_AFTER' => s_wf), 'full', 'push workflow yaml stays full')

      # Scripts-scoped CI on anchor (guestd-linux skipped) cannot authorize further fast-path pushes
      File.write(api_state_file, JSON.generate(make_ci_state(base, linux_test_conc: 'skipped', linux_lint_conc: 'skipped')))
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'push', 'PUSH_BEFORE' => base, 'PUSH_AFTER' => s1), 'full', 'push anchor with skipped guestd-linux CI fails closed')

      # Cross-commit delete + re-add mode flip across anchor..head fails closed
      git('checkout', '--quiet', '--detach', base)
      mode_anchor = add('scripts/mode-check.sh', executable: false, content: "v1\n")
      git('rm', '-q', 'scripts/mode-check.sh')
      git('commit', '-qm', 'delete script')
      del_commit = git('rev-parse', 'HEAD')
      readd_exec = add('scripts/mode-check.sh', executable: true, content: "v1\n")
      File.write(api_state_file, JSON.generate(make_ci_state(mode_anchor)))
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'push', 'PUSH_BEFORE' => del_commit, 'PUSH_AFTER' => readd_exec), 'full', 'push delete+readd mode flip fails closed')

      # Exceeding MAX_ANCESTOR_HOPS (10) fails closed back to full
      git('checkout', '--quiet', '--detach', base)
      cur_hop = base
      prev_hop = base
      11.times do |idx|
        prev_hop = cur_hop
        cur_hop = add("scripts/hop-#{idx}.sh", executable: true, content: "hop #{idx}\n")
      end
      File.write(api_state_file, JSON.generate(make_ci_state(base)))
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'push', 'PUSH_BEFORE' => prev_hop, 'PUSH_AFTER' => cur_hop), 'full', 'push exceeding MAX_ANCESTOR_HOPS fails closed')

      File.write(api_state_file, JSON.generate(make_ci_state(base, conclusion: 'failure')))
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'push', 'PUSH_BEFORE' => d1, 'PUSH_AFTER' => v1), 'full', 'push anchor CI failed')
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'push', 'PUSH_BEFORE' => base, 'PUSH_AFTER' => s1), 'full', 'push scripts anchor CI failed')

      File.write(api_state_file, JSON.generate(make_ci_state(base, status: 'in_progress', conclusion: nil)))
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'push', 'PUSH_BEFORE' => d1, 'PUSH_AFTER' => v1), 'full', 'push anchor CI incomplete')

      File.write(api_state_file, JSON.generate(make_ci_state(base, worktree_conc: 'skipped')))
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'push', 'PUSH_BEFORE' => d1, 'PUSH_AFTER' => v1), 'full', 'push anchor worktree audit step skipped')

      File.write(api_state_file, JSON.generate(make_ci_state(base, history_conc: 'skipped')))
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'push', 'PUSH_BEFORE' => d1, 'PUSH_AFTER' => v1), 'full', 'push anchor history audit step skipped')

      File.write(api_state_file, JSON.generate(make_ci_state(base, shell_conc: 'skipped')))
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'push', 'PUSH_BEFORE' => d1, 'PUSH_AFTER' => v1), 'full', 'push anchor shell step skipped')

      File.write(api_state_file, JSON.generate(make_ci_state(base, linux_test_conc: 'skipped')))
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'push', 'PUSH_BEFORE' => d1, 'PUSH_AFTER' => v1), 'full', 'push anchor Linux test step skipped')

      File.write(api_state_file, JSON.generate(make_ci_state(base, linux_lint_conc: 'skipped')))
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'push', 'PUSH_BEFORE' => d1, 'PUSH_AFTER' => v1), 'full', 'push anchor Linux Clippy step skipped')

      File.write(api_state_file, JSON.generate({'runs' => {base => 500}, 'jobs' => {}}))
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'push', 'PUSH_BEFORE' => d1, 'PUSH_AFTER' => v1), 'full', 'push anchor API 500')

      File.write(api_state_file, JSON.generate(make_ci_state(base)))
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'push', 'PUSH_BEFORE' => d1, 'PUSH_AFTER' => v1, 'GH_TOKEN' => ''), 'full', 'push missing GH_TOKEN')

      git('checkout', '--quiet', '--detach', base)
      swift_head = add('app/Sources/CCHCore/Core.swift')
      File.write(api_state_file, JSON.generate(make_ci_state(base)))
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'push', 'PUSH_BEFORE' => base, 'PUSH_AFTER' => swift_head), 'full', 'push swift stays full')

      git('checkout', '--quiet', '--detach', base)
      extra_key = write_plist('0.1.13', '14', extra: '<key>ExtraKey</key><string>1</string>')
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'push', 'PUSH_BEFORE' => base, 'PUSH_AFTER' => extra_key), 'full', 'push plist extra key')

      git('checkout', '--quiet', '--detach', base)
      bad_ver = write_plist('bad', '14')
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'push', 'PUSH_BEFORE' => base, 'PUSH_AFTER' => bad_ver), 'full', 'push plist invalid version')

      # Execute preflight history audit step directly against PR and push commit ranges.
      history_script = history_audit.fetch('run').gsub('scripts/privacy-audit.sh', File.join(root, 'scripts/privacy-audit.sh'))
      git('checkout', '--quiet', '--detach', base)
      clean_pr = add('docs/clean-note.md', content: "all clean\n")
      _, status = Open3.capture2e(base_env.merge('EVENT_NAME' => 'pull_request', 'PR_BASE' => base, 'PR_HEAD' => clean_pr), 'bash', '-e', '-c', history_script)
      require_check(status.success?, 'clean PR should pass preflight commit-range history audit')

      git('checkout', '--quiet', '--detach', base)
      add('docs/leaky.md', content: "API" + "_KEY=TransientWorkflowSecret99\n")
      cleaned_head = add('docs/leaky.md', content: "redacted\n")
      _, status = Open3.capture2e(base_env.merge('EVENT_NAME' => 'pull_request', 'PR_BASE' => base, 'PR_HEAD' => cleaned_head), 'bash', '-e', '-c', history_script)
      require_check(!status.success?, 'PR with secret in intermediate commit must fail preflight commit-range history audit')
      _, status = Open3.capture2e(base_env.merge('EVENT_NAME' => 'push', 'PUSH_BEFORE' => base, 'PUSH_AFTER' => cleaned_head), 'bash', '-e', '-c', history_script)
      require_check(!status.success?, 'push with secret in intermediate commit must fail preflight commit-range history audit')
    ensure
      Process.kill('TERM', api_io.pid) rescue nil
      api_io.close rescue nil
    end
  end
end
puts 'ci-workflows: required checks, PR/push path scopes, version-bump checks, caches and scheduled verification passed'
RUBY
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
cat >"$work/manifest.json" <<'JSON'
{
  "debian_image": {"relative_path": "disk"},
  "mirrors": {
    "debian_cloud": [{"base_url": "https://cloud.test/", "allowed_hosts": ["cloud.test", "cdn.test"]}],
    "debian_main": [{"base_url": "https://mirror.test/", "allowed_hosts": ["mirror.test"]},
                    {"base_url": "https://backup.test/", "allowed_hosts": ["backup.test"]}],
    "snapshot": {"base_url": "https://snapshot.test/archive", "timestamp": "20261204T000000Z",
                 "allowed_hosts": ["snapshot.test"]}
  },
  "deb_packages": [{"archive": "debian_main", "filename": "test.deb", "pool_path": "pool/test.deb"}],
  "claude_code": {"zst_url": "https://claude.test/compressed", "raw_url": "https://claude.test/raw",
                  "allowed_hosts": ["claude.test"]}
}
JSON
cat >"$work/curl" <<'SH'
#!/usr/bin/env bash
case "${@: -1}" in
  https://cloud.test/disk) printf '302\nhttps://cdn.test/disk' ;;
  https://cdn.test/disk|https://claude.test/raw) printf '200\n' ;;
  https://backup.test/pool/test.deb) printf '%s\n' "${CCH_BACKUP_CODE:-404}" ;;
  https://mirror.test/pool/test.deb|https://claude.test/compressed) printf '404\n' ;;
  https://snapshot.test/archive/debian/20261204T000000Z/pool/test.deb)
    printf '%s\n' "${CCH_SNAPSHOT_CODE:-200}" ;;
  *) exit 99 ;;
esac
SH
chmod +x "$work/curl"
probe=(python3 -I "$ROOT/scripts/check-runtime-sources.py" "$work/manifest.json")
PATH="$work:$PATH" CCH_BACKUP_CODE=200 "${probe[@]}" >"$work/warning"
grep -q 'WARNING test.deb: mirror.test HTTP 404' "$work/warning"
if PATH="$work:$PATH" "${probe[@]}" >"$work/snapshot-only"; then
  echo 'runtime source verifier accepted a package only available from snapshot' >&2
  exit 1
fi
grep -q 'ERROR test.deb: mirror.test HTTP 404; backup.test HTTP 404' "$work/snapshot-only"
if PATH="$work:$PATH" CCH_SNAPSHOT_CODE=404 "${probe[@]}" >"$work/error"; then
  echo 'runtime source verifier accepted an exhausted component' >&2
  exit 1
fi
grep -q 'ERROR test.deb: mirror.test HTTP 404; backup.test HTTP 404; snapshot.test HTTP 404' "$work/error"
echo 'runtime sources: one ordinary mirror suffices, snapshot alone fails'
