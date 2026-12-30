#!/usr/bin/env bash
#
# unity-cli-test-runner スキルの「0. エディタ起動確認」ステップを1コマンドにまとめる。
# `unity cmd editor status --json` を実行し、起動中エディタが見つかり、状態が ready かどうかを
# 判定する。ensure-compile-clean.sh と同じ設計パターン（終了コードで状態を表現、jqでの解析）に揃える。
#
# 使い方: check-editor-ready.sh [プロジェクトパス(省略可)]
#
# 前提: `unity`（Pipelineサーバー経由で起動中エディタに接続するCLI）と `jq` がPATH上にあること。
#
# 第1引数は省略してよい（推奨: SKILL.mdのStep 0はリポジトリルートから引数なしで呼ぶ）。省略時は
# `unity cmd` 自身の自動検出に任せる。これはこのスキルの他スクリプト（ensure-compile-clean.sh等）が
# 既に依拠している機構であり、呼び出し元のカレントディレクトリ（リポジトリルート／Unityプロジェクトルート
# のどちらでも）に関わらず接続中のエディタを解決する。過去バージョンは `unity status --json` の
# 出力を自前でプロジェクトパス照合していたが、`$(pwd)` とUnityプロジェクトの実パスが一致しない
# 呼び出し（リポジトリルートからの引数なし呼び出し、まさにSKILL.mdの記載どおりの使い方）で
# 誤って「見つからない」と判定してしまう不具合があったため、`unity cmd editor status` の自動検出に
# 一本化した。第1引数を渡した場合のみ `--project-path` として明示的に転送する（後方互換・明示指定用）。
#
# 終了コード:
#   0  `unity cmd editor status` が成功し、状態(.status)が "ready"
#   1  `unity cmd editor status` は成功したが、状態が "ready" 以外（生の値を標準エラーに出す。標準出力は空。
#      未知の状態値を決め打ちで再試行せず報告する）。モーダルダイアログがメインスレッドを塞いでいる場合
#      （unity CLI の終了コード 18、または editor status がタイムアウトし script recompile_status は応答した場合）と、
#      前のコマンドが終わっていないため editor status（またはダイアログ判別の script recompile_status）を始められなかった場合も
#      この終了コード（標準エラーで区別する）
#   2  `unity cmd editor status` コマンド自体が失敗/タイムアウトした（起動中エディタが見つからない、
#      または未接続の場合を含む。Unity未起動または未接続。ドメインリロード中の一時的な切断は
#      リトライ予算15秒以内で自動リトライ済みのため、ここに到達した場合は本当に未起動/未接続の
#      可能性が高い。ただし editor status がダイアログ以外の理由で失敗した場合もここに来る。応答は標準エラーに出す）
#   3  応答は得られたが、想定した形状(.status)でパースできなかった（防御的フォールバック。
#      標準出力の生JSONを確認して手動判断する）。
#      また、unity cmd がコマンドまたは引数を見つけられなかった場合（プラグイン・UPMパッケージ・com.unity.pipeline の
#      版の組み合わせが揃っていない疑い。unity CLI が 1.4.0 より古い場合を含む。標準エラーに診断が出る。
#      再試行せず版を揃えてもらう）もこの終了コードになる

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_lib.sh
source "${SCRIPT_DIR}/_lib.sh"

PROJECT_PATH="${1:-}"
CLI_TIMEOUT=30
ONESHOT_RETRY_BUDGET_SECONDS=15

# 古い CLI は応答の形やコマンドが違い、後の失敗からは原因を辿りにくいので、最初の `unity cmd` より前に版を確かめる
exit_on_old_cli

