#!/usr/bin/env bash
#
# unity-cli-test-runner スキルの「EditMode 絞り込み実行」を 1 コマンドにまとめる。
# アセンブリ・含めるカテゴリ・除くカテゴリ・除く完全名を組み合わせ、Unity 側で 1 回の実行として絞り込む
# （wr.testrunner run_tests_filtered_editmode）。完全名の一覧をコマンド行に組み立てないので、数百件のアセンブリから
# 一部を除くときも呼び出しが短い。名前・カテゴリ・アセンブリはすべて完全一致で照合され、名前の先頭が同じ
# 別クラス・別メソッド・別カテゴリを巻き込まない。
#
# 実行前に test list で、指定した名前（アセンブリ・除く名前・カテゴリ）が実在するかを確かめ、1 つでも
# 見つからなければ実行しない。綴りを誤ったまま実行すると、除いたつもりのテストが黙って流れるため。
# 実行の流れ（残っている実行の取り消し・request-id 付きの起動・ポーリング）は _lib.sh の run_own_test_async にある。
#
# 使い方: run-tests-filtered-editmode.sh [--assembly <アセンブリ名>] [--exclude <カンマ区切りFullName>]
#           [--include-category <カンマ区切り>] [--exclude-category <カンマ区切り>]
#           [--timeout <秒(既定300)>] [--poll-budget <ポーリング予算秒(既定=timeout)>]
#   --assembly          基準のアセンブリ（完全一致、大文字小文字は区別しない）。省略時は EditMode の全アセンブリ
#   --exclude           除く完全名。クラスの完全名ならクラス全体、メソッドの完全名ならそのメソッド（引数付きの
#                       ケースは全ケース）、名前空間の完全名ならその配下を除く
#   --include-category  含めるカテゴリ（いずれかに当たれば含める。大文字小文字を区別する）
#   --exclude-category  除くカテゴリ（いずれかに当たれば除く。大文字小文字を区別する）
#   絞り込み条件（--timeout・--poll-budget 以外）を少なくとも 1 つ指定する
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

SCRIPT_NAME="run-tests-filtered-editmode.sh"
USAGE="${SCRIPT_NAME} [--assembly <名前>] [--exclude <カンマ区切りFullName>] [--include-category <カンマ区切り>] [--exclude-category <カンマ区切り>] [--timeout <秒>] [--poll-budget <秒>]"

parse_filtered_args "$SCRIPT_NAME" "$USAGE" "$@"
# EditMode はテストの実行時間がそのまま完了までの時間になるので、ポーリング予算の既定は timeout と同じにする
POLL_BUDGET_SECONDS="${SEL_POLL_BUDGET:-$SEL_TIMEOUT}"

exit_on_unknown_selection EditMode 30 "$SCRIPT_NAME"

# 指定された絞り込み条件だけをコマンドに渡す（空の引数を渡すと「指定あり」と区別がつかないため）
cmd_args=()
[ -n "$SEL_ASSEMBLY" ] && cmd_args+=(--assembly "$SEL_ASSEMBLY")
[ -n "$SEL_INCLUDE_CATEGORY" ] && cmd_args+=(--include-categories "$SEL_INCLUDE_CATEGORY")
[ -n "$SEL_EXCLUDE_CATEGORY" ] && cmd_args+=(--exclude-categories "$SEL_EXCLUDE_CATEGORY")
[ -n "$SEL_EXCLUDE" ] && cmd_args+=(--exclude-names "$SEL_EXCLUDE")

run_own_test_async "$SCRIPT_NAME" run_tests_filtered_editmode "$SEL_TIMEOUT" "$POLL_BUDGET_SECONDS" \
  "指定の組み合わせに当たるテストが 0 件でした（名前はすべて実在するが、含める条件と除く条件を合わせると何も残らない）。" "" \
  "${cmd_args[@]}"
