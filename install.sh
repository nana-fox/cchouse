#!/bin/sh
# Install a GitHub Release without altering cchouse's data directory or shell profile.
set -eu

repo=nana-fox/cchouse
bundle_id=com.cchouse.app
team_id=${CCH_EXPECTED_TEAM_ID:-LTLULSL8A2}
die() { printf 'cchouse: %s\n' "$*" >&2; exit 1; }
note() { printf 'cchouse: %s\n' "$*" >&2; }

[ "$(uname -s)" = Darwin ] && [ "$(uname -m)" = arm64 ] || die '需要 Apple Silicon Mac，请在原生终端运行。'
macos=$(sw_vers -productVersion)
major=${macos%%.*}
case "$major" in ''|*[!0-9]*) die '无法识别 macOS 版本。' ;; esac
[ "$major" -ge 14 ] || die '需要 macOS 14 或更高版本。'
if [ "${CCH_ALLOW_ADHOC:-}" != 1 ]; then
  case "$team_id" in *[!A-Z0-9]*) die '预期的签名团队 ID 格式无效。' ;; esac
  [ "${#team_id}" -eq 10 ] || die '预期的签名团队 ID 格式无效。'
fi

umask 077
work=$(mktemp -d "${TMPDIR:-/tmp}/cchouse-install.XXXXXX")
mountpoint="$work/volume"
staging=
target=
mounted=no
cleanup() {
  status=$?
  trap - 0
  if [ -n "$staging" ]; then
    if [ -d "$staging/previous.app" ]; then
      if [ "$status" = 0 ]; then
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
  if [ "$mounted" = yes ] && ! hdiutil detach "$mountpoint" -force >/dev/null 2>&1; then
    note "未能卸载安装镜像，请在访达中推出 ${mountpoint}。"
    [ "$status" != 0 ] || status=1
  else
    rm -rf -- "$work"
  fi
  exit "$status"
}
trap cleanup 0
trap 'exit 130' INT
trap 'exit 143' TERM HUP

download() {
  curl --fail --silent --show-error --location --retry 2 \
    --proto '=https' --proto-redir '=https' --output "$2" "$1"
}

version=${CCHOUSE_VERSION:-latest}
if [ "$version" = latest ]; then
  download "https://api.github.com/repos/$repo/releases/latest" "$work/release.json" || die '无法查询 GitHub 最新正式版。'
  version=$(plutil -extract tag_name raw -o - "$work/release.json") || die 'GitHub 最新版本信息无效。'
