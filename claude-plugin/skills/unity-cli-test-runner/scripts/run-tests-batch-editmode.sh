#!/usr/bin/env bash
#
# unity-cli-test-runner スキルの「EditModeバッチテスト実行」（複数クラス横断の個別FullName集合）を1コマンドにまとめる。
# 残っているテスト実行の取り消し → wr.testrunner run_tests_batch_editmode を request-id 付きで起動（同じ id の再送では二重に
# 実行されない）→ requestId を照合しながらの wr.testrunner batch_test_status のポーリング →
# 結果に見つからない名前の案内、を順に実行する。流れは run-tests-batch-playmode.sh と同じで、
# 本体は _lib.sh の run_own_test_async にある。
#
# 使い方: run-tests-batch-editmode.sh <カンマ区切りFullName> [timeout(既定120)] [ポーリング予算秒数(既定=timeout)]
#
# 前提: `unity`（Pipelineサーバー経由で起動中エディタに接続するCLI。1.4.0 以降）と `jq` がPATH上にあること。
#
# 終了コード:
#   0  結果確定（PASS/FAILは問わない）。標準出力の JSON（batch_test_status のオブジェクト。status/duration/
#      summary{total,passed,failed,skipped,inconclusive}/results[]{fullName,status,duration,message,stackTrace}/requestId）を読み、
#      通常の結果報告に進んでよい。
#      指定した名前の一部が結果に見つからない・0 件だった場合も 0（標準エラーに見つからない名前を出す）
#   1  実行していない。次のどちらかで、標準エラーのメッセージで区別できる:
#        - 引数付きケースの FullName（括弧を含む名前。例: Ns.Class.Method(First,2)）が指定された。名前の中のカンマで
#          区切りが割れるため。引数部分を外したメソッドの FullName を重複を除いて渡し直す（そのメソッドの全ケースが実行される）
#        - 未保存の変更があるシーン、または開いている Prefab Mode がある。保存するか破棄するかをユーザーに決めてもらう
#   2  使い方の誤り（引数の不足、秒数が正の整数でない）、
#      ハング・タイムアウト（ポーリング予算超過、`unity cmd`呼び出し自体の失敗、起動が時間内に終わらなかった場合を含む。
#      起動が届いていて、テストが実行されている可能性もある）、前のテスト実行を止められなかった、Unity 側で受理されなかった、
#      結果を持たない終端状態（error / cancelled。実行のタイムアウト・別のテスト実行の割り込みを含む。理由は標準エラーに出る）、
#      またはモーダルダイアログ。スキルの「ハング・タイムアウト時の対応」に従う
#   3  版の組み合わせのずれ（コマンドまたは引数が見つからない、unity CLI が古い、UPM パッケージが旧版、Test Framework が無い・古い。
#      標準エラーに診断が出る。再試行せず版を揃えてもらう）、
#      別の実行の結果を読んでいる（requestId が違う・無い）、または応答が想定外の形

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_lib.sh
source "${SCRIPT_DIR}/_lib.sh"

if [ "$#" -lt 1 ]; then
  echo "使い方: run-tests-batch-editmode.sh <カンマ区切りFullName> [timeout(既定120)] [ポーリング予算秒数(既定=timeout)]" >&2
  exit 2
fi

SCRIPT_NAME="run-tests-batch-editmode.sh"
FULL_NAMES="$1"
exit_on_parameterized_case_names "$FULL_NAMES" "$SCRIPT_NAME"
CLI_TIMEOUT="${2:-120}"
# EditMode はテストの実行時間がそのまま完了までの時間になるので、ポーリング予算の既定は timeout と同じにする
POLL_BUDGET_SECONDS="${3:-$CLI_TIMEOUT}"

run_own_test_async "$SCRIPT_NAME" run_tests_batch_editmode "$CLI_TIMEOUT" "$POLL_BUDGET_SECONDS" \
  "指定した完全名のうち実行されたテストが 0 件でした。" "$FULL_NAMES" \
  --full-names "$FULL_NAMES"
