#!/bin/sh
# 用法：sh scripts/install-local.sh [--no-pull | --built <已打包的 .app>]
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
bundle_id=io.zzusec.airsnip

built=
case ${1:-} in
  --built)
    built=${2:-}
    [ -d "$built" ] || { echo "--built 需要一个已打包的 .app：$built" >&2; exit 1; }
    ;;
  --no-pull) ;;
  *)
    git -C "$root" pull --ff-only
    exec sh "$root/scripts/install-local.sh" --no-pull
    ;;
esac

if [ -z "$built" ]; then
  sh "$root/scripts/build-app.sh"
  built="$root/dist/iSnip.app"
fi

codesign --verify --deep --strict "$built" >/dev/null 2>&1 || {
  echo "安装中止：应用包代码签名校验失败：${built}" >&2
  exit 1
}

version=$(plutil -extract CFBundleShortVersionString raw "$built/Contents/Info.plist")
build=$(plutil -extract CFBundleVersion raw "$built/Contents/Info.plist")

target=/Applications/iSnip.app
legacy_target=/Applications/AirSnip.app
echo "安装位置：$target"

quit_running_app() {
  app_path=$1
  bin_name=$2
  escaped_path=$(printf '%s' "$app_path/Contents/MacOS/$bin_name" | sed 's/[.[\\*^$+?(){}|]/\\&/g')
  pattern="^${escaped_path}([[:space:]]|\$)"
  if pgrep -f "$pattern" >/dev/null 2>&1; then
    echo "正在退出正在运行的 ${bin_name}…"
    osascript -e "tell application id \"$bundle_id\" to quit" >/dev/null 2>&1 || true
    i=0
    while pgrep -f "$pattern" >/dev/null 2>&1; do
      i=$((i + 1))
      if [ "$i" -gt 10 ]; then
        pkill -f "$pattern" >/dev/null 2>&1 || true
        sleep 0.5
        break
      fi
      sleep 0.5
    done
  fi
}

quit_running_app "$legacy_target" "AirSnip"
quit_running_app "$target" "iSnip"

new_team=$(codesign -dv "$built" 2>&1 | awk -F= '/^TeamIdentifier=/{print $2}')
reset_tcc=0
old_team=""

# Retire legacy /Applications/AirSnip.app seamlessly if present
if [ -e "$legacy_target" ]; then
  old_ver=$(plutil -extract CFBundleShortVersionString raw "$legacy_target/Contents/Info.plist" 2>/dev/null || echo legacy)
  old_team=$(codesign -dv "$legacy_target" 2>&1 | awk -F= '/^TeamIdentifier=/{print $2}')
  if [ "$old_team" != "$new_team" ] || [ "$new_team" = "not set" ] || [ -z "$new_team" ]; then
    reset_tcc=1
  fi
  legacy_trash="$HOME/.Trash/AirSnip-$old_ver-$(date +%Y%m%d%H%M%S).app"
  mv "$legacy_target" "$legacy_trash"
  echo "旧版 AirSnip (${old_ver}) 已平滑退役并移到废纸篓：${legacy_trash}"
fi

staged_new="/Applications/.iSnip.app.new.$$"
rm -rf "$staged_new"
trap 'rm -rf "$staged_new"' EXIT HUP INT TERM
ditto "$built" "$staged_new"

if [ -e "$target" ]; then
  old=$(plutil -extract CFBundleShortVersionString raw "$target/Contents/Info.plist" 2>/dev/null || echo old)
  old_team=$(codesign -dv "$target" 2>&1 | awk -F= '/^TeamIdentifier=/{print $2}')
  if [ "$old_team" != "$new_team" ] || [ "$new_team" = "not set" ] || [ -z "$new_team" ]; then
    reset_tcc=1
  fi
  backup_old="/Applications/.iSnip.app.prev.$$"
  rm -rf "$backup_old"
  mv "$target" "$backup_old"
  if mv "$staged_new" "$target"; then
    trash="$HOME/.Trash/iSnip-${old}-$(date +%Y%m%d%H%M%S).app"
    mv "$backup_old" "$trash"
    echo "旧版 iSnip ${old} 已移到废纸篓：${trash}"
  else
    mv "$backup_old" "$target"
    echo "安装失败，已自动回滚旧版 ${target}" >&2
    exit 1
  fi
else
  mv "$staged_new" "$target"
fi
trap - EXIT HUP INT TERM
if [ "$reset_tcc" = 1 ]; then
  echo "检测到应用签名标识变更（${old_team:-none} -> ${new_team:-none}），正在清理失效的旧版录屏权限缓存…"
  /usr/bin/tccutil reset ScreenCapture "$bundle_id" >/dev/null 2>&1 || true
fi
echo "已安装 iSnip v${version}（build ${build}）到 ${target}"
if [ "$reset_tcc" = 1 ]; then
  open "$target" --args --request-screen-capture
else
  open "$target"
fi
