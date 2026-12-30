#!/usr/bin/env bash
#
# unity-cli-test-runner スキルの「EditModeテスト実行」（単一テスト／単一クラス／単一アセンブリ）を1コマンドにまとめる。
# 残っているテスト実行の取り消し → test run --mode EditMode --async-tests の起動 → 起動の応答にある id を照合しながらの
# test status のポーリング、を順に実行する。流れは run-playmode-test.sh と同じで、本体は _lib.sh の run_pipeline_test_async にある。
#
# 使い方: run-editmode-test.sh <filter> <filter-type> [timeout(既定120)] [ポーリング予算秒数(既定=timeout)]
# 環境変数 START_WATCH_SECONDS（既定30）: 起動が busy で応答を失ったとき、実行が始まるのを見る秒数
#
# 前提: `unity`（Pipelineサーバー経由で起動中エディタに接続するCLI。1.4.0 以降）と `jq` がPATH上にあること。
#
# 終了コード:
#   0  結果確定（PASS/FAILは問わない）。標準出力の JSON（test status のオブジェクト。status/id/duration/
#      summary{total,passed,failed,skipped,inconclusive,selected}/results[]{fullName,status,duration,message,stackTrace}）を読み、
#      通常の結果報告に進んでよい
#   1  実行していない（標準出力は空）。次のどちらかで、標準エラーのメッセージで区別できる:
#        - 指定した filter に一致するテストが無い。filter と filter-type を見直す
#        - 未保存の変更があるシーン、または開いている Prefab Mode がある。保存するか破棄するかをユーザーに決めてもらう
#   2  使い方の誤り（引数の不足、秒数が正の整数でない、filter-type などの値の誤り。実行していない）、
#      ハング・タイムアウト（ポーリング予算超過、`unity cmd`呼び出し自体の失敗、起動が時間内に終わらなかった場合を含む。
#      起動が届いていて、テストが実行されている可能性もある）、起動が Editor に届かなかった（実行していない）、
#      起動の応答を失い、テストが実行されたかどうかを確定できない、
#      前のテスト実行を止められなかった、結果を持たない終端状態（error / cancelled。理由は標準エラーに出る）、
#      またはモーダルダイアログ。スキルの「ハング・タイムアウト時の対応」に従う
#   3  版の組み合わせのずれ（コマンドまたは引数が見つからない、unity CLI が古い、com.unity.pipeline が古く起動の応答に id が無い、
#      Test Framework が無い・古い。標準エラーに診断が出る。再試行せず版を揃えてもらう）、
#      別の実行の結果を読んでいる（id が違う・無い）、または応答が想定外の形

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_lib.sh
source "${SCRIPT_DIR}/_lib.sh"

if [ "$#" -lt 2 ]; then
  echo "使い方: run-editmode-test.sh <filter> <filter-type> [timeout(既定120)] [ポーリング予算秒数(既定=timeout)]" >&2
  exit 2
fi

FILTER="$1"
FILTER_TYPE="$2"
CLI_TIMEOUT="${3:-120}"
# EditMode はテストの実行時間がそのまま完了までの時間になるので、ポーリング予算の既定は timeout と同じにする
POLL_BUDGET_SECONDS="${4:-$CLI_TIMEOUT}"

run_pipeline_test_async EditMode "$FILTER" "$FILTER_TYPE" "$CLI_TIMEOUT" "$POLL_BUDGET_SECONDS" run-editmode-test.sh
