#!/usr/bin/env bash
#
# unity-cli-test-runner スキルの「PlayMode 絞り込み実行」を 1 コマンドにまとめる。
# run-tests-filtered-editmode.sh の PlayMode 版。test list による名前の存在確認 → 残っているテスト実行の取り消し →
# wr.testrunner run_tests_filtered_playmode を request-id 付きで起動 → requestId を照合しながらの
# wr.testrunner batch_test_status のポーリング、を順に実行する。本体は _lib.sh の run_own_test_async にある。
#
# 使い方: run-tests-filtered-playmode.sh [--assembly <アセンブリ名>] [--exclude <カンマ区切りFullName>]
#           [--include-category <カンマ区切り>] [--exclude-category <カンマ区切り>]
#           [--timeout <秒(既定300)>] [--poll-budget <ポーリング予算秒(既定90)>]
#   各オプションの意味は run-tests-filtered-editmode.sh と同じ（省略時の基準は PlayMode の全アセンブリ）
#
# 前提: `unity`（Pipelineサーバー経由で起動中エディタに接続するCLI。1.4.0 以降）と `jq` がPATH上にあること。
#
# 終了コード:
#   0  結果確定（PASS/FAILは問わない）。標準出力の JSON（batch_test_status のオブジェクト。status/duration/
#      summary{total,passed,failed,skipped,inconclusive}/results[]{fullName,status,duration,message,stackTrace}/requestId）を読み、
#      通常の結果報告に進んでよい。
#      指定の組み合わせに当たるテストが 0 件だった場合も 0（標準エラーに 0 件であることを出す）
#   1  実行していない。絞り込み条件が無い、除く名前に引数付きケースの FullName（括弧を含む名前）がある、
#      指定した名前が test list に見つからない（標準エラーに見つからない名前を列挙する）、
#      または未保存の変更があるシーン・開いている Prefab Mode がある（保存するか破棄するかをユーザーに決めてもらう）
#   2  使い方の誤り（未知の引数・値の欠落・秒数が正の整数でない）、
#      ハング・タイムアウト（ポーリング予算超過、`unity cmd`呼び出し自体の失敗、起動が時間内に終わらなかった場合を含む。
#      起動が届いていて、テストが実行されている可能性もある）、前のテスト実行を止められなかった、Unity 側で受理されなかった、
#      結果を持たない終端状態（error / cancelled。実行のタイムアウト・別のテスト実行の割り込みを含む。理由は標準エラーに出る）、
#      またはモーダルダイアログ。スキルの「ハング・タイムアウト時の対応」に従う
#   3  版の組み合わせのずれ（コマンドまたは引数が見つからない、unity CLI が古い、UPM パッケージが旧版、Test Framework が無い・古い。
#      標準エラーに診断が出る。再試行せず版を揃えてもらう）、
#      別の実行の結果を読んでいる（requestId が違う・無い）、または test list・実行結果の応答が想定外の形

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_lib.sh
source "${SCRIPT_DIR}/_lib.sh"

SCRIPT_NAME="run-tests-filtered-playmode.sh"
USAGE="${SCRIPT_NAME} [--assembly <名前>] [--exclude <カンマ区切りFullName>] [--include-category <カンマ区切り>] [--exclude-category <カンマ区切り>] [--timeout <秒>] [--poll-budget <秒>]"

parse_filtered_args "$SCRIPT_NAME" "$USAGE" "$@"
POLL_BUDGET_SECONDS="${SEL_POLL_BUDGET:-90}"

exit_on_unknown_selection PlayMode 30 "$SCRIPT_NAME"

# 指定された絞り込み条件だけをコマンドに渡す（空の引数を渡すと「指定あり」と区別がつかないため）
cmd_args=()
[ -n "$SEL_ASSEMBLY" ] && cmd_args+=(--assembly "$SEL_ASSEMBLY")
[ -n "$SEL_INCLUDE_CATEGORY" ] && cmd_args+=(--include-categories "$SEL_INCLUDE_CATEGORY")
[ -n "$SEL_EXCLUDE_CATEGORY" ] && cmd_args+=(--exclude-categories "$SEL_EXCLUDE_CATEGORY")
[ -n "$SEL_EXCLUDE" ] && cmd_args+=(--exclude-names "$SEL_EXCLUDE")

run_own_test_async "$SCRIPT_NAME" run_tests_filtered_playmode "$SEL_TIMEOUT" "$POLL_BUDGET_SECONDS" \
  "指定の組み合わせに当たるテストが 0 件でした（名前はすべて実在するが、含める条件と除く条件を合わせると何も残らない）。" "" \
  "${cmd_args[@]}" --async-tests true
