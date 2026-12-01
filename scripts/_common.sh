#!/bin/bash
# 各スクリプトから source して使う共通処理。単体では実行しない。

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROJECT="$REPO_ROOT/AIUsageWidget.xcodeproj"
SCHEME="AIUsageWidget"
APP_NAME="AI使用量.app"
BUNDLE_ID="jp.shigeya.AIUsageWidget"
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

die() { echo "error: $*" >&2; exit 1; }

TEAM_XCCONFIG_PATH="$REPO_ROOT/Config/Team.xcconfig"

# Config/Team.xcconfig に書かれている DEVELOPMENT_TEAM（空なら何も出さない）
existing_team_id() {
  [[ -f "$TEAM_XCCONFIG_PATH" ]] || return 0
  sed -n 's/^[[:space:]]*DEVELOPMENT_TEAM[[:space:]]*=[[:space:]]*\([A-Z0-9]*\).*/\1/p' \
    "$TEAM_XCCONFIG_PATH" | head -1
}

# Team ID は環境ごとに異なる個人情報なのでリポジトリには書かない。
# 優先順: 環境変数 DEVELOPMENT_TEAM → 既存の Config/Team.xcconfig の値 →
# 手元の「Apple Development」証明書の OU（1枚だけのとき）。
# $(...) の中で呼ばれるので、失敗は exit ではなく return 1 で返す。
resolve_team_id() {
  if [[ -n "${DEVELOPMENT_TEAM:-}" ]]; then
    echo "$DEVELOPMENT_TEAM"
    return 0
  fi

  local existing
  existing=$(existing_team_id)
  if [[ -n "$existing" ]]; then
    echo "$existing"
    return 0
  fi

  local names
  names=$(security find-identity -v -p codesigning \
    | sed -n 's/.*"\(Apple Development: [^"]*\)".*/\1/p' | sort -u)

  if [[ -z "$names" ]]; then
    echo "error: Apple Development 証明書が見つかりません。Xcode でサインインしてください。" >&2
    return 1
  fi

  if [[ $(wc -l <<<"$names") -gt 1 ]]; then
    echo "error: 複数の証明書が見つかりました。DEVELOPMENT_TEAM=<Team ID> を指定してください" >&2
    echo "（一度指定すると Config/Team.xcconfig に残り、次回からは不要です）:" >&2
    echo "$names" >&2
    return 1
  fi

  local team
  team=$(security find-certificate -c "$names" -p \
    | openssl x509 -noout -subject \
    | sed -n 's/.*OU *= *\([A-Z0-9]*\).*/\1/p')

  if [[ -z "$team" ]]; then
    echo "error: 証明書から Team ID を取得できませんでした: $names" >&2
    return 1
  fi
  echo "$team"
}

# 決められないときは Config/Team.xcconfig に触らずに止める（空で上書きしない）。
# 呼び出し側が || や $(...) の中でも止まるよう、exit で抜ける。
write_team_xcconfig() {
  local team
  team=$(resolve_team_id) || exit 1
  [[ -n "$team" ]] || die "Team ID を決められませんでした。DEVELOPMENT_TEAM=<Team ID> を指定してください。"
  DEVELOPMENT_TEAM_RESOLVED="$team"
  mkdir -p "$REPO_ROOT/Config"
  cat > "$TEAM_XCCONFIG_PATH" <<EOF
// 自動生成。手元の証明書から Team ID を書いた。リポジトリには含めない。
DEVELOPMENT_TEAM = $team
EOF
}

# 配置用は Release（Debug の *.debug.dylib stub は Launch Services で欠けやすい）
CONFIGURATION="${CONFIGURATION:-Release}"

run_xcodebuild() {
  write_team_xcconfig
  local team="$DEVELOPMENT_TEAM_RESOLVED"
  xcodebuild "$@" \
    -project "$PROJECT" \
    -scheme "$SCHEME" \
    -configuration "$CONFIGURATION" \
    -destination 'platform=macOS' \
    -allowProvisioningUpdates \
    CODE_SIGN_STYLE=Automatic \
    CODE_SIGN_IDENTITY="Apple Development" \
    DEVELOPMENT_TEAM="$team"
}

built_app_path() {
  local dir
  # 失敗しても非0で抜けない。set -e 下の APP=$(built_app_path) が案内の前に止まらないようにする。
  dir=$(xcodebuild -project "$PROJECT" -scheme "$SCHEME" -configuration "$CONFIGURATION" -showBuildSettings 2>/dev/null \
    | sed -n 's/^[[:space:]]*TARGET_BUILD_DIR = //p' | head -1) || true
  if [[ -n "$dir" && -d "$dir/$APP_NAME" ]]; then
    echo "$dir/$APP_NAME"
  fi
}

copy_app_to_repo_build() {
  local src="$1"
  local dest="$REPO_ROOT/build/$APP_NAME"
  [[ -d "$src" ]] || die "コピー元がありません: $src"
  mkdir -p "$REPO_ROOT/build"
  rm -rf "$dest"
  ditto "$src" "$dest"
  echo "    $dest"
}
