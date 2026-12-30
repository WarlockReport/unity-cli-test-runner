#!/usr/bin/env bash
#
# unity-cli-test-runner スキルの「4. 未保存シーンと Prefab Mode の確認」ステップを1コマンドにまとめる。
# 自前コマンド `unity cmd wr.testrunner unsaved_state --json` で、未保存の変更がある（dirty な）シーンと
# 開いている Prefab Mode を取り、どちらかがあるかどうかを終了コードで返す。あっても保存も破棄もせず、
# Prefab Mode も閉じない。
#
# EditMode でも PlayMode でも、Test Framework はテストの前に dirty なシーンの保存確認ダイアログを出す
# （Save は保存、Don't Save はシーンを読み直すので破棄、Cancel はテストの取り消し）。そのため Mode に関わらず、
# テストを流す前に必ずこれで確かめ、dirty ならテストを流さない（実地検証済み、2026-12-19）。
# Prefab Mode は、未変更でも開いているだけで保留する。Test Framework は実行のたびに Prefab Mode を閉じ、
# 実行後に prefab のファイルを元の内容に戻すため。
#
# 保存しない理由: 開いたシーンを保存すると、実行時に計算された値（レイアウトの計算結果等）がシーンや
# 入れ子の prefab の上書き値として混ざることがある。また dirty なシーンはユーザーが編集中の作業である
# 可能性が高く、黙って保存してよいものではない。保存するか破棄するかはユーザーに確かめる。
#
# 使い方: check-dirty-scenes.sh   （引数なし。接続先は unity cmd の自動検出に任せる）
#
# 前提: `unity`（unity CLI 1.4.0 以降）と `jq` が PATH 上にあること。対象プロジェクトに com.unity.pipeline 1.2.0 以降、
# UPM パッケージ v1.2.0 以降、com.unity.test-framework 1.4.0 以降が入っていること。
#
# unsaved_state の応答は 1 個のオブジェクト {scenes: [{path, name}], prefabStage: null | {path, dirty}}
# （実地検証済み、CLI 1.4.0 + Pipeline 1.2.0、2026-12-30）。scenes には dirty なシーンだけが入る。
# 一度も保存していない Untitled のシーンは name も path も空になる。
#
# 終了コード:
#   0  dirty なシーンも、開いている Prefab Mode も無い（標準出力は空）。テストを流してよい
#   1  dirty なシーンか、開いている Prefab Mode がある。標準出力に 1 行 1 件で、シーンは path
#      （path が空の Untitled は「(Untitled)」）、Prefab Mode は「<path>（Prefab Mode）」を出す
#   2  エディタにつながらない・タイムアウト・モーダルダイアログ（ダイアログなら標準エラーに「ダイアログ」と出す）、
#      または前のコマンドがまだ終わっていないため unsaved_state を始められなかった。標準出力は生の応答
#   3  版の組み合わせのずれ（コマンドが見つからない、unity CLI が古い、UPM パッケージが古い・未導入、
#      Test Framework が無い・古い）、または応答の形が想定外（空・JSON でない・scenes が path を持つ
#      オブジェクトの配列でない・prefabStage のキーが無い、または null でも {path, dirty} でもない）。
#      標準出力は生の応答。形が想定外のときに「未保存は無い」とみなすと、未保存の作業を見落としたまま
#      テストを流すことになるため、判定できないものはすべてここで止める

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_lib.sh
source "${SCRIPT_DIR}/_lib.sh"

CLI_TIMEOUT=30
ONESHOT_RETRY_BUDGET_SECONDS=15

# ドメインリロード直後の一時的な切断は有限予算でリトライする（_lib.sh 参照）
raw="$(run_unity_cmd_resilient "$CLI_TIMEOUT" "$ONESHOT_RETRY_BUDGET_SECONDS" wr.testrunner unsaved_state --json)" && rc=0 || rc=$?
exit_on_version_mismatch "$rc" "$raw"

