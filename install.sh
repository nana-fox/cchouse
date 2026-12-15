#!/bin/sh
# Install an official cchouse release (mirror first, GitHub Releases fallback).
# Change the login-shell PATH only with terminal consent.
set -eu

repo=nana-fox/cchouse
bundle_id=com.cchouse.app
team_id=${CCH_EXPECTED_TEAM_ID:-LTLULSL8A2}
release_api=https://cchouse.app/api/release
download_base=https://cchouse.app/downloads/releases
die() { printf 'cchouse: %s\n' "$*" >&2; exit 1; }
note() { printf 'cchouse: %s\n' "$*" >&2; }

allow_adhoc=0
for arg in "$@"; do
  case "$arg" in
    --allow-adhoc) allow_adhoc=1 ;;
    *) die "不支持的参数：$arg" ;;
  esac
done

[ "$(uname -s)" = Darwin ] && [ "$(uname -m)" = arm64 ] || die '需要 Apple Silicon Mac，请在原生终端运行。'
macos=$(sw_vers -productVersion)
major=${macos%%.*}
case "$major" in ''|*[!0-9]*) die '无法识别 macOS 版本。' ;; esac
[ "$major" -ge 14 ] || die '需要 macOS 14 或更高版本。'
if [ "$allow_adhoc" = 1 ]; then
  note '警告：已启用 --allow-adhoc，正在跳过 DMG 公证与 Developer ID 团队签名校验（仅限本地测试）。'
else
  if [ -n "${CCH_ALLOW_ADHOC:-}" ]; then
    note '提示：已忽略环境变量 CCH_ALLOW_ADHOC（仅接受显式 --allow-adhoc 参数），将继续执行完整公证与签名校验。'
  fi
  case "$team_id" in *[!A-Z0-9]*) die '预期的签名团队 ID 格式无效。' ;; esac
  [ "${#team_id}" -eq 10 ] || die '预期的签名团队 ID 格式无效。'
fi

app_is_running() {
  if running=$(lsappinfo find "bundleID=$bundle_id" 2>/dev/null) && [ -n "$running" ]; then
    return 0
  fi
  default_root="$HOME/Library/Application Support/cchouse"
  for root in "${CCHOUSE_HOME:-$default_root}" "$default_root"; do
    socket="$root/run/control.sock"
    [ -S "$socket" ] || continue
    # Probe liveness without sending a command or turning a stale socket file into a permanent lock.
    if /usr/bin/perl -MIO::Socket::UNIX -MSocket=SOCK_STREAM -e '
      exit(IO::Socket::UNIX->new(Type => SOCK_STREAM, Peer => $ARGV[0], Timeout => 1) ? 0 : 1)
    ' "$socket" >/dev/null 2>&1; then return 0; fi
  done
  return 1
}
require_app_stopped() {
  if app_is_running; then die 'cchouse 正在运行，请先按 ⌘Q 退出后再安装。'; fi
}
require_app_stopped

umask 077
work=$(mktemp -d "${TMPDIR:-/tmp}/cchouse-install.XXXXXX")
mountpoint="$work/volume"
staging=
target=
mounted=no
installed=no
detach_warned=no
cleanup() {
  status=$?
  trap - 0
  if [ -n "$staging" ]; then
    if [ -d "$staging/previous.app" ]; then
      if app_is_running; then
        note "cchouse 正在运行，旧版本已保留在 $staging/previous.app。"
        staging=
      elif [ "$status" = 0 ]; then
        rm -rf -- "$staging/previous.app"
      elif [ ! -e "$target" ] && [ ! -L "$target" ] && mv "$staging/previous.app" "$target"; then
        :
      else
        note "旧版本已保留在 $staging/previous.app。"
        staging=
      fi
    fi
    [ -z "$staging" ] || rm -rf -- "$staging"
  fi
  # A failed attach can leave no mount. Only retain the work directory if it may still be mounted.
  if [ "$mounted" = yes ] && ! hdiutil detach "$mountpoint" -force >/dev/null 2>&1 &&
     ! { work_device=$(stat -f %d "$work") && mount_device=$(stat -f %d "$mountpoint") &&
         [ "$work_device" = "$mount_device" ]; } 2>/dev/null; then
    if [ "$detach_warned" != yes ]; then
      note "未能卸载安装镜像，请在访达中推出 ${mountpoint}。"
    fi
    if [ "$installed" != yes ]; then
      [ "$status" != 0 ] || status=1
    fi
  else
    rm -rf -- "$work"
  fi
  exit "$status"
}
trap cleanup 0
trap 'exit 130' INT
trap 'exit 143' TERM HUP