# `unity cmd` は対象エディタに接続できない場合、非ゼロ終了する。出力（JSON）は得られるので、
# CLI呼び出し自体の失敗を出力の中身で判定するため、終了コード無視で出力を取得する。
# ドメインリロード中は一時的にPipelineサーバーが不通になる（_lib.sh参照）ため、
# その間だけは「未起動」と即断せず有限のリトライ予算内でリトライする。
# 標準エラーは従来どおり抑止する（失敗の理由は下で判別して伝える）。コマンドが見つからない
# （戻り値 3）ときは「未起動」と取り違えないよう、版の組み合わせのずれとして報告して終える。
if [ -n "$PROJECT_PATH" ]; then
  raw="$(run_unity_cmd_resilient "$CLI_TIMEOUT" "$ONESHOT_RETRY_BUDGET_SECONDS" editor status --project-path "$PROJECT_PATH" --json 2>/dev/null)" && rc=0 || rc=$?
else
  raw="$(run_unity_cmd_resilient "$CLI_TIMEOUT" "$ONESHOT_RETRY_BUDGET_SECONDS" editor status --json 2>/dev/null)" && rc=0 || rc=$?
fi
exit_on_version_mismatch "$rc" "$raw"

# unity CLI 1.0 は成功時に結果だけを出し、CLI 側の失敗（接続不能等）は {success:false, data:null, errors:[...]}
# のエンベロープで出す。失敗の理由はエンベロープの errors[0].message から取る。
if [ "$rc" -ne 0 ]; then
  message="$(printf '%s' "$raw" | jq -r '.errors[0].message // empty' 2>/dev/null || true)"

  # unity CLI がモーダルダイアログ（終了コード 18）を報告した場合は、判別するまでもなくダイアログ
  if [ "$rc" -eq 4 ]; then
    echo "エディタは起動していますが、モーダルダイアログがメインスレッドを塞いでいます（unity CLI がダイアログを報告しました）。" >&2
    echo "Unityエディタを確認し、開いているダイアログを閉じてもらってください（エディタの再起動は不要です）。${message:+（詳細: ${message}）}" >&2
    echo "$raw"
    exit 1
  fi

  # 前のコマンドが終わっていないため始められなかった失敗は、未起動でもダイアログでもない（ready 以外として報告する）
  if is_queued_behind_other_command "$raw"; then
    report_queued_behind_other_command "editor status"
    echo "$raw"
    exit 1
  fi

  # タイムアウトで失敗したときに限り、メインスレッド不要の script recompile_status が応答するかでダイアログを判別する
  dialog_rc=0
  is_blocked_by_dialog "$CLI_TIMEOUT" "$raw" || dialog_rc=$?
  if [ "$dialog_rc" -eq 2 ]; then
    # 判別の確認自体が前のコマンド待ちで始められなかった。エディタは起動しているので未起動（2）にはしない
    report_queued_behind_other_command "script recompile_status（ダイアログかどうかの確認）"
    echo "$raw"
    exit 1
  fi
  if [ "$dialog_rc" -eq 0 ]; then
    echo "エディタは起動していますが、メインスレッドが塞がっています（editor status は失敗する一方、メインスレッド不要の script recompile_status は正常応答しました）。" >&2
    echo "モーダルダイアログが開いたままになっている可能性が高いです。Unityエディタを確認し、開いているダイアログを閉じてもらってください（エディタの再起動は不要です）。${message:+（editor statusの詳細: ${message}）}" >&2
    echo "$raw"
    exit 1
  fi

  echo "unity cmd editor status が失敗しました。起動中エディタが見つからないか、未接続、または editor status 自体が失敗しています（下の応答を確認してください）。${message:+（詳細: ${message}）}" >&2
  report_unity_cmd_failure "$raw"
  echo "$raw"
  exit 2
fi

state="$(printf '%s' "$raw" | jq -r 'if type == "object" then (.status // empty) else empty end' 2>/dev/null || true)"

if [ -z "$state" ]; then
  echo "unity cmd editor status の応答形式が想定と異なり、状態を判定できませんでした。以下の生JSONを確認してください:" >&2
  echo "$raw"
  exit 3
fi

if [ "$state" != "ready" ]; then
  echo "起動中エディタは見つかりましたが、status が 'ready' ではありません（現在: ${state}）。" >&2
  exit 1
fi

echo "起動中エディタが見つかり、status は ready です。次のステップ（コンパイル状態の確定）へ進んでよい。" >&2
exit 0
