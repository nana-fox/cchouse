#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
ruby -ryaml -ropen3 -rtmpdir -rfileutils -rjson - "$ROOT" <<'RUBY'
root = ARGV.fetch(0)
def require_check(condition, message)
  abort("RED CI: #{message}") unless condition
end
paths = %w[ci scheduled-verify].map { |file| File.join(root, '.github', 'workflows', "#{file}.yml") }
paths.each { |path| require_check(File.file?(path), "missing #{File.basename(path)}") }
daily, scheduled = paths.map { |path| YAML.safe_load(File.read(path), aliases: true) }
require_check(daily.fetch('on') == {'push' => {'branches' => ['main']}, 'pull_request' => nil},
              'required checks must run for all PRs and main pushes')
require_check(daily.fetch('permissions') == {'contents' => 'read', 'actions' => 'read'},
              'workflow must keep least-privilege read permissions for contents and actions')
require_check(daily.fetch('jobs').values.map { |job| job['name'] } == ['Privacy and shell checks', 'Rust, App and CLI'],
              'required check names changed')
require_check(daily.fetch('jobs').values.none? { |job| job.key?('if') }, 'required check gated at job level')
concurrency = daily.fetch('concurrency')
require_check(concurrency.fetch('group').include?('|| github.run_id') &&
              concurrency.fetch('cancel-in-progress').include?("github.event_name == 'pull_request'"),
              'a later push could cancel a main CI run')
require_check(daily.fetch('jobs').values.all? { |job| job['runs-on'] == 'macos-15' }, 'daily runner is not macos-15')
daily_steps = daily.fetch('jobs').values.flat_map { |job| job.fetch('steps') }
daily_commands = daily_steps.map { |step| step['run'] }.compact.join("\n")
require_check(daily_commands.include?('scripts/privacy-audit.sh') && daily_commands.include?('scripts/run-shell-tests.py') && daily_commands.include?('scripts/tests/test-*.sh'), 'missing fast scripts/privacy layer')
audit = daily_steps.find { |step| step['run'] == 'scripts/privacy-audit.sh' }
require_check(audit && !audit.key?('if'), 'docs or version bumps bypass worktree privacy audit')
scope = daily_steps.select { |step| step['id'] == 'scope' }
require_check(scope.length == 2 && scope.all? { |step| !step.key?('if') && step.fetch('run').include?('scripts/ci-scope.py') },
              'scope must run scripts/ci-scope.py on both PRs and main pushes')
validate_plist = daily_steps.find { |step| step['name'] == 'Validate Info.plist' }
require_check(validate_plist && validate_plist['if'] == "steps.scope.outputs.kind == 'version-bump'" &&
              validate_plist['run'] == '/usr/bin/plutil -lint app/Resources/Info.plist',
              'version-bump Info.plist lint check is missing')
full = daily_steps.find { |step| step['run'] == 'bash scripts/ci-native.sh test' }
require_check(full && full['if'] == "steps.scope.outputs.kind != 'docs' && steps.scope.outputs.kind != 'version-bump' && steps.scope.outputs.kind != 'swift'",
              'main pushes do not always reach full native tests')
swift = daily_steps.find { |step| step['if'] == "steps.scope.outputs.kind == 'swift'" }.fetch('run')
require_check(swift.include?('cargo build') && swift.include?('--exclude cch-guestd') &&
              swift.include?('--features tokio/process') &&
              swift.include?('with-case-sensitive-apfs.sh') && !swift.match?(/cargo (clippy|test)/),
              'Swift-only checks must build host Rust and run only Swift tests')
shell_tests = daily_steps.find { |step| step['name'] == 'Run shell tests' }
require_check(shell_tests.fetch('if') == "steps.scope.outputs.kind != 'docs' && steps.scope.outputs.kind != 'version-bump'", 'docs or version bumps needlessly run shell tests')
require_check(daily_steps.any? { |step| step['uses'].to_s.start_with?('Swatinem/rust-cache@') }, 'Rust cache is missing')
%w[app cli].each do |package|
  require_check(daily_steps.any? { |step| step['uses'].to_s.start_with?('actions/cache@') && step.dig('with', 'path') == "#{package}/.build" }, "#{package}/.build has no cache")
end
app_cache = daily_steps.find { |step| step.dig('with', 'path') == 'app/.build' }.fetch('with')
require_check(app_cache.fetch('restore-keys').include?('rust/Cargo.lock'),
              'App prefix restore could reuse a test bundle linked against different Rust inputs')
require_check(daily_commands.include?('scripts/ci-native.sh test'), 'locked native test entry point is missing')
require_check(daily_commands.include?('guest-image/tests/test-*.sh'), 'guest image fixtures are missing from push CI')
require_check(!daily_commands.include?('soak-disk.sh'), 'the real VM disk soak reached push CI')
require_check(!daily_commands.match?(/verify-release-base|build-dmg|build-app/), 'heavy release work reached the push workflow')
require_check(scheduled.fetch('on').keys.sort == %w[schedule workflow_dispatch], 'weekly/manual triggers are missing')
require_check(scheduled.fetch('jobs').fetch('latest-xcode')['runs-on'] == 'xcode-27', 'latest job is not on the Xcode runner')
scheduled_commands = scheduled.fetch('jobs').values.flat_map { |job| job.fetch('steps') }.map { |step| step['run'] }.compact.join("\n")
require_check(scheduled_commands.include?('scripts/select-latest-xcode.sh') && scheduled_commands.include?('scripts/ci-native.sh build'), 'latest Xcode compile job is missing')
require_check(scheduled_commands.include?('scripts/check-runtime-sources.py app/Resources/runtime-manifest.json'), 'runtime source verification is missing')