if [ "$rc" -ne 0 ]; then
  message="$(printf '%s' "$raw" | jq -r '.errors[0].message // empty' 2>/dev/null || true)"

  # unity CLI がモーダルダイアログ（終了コード 18）を報告した場合は、判別するまでもなくダイアログ
  if [ "$rc" -eq 4 ]; then
    echo "モーダルダイアログがエディタのメインスレッドを塞いでいるため、未保存の変更と Prefab Mode を確かめられませんでした（unity CLI がダイアログを報告しました）。" >&2
    echo "Unityエディタを確認し、開いているダイアログを閉じてもらってください。テストは流さないでください。${message:+（詳細: ${message}）}" >&2
    echo "$raw"
    exit 2
  fi

  # 前のコマンドが終わっていないため始められなかった失敗は、ダイアログとは断定せずに案内する
  if is_queued_behind_other_command "$raw"; then
    report_queued_behind_other_command "wr.testrunner unsaved_state"
    echo "$raw"
    exit 2
  fi

  # unsaved_state はメインスレッドで動く。Unity 6000.3 ではダイアログ中にタイムアウトするだけなので、
  # タイムアウトで失敗したときに限り、メインスレッド不要の script recompile_status が応答するかで判別する
  dialog_rc=0
  is_blocked_by_dialog "$CLI_TIMEOUT" "$raw" || dialog_rc=$?
  if [ "$dialog_rc" -eq 2 ]; then
    report_queued_behind_other_command "script recompile_status（ダイアログかどうかの確認）"
    echo "$raw"
    exit 2
  fi
  if [ "$dialog_rc" -eq 0 ]; then
    echo "wr.testrunner unsaved_state は失敗しましたが、メインスレッド不要の script recompile_status は応答しました。モーダルダイアログがメインスレッドを塞いでいる可能性が高いです。" >&2
    echo "Unityエディタを確認し、開いているダイアログを閉じてもらってください。テストは流さないでください。${message:+（詳細: ${message}）}" >&2
    echo "$raw"
    exit 2
  fi

  echo "unity cmd wr.testrunner unsaved_state が失敗しました。エディタにつながらないか、応答がありません。テストは流さないでください。${message:+（詳細: ${message}）}" >&2
  report_unity_cmd_failure "$raw"
  echo "$raw"
  exit 2
fi

# 応答の形を確かめる。Prefab Mode が開いていないことは prefabStage の null で示されるので、キーが無い応答は判定できない
if ! payload="$(extract_result_payload "$raw")" || ! jq -e '
    type == "object"
    and (.scenes | type) == "array"
    and all(.scenes[]; type == "object" and (.path | type) == "string")
    and has("prefabStage")
    and (.prefabStage == null
      or (.prefabStage | type == "object" and (.path | type) == "string" and (.dirty | type) == "boolean"))
  ' <<<"$payload" >/dev/null 2>&1; then
  echo "unity cmd wr.testrunner unsaved_state の応答の形が想定と異なり、未保存の変更と Prefab Mode の有無を判定できませんでした。テストは流さないでください。" >&2
  report_unity_cmd_failure "$raw"
  echo "$raw"
  exit 3
fi

unsaved_items="$(jq -r '
  (.scenes[] | if .path == "" then "(Untitled)" else .path end),
  (.prefabStage // empty | "\(.path)（Prefab Mode）")
' <<<"$payload")"

if [ -z "$unsaved_items" ]; then
  echo "未保存の変更がある（dirty な）シーンも、開いている Prefab Mode もありません。テストを流してよい。" >&2
  exit 0
fi

echo "未保存の変更がある（dirty な）シーン、または開いている Prefab Mode があります。EditMode も PlayMode も、テストは流さず、保存も破棄もしないでください。" >&2
echo "  未保存の変更があれば保存するか破棄するかをユーザーに確かめ、Prefab Mode は閉じてもらってください（一覧は標準出力）。" >&2
printf '%s\n' "$unsaved_items"
exit 1