download() {
  curl --fail --silent --show-error --location --retry 2 --connect-timeout 15 \
    --speed-limit 1024 --speed-time 30 --max-time 600 \
    --proto '=https' --proto-redir '=https' --tlsv1.2 --output "$2" "$1"
}

download_probe() {
  curl --fail --silent --location --retry 1 --connect-timeout 10 --max-time 20 \
    --speed-limit 1024 --speed-time 15 \
    --max-filesize 65536 --proto '=https' --proto-redir '=https' --tlsv1.2 --output "$2" "$1"
}

is_valid_version() {
  case "$1" in
    ''|*[!A-Za-z0-9.-]*) return 1 ;;
  esac
  printf '%s\n' "$1" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9][A-Za-z0-9.-]*)?$'
}

extract_release_tag() {
  # Parse strictly as RFC 8259 JSON object via stock macOS Perl JSON::PP (rejects OpenStep plist,
  # trailing commas, comments, non-objects, and any tag outside the strict release pattern).
  /usr/bin/perl -MJSON::PP -e '
    use strict;
    use warnings;
    local $/;
    open(my $fh, "<:raw", $ARGV[0]) or exit 1;
    my $raw = <$fh>;
    close($fh) or exit 1;
    exit 1 unless defined $raw && length($raw) <= 65536;
    my $data = eval { JSON::PP->new->utf8(1)->max_depth(8)->decode($raw) };
    exit 1 if $@ || ref($data) ne "HASH";
    my $tag = $data->{tag};
    exit 1 unless defined $tag && !ref($tag);
    exit 1 unless $tag =~ /\Av[0-9]+\.[0-9]+\.[0-9]+(?:-[A-Za-z0-9][A-Za-z0-9.-]*)?\z/;
    print "$tag\n";
  ' "$1" 2>/dev/null
}

download_release_asset() {
  if download "$mirror_release/$1" "$2" 2>/dev/null; then
    return 0
  fi
  rm -f -- "$2"
  note "官方下载镜像不可用，正在回退到 GitHub Releases 下载 $1。"
  download "$github_release/$1" "$2"
}

sums="$work/SHA256SUMS"
release_meta="$work/release.json"
# Print "hash name" for the only DMG entry: the named one, or with no name any release DMG.
dmg_checksum() {
  awk -v wanted="$1" '
    { name = $2; sub(/^\*/, "", name) }
    (wanted == "" ? name ~ /^cchouse-v.*-arm64\.dmg$/ : name == wanted) {
      if (NF != 2 || length($1) != 64 || $1 !~ /^[[:xdigit:]]+$/) bad = 1
      if (name !~ /^cchouse-v[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9][A-Za-z0-9.-]*)?-arm64\.dmg$/) bad = 1
      entry = tolower($1) " " name; count++
    }
    END { if (bad || count != 1) exit 1; print entry }
  ' "$sums"
}
invalid_sums='SHA256SUMS 中缺少唯一有效的 DMG 校验值。'
entry=
version=${CCHOUSE_VERSION:-latest}
if [ "$version" = latest ]; then
  api_tag=
  if download_probe "$release_api" "$release_meta" 2>/dev/null &&
     api_tag=$(extract_release_tag "$release_meta"); then
    version=$api_tag
  else
    rm -f -- "$release_meta"
    # Fall back to GitHub's latest checksum list when the mirror metadata API is unavailable or invalid.
    # The unauthenticated releases API is rate-limited per IP. The latest checksum list names the version,
    # and its hash is used below so a release published in between cannot pair one version with another's DMG.
    download "https://github.com/$repo/releases/latest/download/SHA256SUMS" "$sums" ||
      die '无法下载最新正式版的 SHA256SUMS。'
    entry=$(dmg_checksum '') || die "$invalid_sums"
    version=${entry#* cchouse-}
    version=${version%-arm64.dmg}
  fi
fi
case "$version" in v*) ;; *) version="v$version" ;; esac
is_valid_version "$version" || die '发布版本格式无效。'
mirror_release="$download_base/$version"
github_release="https://github.com/$repo/releases/download/$version"
name="cchouse-$version-arm64.dmg"
if [ -z "$entry" ]; then
  download_release_asset SHA256SUMS "$sums" || die '无法下载 SHA256SUMS。'
  entry=$(dmg_checksum "$name") || die "$invalid_sums"