Dir.mktmpdir do |repo|
  Dir.chdir(repo) do
    def git(*args)
      output, status = Open3.capture2('git', *args)
      require_check(status.success?, "fixture git #{args.first} failed")
      output.strip
    end
    def add(path)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, "fixture\n")
      git('add', '--', path)
      git('commit', '-qm', 'change path')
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

    def make_ci_state(anchor_sha, status: 'completed', conclusion: 'success', shell_conc: 'success', native_conc: 'success', branch: 'main', event: 'push')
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
              {'name' => 'Privacy and shell checks', 'status' => 'completed', 'conclusion' => 'success',
               'steps' => [{'name' => 'Run shell tests', 'status' => 'completed', 'conclusion' => shell_conc}]},
              {'name' => 'Rust, App and CLI', 'status' => 'completed', 'conclusion' => 'success',
               'steps' => [{'name' => 'Build and test from the checked-in lockfiles', 'status' => 'completed', 'conclusion' => native_conc}]}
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

      def check_scope(repo, script, env, expected, label)
        output = File.join(repo, 'scope.txt')
        File.write(output, '')
        _, status = Open3.capture2(env.merge('GITHUB_OUTPUT' => output), 'bash', '-e', '-c', script)
        actual = File.read(output).strip
        require_check(status.success? && actual == "kind=#{expected}", "wrong scope for #{label}: got #{actual.inspect}, expected kind=#{expected}")
      end

      scope_script = scope.first.fetch('run')
      {
        "docs/中文\n名称.md" => 'docs', 'docs/screenshots/product.png' => 'docs',
        'docs/releases/README.md' => 'full', 'docs/ux/matrix.md' => 'full', 'README.en.md' => 'full',
        'app/Sources/CCHCore/Core.swift' => 'swift', 'cli/Tests/CLITests.swift' => 'swift',
        'app/Package.swift' => 'full', 'rust/other.rs' => 'full', 'unknown.txt' => 'full',
      }.each do |path, expected|
        git('checkout', '--quiet', '--detach', origin)
        head = add(path)
        check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'pull_request', 'PR_BASE' => base, 'PR_HEAD' => head), expected, "PR #{path.inspect}")
      end

      # PR mode/duplicate/content edge cases
      git('checkout', '--quiet', '--detach', origin)
      ver_head = write_plist('0.1.13', '14')
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'pull_request', 'PR_BASE' => origin, 'PR_HEAD' => ver_head), 'version-bump', 'PR version-bump')

      git('checkout', '--quiet', '--detach', origin)
      dup_plist = write_plist('0.1.13', '14', extra: '<key>CFBundleVersion</key><string>15</string>')
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'pull_request', 'PR_BASE' => origin, 'PR_HEAD' => dup_plist), 'full', 'PR duplicate plist key')

      git('checkout', '--quiet', '--detach', origin)
      exec_plist = write_plist('0.1.13', '14', executable: true)
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'pull_request', 'PR_BASE' => origin, 'PR_HEAD' => exec_plist), 'full', 'PR 100755 plist mode')

      git('checkout', '--quiet', '--detach', origin)
      exec_doc = begin
        FileUtils.mkdir_p('docs')
        File.write('docs/exec.md', "hi\n")
        File.chmod(0o755, 'docs/exec.md')
        git('add', '--', 'docs/exec.md')
        git('commit', '-qm', 'exec doc')
        git('rev-parse', 'HEAD')
      end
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

      File.write(api_state_file, JSON.generate(make_ci_state(base, conclusion: 'failure')))
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'push', 'PUSH_BEFORE' => d1, 'PUSH_AFTER' => v1), 'full', 'push anchor CI failed')

      File.write(api_state_file, JSON.generate(make_ci_state(base, status: 'in_progress', conclusion: nil)))
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'push', 'PUSH_BEFORE' => d1, 'PUSH_AFTER' => v1), 'full', 'push anchor CI incomplete')

      File.write(api_state_file, JSON.generate(make_ci_state(base, shell_conc: 'skipped')))
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'push', 'PUSH_BEFORE' => d1, 'PUSH_AFTER' => v1), 'full', 'push anchor shell step skipped')

      File.write(api_state_file, JSON.generate(make_ci_state(base, native_conc: 'skipped')))
      check_scope(repo, scope_script, base_env.merge('EVENT_NAME' => 'push', 'PUSH_BEFORE' => d1, 'PUSH_AFTER' => v1), 'full', 'push anchor native step skipped')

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
    "debian_main": [{"base_url": "https://mirror.test/", "allowed_hosts": ["mirror.test"]}],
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
  https://mirror.test/pool/test.deb|https://claude.test/compressed) printf '404\n' ;;
  https://snapshot.test/archive/debian/20261204T000000Z/pool/test.deb)
    printf '%s\n' "${CCH_SNAPSHOT_CODE:-200}" ;;
  *) exit 99 ;;
esac
SH
chmod +x "$work/curl"
probe=(python3 -I "$ROOT/scripts/check-runtime-sources.py" "$work/manifest.json")
PATH="$work:$PATH" "${probe[@]}" >"$work/warning"
grep -q 'WARNING test.deb: mirror.test HTTP 404' "$work/warning"
if PATH="$work:$PATH" CCH_SNAPSHOT_CODE=404 "${probe[@]}" >"$work/error"; then
  echo 'runtime source verifier accepted an exhausted component' >&2
  exit 1
fi
grep -q 'ERROR test.deb: mirror.test HTTP 404; snapshot.test HTTP 404' "$work/error"
echo 'runtime sources: snapshot fallback warns and exhausted component fails'
