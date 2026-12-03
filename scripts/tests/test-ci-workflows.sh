#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
ruby -ryaml - "$ROOT" <<'RUBY'
root = ARGV.fetch(0)
def require_check(condition, message)
  abort("RED CI: #{message}") unless condition
end
paths = %w[ci scheduled-verify].map { |file| File.join(root, '.github', 'workflows', "#{file}.yml") }
paths.each { |path| require_check(File.file?(path), "missing #{File.basename(path)}") }
daily, scheduled = paths.map { |path| YAML.safe_load(File.read(path)) }
require_check(daily.fetch('on').key?('push'), 'push is not gated')
require_check(daily.fetch('jobs').values.all? { |job| job['runs-on'] == 'macos-15' }, 'daily runner is not macos-15')
daily_steps = daily.fetch('jobs').values.flat_map { |job| job.fetch('steps') }
daily_commands = daily_steps.map { |step| step['run'] }.compact.join("\n")
require_check(daily_commands.include?('scripts/privacy-audit.sh') && daily_commands.include?('scripts/tests/test-*.sh'), 'missing fast scripts/privacy layer')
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
require_check(scheduled_commands.include?('scripts/verify-release-base.sh --test-app'), 'official base verification must exercise the App installer')
puts 'ci-workflows: macOS arm64 push checks, per-package caches, latest Xcode and weekly base verification passed'
RUBY