fi
[ "${entry#* }" = "$name" ] || die "$invalid_sums"
expected=${entry%% *}
download_release_asset "$name" "$work/$name" || die '无法下载安装镜像。'
digest=$(shasum -a 256 "$work/$name") || die '无法读取 DMG SHA-256。'
[ "${digest%% *}" = "$expected" ] || die 'DMG SHA-256 不匹配，已取消安装。'
verify_dmg_signature() {
  [ "$allow_adhoc" != 1 ] || return 0
  dmg_signature=$(codesign --display --verbose=4 "$1" 2>&1) || die '无法读取 DMG 签名团队 ID。'
  dmg_team=$(printf '%s\n' "$dmg_signature" | awk -F= '/^TeamIdentifier=/ {print $2}')
  [ "$dmg_team" = "$team_id" ] || die 'DMG 签名团队 ID 与预期不符。'
  dmg_requirement="anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$team_id\""
  codesign --verify -R="$dmg_requirement" "$1" >/dev/null 2>&1 ||
    die 'DMG 未通过预期团队的 Developer ID 签名校验。'
}
verify_dmg_notarization() {
  [ "$allow_adhoc" != 1 ] || return 0
  # Query xcode-select first. Running the xcrun shim on a stock Mac can prompt to install CLT.
  if xcode-select -p >/dev/null 2>&1 && xcrun --find stapler >/dev/null 2>&1; then
    xcrun stapler validate "$1" >/dev/null 2>&1 || die 'DMG 公证票据校验失败。'
  elif ! assessment=$(LC_ALL=C spctl --assess --type open --context context:primary-signature \
           --verbose=4 "$1" 2>&1) ||
       ! printf '%s\n' "$assessment" | grep -Fxq 'source=Notarized Developer ID'; then
    # A disabled Gatekeeper assessment is not notarization evidence.
    codesign --verify -R='anchor apple generic and notarized' "$1" >/dev/null 2>&1 ||
      die 'DMG 未通过公证校验。'
  fi
}
verify_dmg_signature "$work/$name"
verify_dmg_notarization "$work/$name"

mkdir "$mountpoint"
mounted=yes
hdiutil attach -nobrowse -readonly -noautoopen -mountpoint "$mountpoint" "$work/$name" >/dev/null 2>&1 || die '无法挂载安装镜像。'
source_app="$mountpoint/cchouse.app"
identifier() { plutil -extract CFBundleIdentifier raw -o - "$1/Contents/Info.plist"; }
verify_app() {
  codesign --verify --deep --strict "$1" || die 'App 签名校验失败。'
  [ "$allow_adhoc" = 1 ] && return 0
  signature=$(codesign --display --verbose=4 "$1" 2>&1) || die '无法读取 App 签名团队 ID。'
  actual_team=$(printf '%s\n' "$signature" | awk -F= '/^TeamIdentifier=/ {print $2}')
  [ "$actual_team" = "$team_id" ] || die 'App 签名团队 ID 与预期不符。'
  requirement="anchor apple generic and identifier \"$bundle_id\" and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$team_id\""
  codesign --verify -R="$requirement" "$1" || die 'App 未通过预期团队的 Developer ID 签名校验。'
}
[ -d "$source_app" ] && [ ! -L "$source_app" ] && [ "$(identifier "$source_app")" = "$bundle_id" ] || die '镜像内没有可识别的 cchouse.app。'
verify_app "$source_app"
[ -x "$source_app/Contents/Resources/bin/cch" ] || die 'App 缺少可执行的 cch。'

applications=/Applications
system_applications=$applications
system_has_app=no
if [ -e "$system_applications/cchouse.app" ] || [ -L "$system_applications/cchouse.app" ]; then
  system_has_app=yes
fi
if [ ! -d "$applications" ] || [ ! -w "$applications" ] ||
   { [ "$system_has_app" = yes ] && [ ! -w "$applications/cchouse.app" ]; } ||
   ! staging=$(mktemp -d "$applications/.cchouse-install.XXXXXX" 2>/dev/null); then
  if [ "$system_has_app" = yes ]; then
    die "现有 ${system_applications}/cchouse.app 不可写，已取消安装以避免在 ~/Applications 产生双份应用。请检查权限或使用有权限的账号重试。"
  fi
  applications="$HOME/Applications"
  mkdir -p "$applications" || die '无法创建 ~/Applications。'
  staging=$(mktemp -d "$applications/.cchouse-install.XXXXXX") || die '无法写入 ~/Applications。'
