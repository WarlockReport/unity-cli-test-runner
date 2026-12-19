#!/usr/bin/env bash
#
# unity-cli-test-runner スキルの「4. 未保存シーンの確認」ステップを1コマンドにまとめる。
# `unity cmd scene list_open --json` で開いているシーンを取り、未保存の変更がある（dirty な）シーンが
# あるかどうかを終了コードで返す。dirty なシーンがあっても保存も破棄もしない。
#
# EditMode でも PlayMode でも、Test Framework はテストの前に dirty なシーンの保存確認ダイアログを出す
# （Save は保存、Don't Save はシーンを読み直すので破棄、Cancel はテストの取り消し）。そのため Mode に関わらず、
# テストを流す前に必ずこれで確かめ、dirty ならテストを流さない（実地検証済み、2026-12-19）。
#
# 保存しない理由: 開いたシーンを保存すると、実行時に計算された値（レイアウトの計算結果等）がシーンや
# 入れ子の prefab の上書き値として混ざることがある。また dirty なシーンはユーザーが編集中の作業である
# 可能性が高く、黙って保存してよいものではない。保存するか破棄するかはユーザーに確かめる。
#
# 使い方: check-dirty-scenes.sh   （引数なし。接続先は unity cmd の自動検出に任せる）
#
# 前提: `unity`（unity CLI 1.0.0 以降）と `jq` が PATH 上にあること。
#
# scene list_open の応答は 1 行に 1 シーンのオブジェクト {name, path, isLoaded, isDirty, isActive, rootCount}
# （実地検証済み、2026-12-19）。一度も保存していない Untitled のシーンは name も path も空になる。
#
# 終了コード:
#   0  開いているシーンに dirty なものは無い（標準出力は空）。テストを流してよい
#   1  dirty なシーンがある。標準出力に 1 行 1 シーンで path を出す（path が空の Untitled は「(Untitled)」）
#   2  エディタにつながらない・タイムアウト・モーダルダイアログ（ダイアログなら標準エラーに「ダイアログ」と出す）、
#      または前のコマンドがまだ終わっていないため scene list_open を始められなかった。標準出力は生の応答
#   3  版の組み合わせのずれ（コマンドが見つからない、unity CLI が古い）、または応答の形が想定外
#      （空・JSON でない・レコードが 0 件・isDirty が真偽値でないレコードがある）。標準出力は生の応答。
#      形が想定外のときに「dirty なし」とみなすと、未保存のシーンを見落としたままテストを流すことになるため、
#      判定できないものはすべてここで止める

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_lib.sh
source "${SCRIPT_DIR}/_lib.sh"

CLI_TIMEOUT=30
ONESHOT_RETRY_BUDGET_SECONDS=15

# ドメインリロード直後の一時的な切断は有限予算でリトライする（_lib.sh 参照）
raw="$(run_unity_cmd_resilient "$CLI_TIMEOUT" "$ONESHOT_RETRY_BUDGET_SECONDS" scene list_open --json)" && rc=0 || rc=$?
exit_on_version_mismatch "$rc" "$raw"

if [ "$rc" -ne 0 ]; then
  message="$(printf '%s' "$raw" | jq -r '.errors[0].message // empty' 2>/dev/null || true)"

  # unity CLI がモーダルダイアログ（終了コード 18）を報告した場合は、判別するまでもなくダイアログ
  if [ "$rc" -eq 4 ]; then
    echo "モーダルダイアログがエディタのメインスレッドを塞いでいるため、開いているシーンを確かめられませんでした（unity CLI がダイアログを報告しました）。" >&2
    echo "Unityエディタを確認し、開いているダイアログを閉じてもらってください。テストは流さないでください。${message:+（詳細: ${message}）}" >&2
    echo "$raw"
    exit 2
  fi

  # 前のコマンドが終わっていないため始められなかった失敗は、ダイアログとは断定せずに案内する
  if is_queued_behind_other_command "$raw"; then
    report_queued_behind_other_command "scene list_open"
    echo "$raw"
    exit 2
  fi

  # scene list_open はメインスレッドで動く。Unity 6000.3 ではダイアログ中にタイムアウトするだけなので、
  # タイムアウトで失敗したときに限り、メインスレッド不要の script recompile_status が応答するかで判別する
  dialog_rc=0
  is_blocked_by_dialog "$CLI_TIMEOUT" "$raw" || dialog_rc=$?
  if [ "$dialog_rc" -eq 2 ]; then
    report_queued_behind_other_command "script recompile_status（ダイアログかどうかの確認）"
    echo "$raw"
    exit 2
  fi
  if [ "$dialog_rc" -eq 0 ]; then
    echo "scene list_open は失敗しましたが、メインスレッド不要の script recompile_status は応答しました。モーダルダイアログがメインスレッドを塞いでいる可能性が高いです。" >&2
    echo "Unityエディタを確認し、開いているダイアログを閉じてもらってください。テストは流さないでください。${message:+（詳細: ${message}）}" >&2
    echo "$raw"
    exit 2
  fi

  echo "unity cmd scene list_open が失敗しました。エディタにつながらないか、応答がありません。テストは流さないでください。${message:+（詳細: ${message}）}" >&2
  report_unity_cmd_failure "$raw"
  echo "$raw"
  exit 2
fi

# 全レコードが object で、isDirty が真偽値であることを確かめる（1 件も無い場合も判定できないとみなす）
if ! printf '%s' "$raw" | jq -s -e 'length > 0 and all(.[]; type == "object" and (.isDirty | type) == "boolean")' >/dev/null 2>&1; then
  echo "unity cmd scene list_open の応答の形が想定と異なり、dirty なシーンの有無を判定できませんでした。テストは流さないでください。" >&2
  report_unity_cmd_failure "$raw"
  echo "$raw"
  exit 3
fi

dirty_scenes="$(printf '%s' "$raw" | jq -s -r '.[] | select(.isDirty) | (if (.path // "") == "" then "(Untitled)" else .path end)')"

if [ -z "$dirty_scenes" ]; then
  echo "開いているシーンに dirty なもの（未保存の変更）はありません。テストを流してよい。" >&2
  exit 0
fi

echo "未保存の変更がある（dirty な）シーンがあります。EditMode も PlayMode も、テストは流さず、保存も破棄もしないでください。" >&2
echo "  保存するか破棄するかをユーザーに確かめてください（一覧は標準出力）。" >&2
printf '%s\n' "$dirty_scenes"
exit 1