fi
case "$version" in v*) ;; *) version="v$version" ;; esac
case "$version" in *[!A-Za-z0-9.-]*) die '发布版本格式无效。' ;; esac
printf '%s\n' "$version" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9][A-Za-z0-9.-]*)?$' || die '发布版本格式无效。'
release="https://github.com/$repo/releases/download/$version"
name="cchouse-$version-arm64.dmg"
download "$release/SHA256SUMS" "$work/SHA256SUMS" || die '无法下载 SHA256SUMS。'
expected=$(awk -v wanted="$name" '
  { name = $2; sub(/^\*/, "", name) }
  name == wanted {
    if (NF != 2 || length($1) != 64 || $1 !~ /^[[:xdigit:]]+$/) bad = 1
    hash = tolower($1); count++
  }
  END { if (bad || count != 1) exit 1; print hash }
' "$work/SHA256SUMS") || die 'SHA256SUMS 中缺少唯一有效的 DMG 校验值。'
download "$release/$name" "$work/$name" || die '无法下载安装镜像。'
digest=$(shasum -a 256 "$work/$name") || die '无法读取 DMG SHA-256。'
[ "${digest%% *}" = "$expected" ] || die 'DMG SHA-256 不匹配，已取消安装。'

mkdir "$mountpoint"
mounted=yes
hdiutil attach -nobrowse -readonly -noautoopen -mountpoint "$mountpoint" "$work/$name" >/dev/null 2>&1 || die '无法挂载安装镜像。'
source_app="$mountpoint/cchouse.app"
identifier() { plutil -extract CFBundleIdentifier raw -o - "$1/Contents/Info.plist"; }
verify_app() {
  codesign --verify --deep --strict "$1" || die 'App 签名校验失败。'
  [ "${CCH_ALLOW_ADHOC:-}" = 1 ] && return 0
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
if [ ! -d "$applications" ] || [ ! -w "$applications" ] ||
   { [ -d "$applications/cchouse.app" ] && [ ! -w "$applications/cchouse.app" ]; } ||
   ! staging=$(mktemp -d "$applications/.cchouse-install.XXXXXX" 2>/dev/null); then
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
if [ -d "$target" ]; then
  mv "$target" "$staging/previous.app" || die '无法备份现有 cchouse.app。'
fi
mv -n "$staging/cchouse.app" "$applications/" && [ ! -e "$staging/cchouse.app" ] || die '无法安装 cchouse.app。'
rm -rf -- "$staging"
staging=

bin="$HOME/.local/bin"
link="$bin/cch"
cli_path=cchouse.app/Contents/Resources/bin/cch
bundled="$applications/$cli_path"
# Use macOS's system Perl to walk directory descriptors without following symlinks.
if /usr/bin/perl - "$HOME" "$bundled" "$system_applications/$cli_path" "$HOME/Applications/$cli_path" <<'PERL'
use strict;
use warnings;
use Errno qw(EEXIST ENOENT);
use Fcntl qw(O_RDONLY O_DIRECTORY O_NOFOLLOW O_CREAT O_EXCL O_WRONLY LOCK_EX LOCK_NB);
use File::Temp qw(tempdir);

my ($home, $target, @managed) = @ARGV;
my $flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW;
my $root;
exit 3 unless $home =~ m{\A/} && sysopen($root, "/", $flags) && chdir($root);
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
enter($_, 0) for grep { length } split m{/}, $home;
enter(".local", 1);
my $bin = enter("bin", 1);
flock($bin, LOCK_EX | LOCK_NB) or exit 4;

# symlink(2) publishes a new name only if it is still unoccupied.
exit 0 if symlink($target, "cch");
exit 4 unless $! == EEXIST;
my $old = readlink("cch");
exit 2 unless defined $old;
exit 0 if $old eq $target;
exit 2 unless grep { $old eq $_ } @managed;

# Move the old entry to private storage, check what actually moved, then
# publish exclusively again. Neither publishing nor restoring replaces a name.
my $stage = tempdir(".cch-link.XXXXXX", DIR => ".");
my $previous = "$stage/previous";
sysopen(my $placeholder, $previous, O_WRONLY | O_CREAT | O_EXCL, 0600) or exit 4;
close($placeholder) or exit 4;
unless (rename("cch", $previous)) {
    unlink($previous);
    rmdir($stage);
    exit 4;
}
my $moved = readlink($previous);
if (defined $moved && $moved eq $old && symlink($target, "cch")) {
    unlink($previous);
    rmdir($stage);
    exit 0;
}
my $restored = defined $moved ? symlink($moved, "cch") : link($previous, "cch");
if ($restored) {
    unlink($previous);
    rmdir($stage);
} else {
    print STDERR "cchouse: 原入口已保留在 $home/.local/bin/$previous\n";
}
exit 2;
PERL
then
  :
else
  case "$?" in
    2) note "已保留现有 ${link}。若要使用这一版的 cch，请先检查现有入口再重试。" ;;
    3) note "已跳过 ${link}，请检查父目录链是否包含符号链接或非目录文件。" ;;
    *) note "未能安装 ${link}，可从 App 偏好设置安装命令行工具。" ;;
  esac
fi
case ":${PATH:-}:" in
  *":$bin:"*) ;;
  *) note '如需在终端运行 cch，请将 export PATH="$HOME/.local/bin:$PATH" 加到 shell 配置。' ;;
esac

hdiutil detach "$mountpoint" >/dev/null 2>&1 || die '无法卸载安装镜像。'
mounted=no
printf 'cchouse %s 已安装到 %s\n' "$version" "$target"
open "$target" || die '已安装，但无法自动打开 App。'