fi
target="$applications/cchouse.app"
if [ -e "$target" ] || [ -L "$target" ]; then
  [ -d "$target" ] && [ ! -L "$target" ] && [ "$(identifier "$target" 2>/dev/null)" = "$bundle_id" ] || die "已保留无法识别的文件 ${target}。"
fi
ditto "$source_app" "$staging/cchouse.app" || die '无法复制 cchouse.app。'
verify_app "$staging/cchouse.app"
require_app_stopped
if [ -d "$target" ]; then
  mv "$target" "$staging/previous.app" || die '无法备份现有 cchouse.app。'
  require_app_stopped
fi
mv -n "$staging/cchouse.app" "$applications/" && [ ! -e "$staging/cchouse.app" ] || die '无法安装 cchouse.app。'
installed=yes
require_app_stopped
rm -rf -- "$staging"
staging=

bin="$HOME/.local/bin"
cli_path=cchouse.app/Contents/Resources/bin/cch
bundled="$applications/$cli_path"
cli_installed=no
# Use macOS's system Perl to walk directory descriptors without following symlinks.
if /usr/bin/perl - "$HOME" "$bundled" "$system_applications/$cli_path" "$HOME/Applications/$cli_path" <<'PERL'
use strict;
use warnings;
use Cwd qw(realpath);
use Errno qw(EEXIST ENOENT);
use Fcntl qw(O_RDONLY O_DIRECTORY O_NOFOLLOW LOCK_EX LOCK_NB :mode);
use File::Temp qw(tempdir);

my ($home, $target, @managed) = @ARGV;
my $flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW;
exit 3 unless $home =~ m{\A/};
my $real_home = realpath($home);
exit 3 unless defined $real_home && $real_home =~ m{\A/};
my $root;
exit 3 unless sysopen($root, "/", $flags) && chdir($root);
sub enter {
    my ($part, $create) = @_;
    exit 3 if $part eq "." || $part eq "..";
    my $directory;
    if (!sysopen($directory, $part, $flags)) {
        exit 3 unless $create && $! == ENOENT;
        exit 3 unless mkdir($part, 0700) || $! == EEXIST;
        sysopen($directory, $part, $flags) or exit 3;
    }
    chdir($directory) or exit 3;
    return $directory;
}
my $home_dir = $root;
$home_dir = enter($_, 0) for grep { length } split m{/}, $real_home;
my @home_stat = stat($home_dir);
exit 3 unless @home_stat && S_ISDIR($home_stat[2]) && $home_stat[4] == $>;
enter(".local", 1);
my $bin = enter("bin", 1);
flock($bin, LOCK_EX | LOCK_NB) or exit 4;

my @changes;
for my $name ("cch", "cch-claude") {
    if (lstat($name)) {
        my $old = readlink($name);
        exit 2 unless defined $old;
        next if $old eq $target;
        exit 2 unless grep { $old eq $_ } @managed;
        push @changes, [$name, $old];
    } else {
        exit 4 unless $! == ENOENT;
        push @changes, [$name, undef];
    }
}
exit 0 unless @changes;

# Check what actually moved into private storage. Publishing and restoring
# are exclusive, so a concurrent writer's entry is never overwritten.
my $stage = tempdir(".cch-link.XXXXXX", DIR => ".");
my (@moved, @published);
my $status = 0;
for my $change (@changes) {
    my ($name, $old) = @$change;
    my $previous = "$stage/$name";
    if (defined $old) {
        unless (rename($name, $previous)) { $status = 4; last; }
        push @moved, $name;
        my $actual = readlink($previous);
        unless (defined $actual && $actual eq $old) { $status = 2; last; }
    }
    unless (symlink($target, $name)) { $status = $! == EEXIST ? 2 : 4; last; }
    my @identity = lstat($name);
    push @published, [$name, @identity[0, 1]] if @identity;
}
if ($status) {
    for my $entry (@published) {
        my ($name, $device, $inode) = @$entry;
        my @current = lstat($name);
        my $dest = readlink($name);
        unlink($name) if @current && $current[0] == $device && $current[1] == $inode
            && defined $dest && $dest eq $target;
    }
    for my $name (@moved) {
        my $previous = "$stage/$name";
        my $old = readlink($previous);
        if (defined $old ? symlink($old, $name) : link($previous, $name)) {
            unlink($previous);
        } else {
            print STDERR "cchouse: 原入口已保留在 $home/.local/bin/$previous\n";
        }
    }
} else {
    unlink(map { "$stage/$_" } @moved);
}
rmdir($stage);
exit $status;
PERL
then
  cli_installed=yes
else
  case "$?" in
    2) note "已保留现有入口。请检查 ${bin}/cch 和 ${bin}/cch-claude 后再重试。" ;;
    3) note "已跳过命令行工具安装，请检查 ${bin} 的父目录链是否包含符号链接或非目录文件。" ;;
    *) note "未能安装 cch 和 cch-claude，可从 App 偏好设置安装命令行工具。" ;;
  esac
fi
path_export='export PATH="$HOME/.local/bin:$PATH"'
add_login_path() {
  /usr/bin/perl - "$HOME" "$path_export" <<'PERL'
use strict;
use warnings;
use Cwd qw(realpath);
use Errno qw(ENOENT);
use Fcntl qw(O_RDONLY O_DIRECTORY O_NOFOLLOW O_NONBLOCK LOCK_EX :mode);
use File::Temp qw(tempfile);

my ($home, $line) = @ARGV;
my $dir_flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW;
die "home directory" unless $home =~ m{\A/};
my $real_home = realpath($home);
die "home directory" unless defined $real_home && $real_home =~ m{\A/};
my $dir;
sysopen($dir, "/", $dir_flags) && chdir($dir) or die "home directory";
for my $part (grep { length } split m{/}, $real_home) {
    die "home directory" if $part eq "." || $part eq "..";
    my $next;
    sysopen($next, $part, $dir_flags) && chdir($next) or die "home directory";
    $dir = $next;
}
my @home_stat = stat($dir);
die "home directory" unless @home_stat && S_ISDIR($home_stat[2]) && $home_stat[4] == $>;
flock($dir, LOCK_EX) or die "profile lock";

my $profile = ".zprofile";
my $content = "";
my @original;
if (sysopen(my $input, $profile, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)) {
    @original = stat($input);
    die "invalid profile" unless @original && S_ISREG($original[2]) && $original[4] == $>;
    while (1) {
        my $length = read($input, my $chunk, 8192);
        defined $length or die "profile read";
        last unless $length;
        $content .= $chunk;
    }
    close($input) or die "profile read";
} elsif ($! != ENOENT) {
    die "profile open";
}
exit 0 if $content =~ /^[ \t]*\Q$line\E(?:[ \t]+\#[^\n]*)?[ \t\r]*$/m;

my ($output, $stage) = tempfile(".cch-zprofile.XXXXXX", DIR => ".", UNLINK => 1);
my $separator = length($content) && $content !~ /\n\z/ ? "\n" : "";
print {$output} $content, $separator, "$line\n" or die "profile write";
close($output) or die "profile write";
if (@original) {
    chmod($original[2] & 0777, $stage) or die "profile permissions";
    my @current = lstat($profile);
    for my $field (0, 1, 2, 4, 5, 7, 9, 10) {
        die "profile changed" unless @current && $current[$field] == $original[$field];
    }
    rename($stage, $profile) or die "profile replace";
} else {
    link($stage, $profile) or die "profile create";
}
PERL
}

if hdiutil detach "$mountpoint" >/dev/null 2>&1 || hdiutil detach "$mountpoint" -force >/dev/null 2>&1; then
  mounted=no
else
  detach_warned=yes
  note "安装已完成，但未能自动卸载安装镜像，请在访达中手动推出 ${mountpoint}。"
fi
printf 'cchouse %s 已安装到 %s\n' "$version" "$target"
path_hint=no
if [ "$cli_installed" = yes ]; then
  case ":${PATH:-}:" in
    *":$bin:"*) ;;
    *)
      path_hint=yes
      if answer=$(
        {
          printf '%s ' '是否将 ~/.local/bin 加入 ~/.zprofile，以便直接运行 cch？[Y/n]' >&3 &&
            IFS= read -r reply <&3 && printf '%s' "$reply"
        } 2>/dev/null 3<>/dev/tty
      ); then
        case "$answer" in
          ''|y|Y)
            if add_login_path 2>/dev/null; then
              path_hint=no
              note '已确认 ~/.zprofile 中的 PATH 设置。请打开新的终端窗口运行 cch。'
            else
              note '无法安全更新 ~/.zprofile。'
            fi ;;
        esac
      fi ;;
  esac
fi
open_status=0
if ! app_is_running; then
  open "$target" || { open_status=1; note '已安装，但无法自动打开 App。'; }
fi
if [ "$path_hint" = yes ]; then
  note "请在终端执行 → $path_export"
fi
exit "$open_status"
