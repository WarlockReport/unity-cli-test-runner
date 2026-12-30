#!/usr/bin/env bash
#
# unity-cli-test-runner スキルの「1. コンパイル状態の確定」ステップを1コマンドにまとめる。
# console clear → 起動前の状態（editor status のドメインリロード回数 codeLoadCount と、script recompile_status の id）を控える →
# script recompile → 今回のコンパイルの結果が出るまで待つ → その結果でエラーの有無を判定（エラーなら console get で詳細取得）
# を順に実行し、コンパイルが確定していて（Unity側が変更を反映しきっていて）、かつエラーが無いかを確認する。
# コンパイルエラーの判定は script recompile_status の failed/compilationFailed を一次情報とし、
# console get は詳細取得専用にしている。
#
# 使い方: ensure-compile-clean.sh [ポーリング予算秒数(既定60)]
#
# 注意: 引数のポーリング予算秒数は、基準値を取る前の待ち（ステップ2。エディタ側のコンパイル・リロードが
# すでに走っている場合だけ）と、完了待ち（ステップ4）の両方に個別に適用される。さらに完了待ちは
# 予算超過時に1回だけ自動リカバリ（下記参照）を試みるため、全体の所要時間は最大で「引数の3倍強」に
# なりうる（既定なら最大180秒＋自動リカバリの直接確認分。直接確認はONESHOT_RETRY_BUDGET_SECONDS＝15秒を
# 上限に一時的失敗のみリトライする）。
# アセンブリが変わらずリロードの起きないコンパイルでは、完了と分かるまで 30 秒あまりかかる（下記「完了判定」）。
# 予算は 30 秒より長くすること。
#
# 前提: `unity`（unity CLI 1.4.0 以降）と `jq` が PATH 上にあること。対象プロジェクトに com.unity.pipeline 1.2.0 以降が
# 入っていること。
#
# 終了コード:
#   0  コンパイル確定・エラー無し。テスト対象の解決へ進んでよい
#   1  コンパイルエラーを検出した、またはパッケージの登録に失敗した（詳細は標準出力。console get の応答に内容が
#      無いときは、続けて script recompile_status の応答を出す）。テスト対象の解決へ進まず報告する
#   2  コンパイル・ドメインリロードが予算内に完了しない（今回のコンパイルの結果が出ない、またはエディタが
#      落ち着かない）、またはunity cmd呼び出し自体が（一時的失敗＝Pipeline切断やサーバーbusyのリトライ予算を
#      使い切ってもなお）失敗/タイムアウトした（下記の自動リカバリを試みても解消しなかった
#      場合を含む）。前のコマンドが終わっていないため内部の呼び出しを始められなかった場合（標準エラーに
#      「前のコマンドがまだ終わっていない」と出る。そのコマンドがダイアログで止まっている可能性もある）もこの終了コード。
#      Play Mode の中でコンパイルを断られた場合（標準エラーに「Play Mode を終えてから」と出る。ハングではない。
#      Play Mode は勝手に終わらせず、ユーザーに終えてもらう）もこの終了コード。
#      Play Mode の中で断られたか、結果が出ないまま予算が切れたときに、テスト実行が残っていれば、標準エラーに
#      「残っているのはテスト実行です」と出る（このスクリプトからは取り消さない。前のテストが時間切れになった後に起きる）。
#      それ以外は、盲目的に再試行せず、スキルの「ハング・タイムアウト時の対応」に従う
#   3  script recompile_status から failed / compilationFailed を取り出せず、エラー有無を確実に
#      判定できなかった。標準出力の生JSONを確認して手動判断する
#      （console get の応答が想定外でも判定自体は script recompile_status で済んでいるため、
#      その場合は exit 3 ではなく exit 1 になる）。
#      また、unity cmd がコマンドまたは引数を見つけられなかった場合、unity CLI が古く応答の形が違う場合（CLI の版そのものは
#      check-editor-ready.sh が確かめる）、Test Framework が無い・古いと答えた場合、editor status に codeLoadCount が無い場合
#      （プラグイン・UPMパッケージ・com.unity.pipeline・unity CLI の版の組み合わせが揃っていない疑い。
#      標準エラーに診断が出る。再試行せず版を揃えてもらう）もこの終了コードになる
#   4  unity CLI がモーダルダイアログ（終了コード 18）を報告した、または内部のunity cmd呼び出し（console clear/script recompile/editor statusのいずれか）
#      がタイムアウトしたが、メインスレッド不要のscript recompile_statusは正常応答した（タイムアウト以外の失敗はダイアログと判定しない）
#      （モーダルダイアログによるメインスレッドブロックの可能性が高い。真のハングではない）。
#      .unity/.prefabファイルをUnity上で開いた状態のまま外部から変更すると、外部変更確認
#      （Reload/Ignore等）のダイアログが表示されこの状態になる。ユーザーにダイアログを閉じて
#      もらうよう依頼する（エディタの再起動は不要）
#
# 注意（実測済み、2026-08-21）:
# - `unity cmd` は `--json` を付けない場合、TSV形式（`Command\tSuccess\tResult\tParameters`）で
#   応答を返す。jqでパースする呼び出しには必ず `--json` を付けること（付け忘れると空文字列に
#   フォールバックし続け、ポーリングが常にタイムアウトする）
# - unity CLI 1.0 の `--json` は結果だけを出す（エンベロープは無い。実地検証済み、2026-11-13）。
#   script recompile は {status, operation: {id, ...}}（operation は status が compiling / resolving のときだけ）、
#   script recompile_status は {status, id, failed, errors, compilationFailed, generation, updatedUtc}
#   （フィールドの取り出しは read_result_field。実地検証済み、CLI 1.4.0 + Pipeline 1.2.0、2026-12-30）、
#   editor status は {status, compiling, domainReloadInProgress, playMode, codeLoadCount, ...}、
#   console get は {entries, cursor, session, returned, dropped, reset, counts{...}, groundTruth{...}}
# - script recompile / script recompile_status に含まれる compilationFailed は、Unityの
#   ネイティブなコンパイル失敗フラグのサンプルが2秒以内のときだけ有効（古ければfalseに倒れる）。
#   サンプリングはメインスレッドで動くため、ダイアログブロック中・ドメインリロード中は止まる
# - com.unity.pipeline 0.6.0-exp.1 以降は、ドメインリロード中の一時的なダウンをサーバーがHTTP 503の
#   busy応答（retryable=true / busyReason=settling|blocked_by_dialog）で返すこともある。
#   _lib.sh の is_transient_failure が切断と busy をまとめて一時的失敗として扱う
#
# 完了判定（実地検証済み、2026-12-30。Unity 6000.3.25f1 + com.unity.pipeline 1.2.0 + unity CLI 1.4.0。
# 「ソースで確認」は com.unity.pipeline 1.2.0 のソースによる）:
# - script recompile は完了を待たずに compiling を返す（変更が無ければ up_to_date。Packages/ に新しいパッケージが
#   置かれていれば、先に登録する resolving。ソースで確認）。返す前に新しい id を付けて status を triggered に書き直すので、
#   その後に見える結果は、今回か、それより新しいコンパイルのものになる
# - script recompile_status の status は triggered → compiling → reloading → completed と進み、変更が無ければ up_to_date になる。
#   reloading は、ドメインリロードが済むか、リロードの起きないまま 30 秒過ぎると completed と読める（ソースで確認）。
#   コンパイルエラーのときはリロードが起きず、すぐに status:"completed"・failed:true になる
# - 結果として読むのは、editor status が落ち着いていて（compiling/domainReloadInProgress が両方false）、かつ status が
#   completed / failed / up_to_date のときに限る。コンパイルの完了からリロードまでの間は reloading が見え、
#   ステータスファイルの書き込みの途中を読むと idle にもなる（ソースで確認）。
#   これらも failed:false なので、読むと「エラー無し」と取り違える
# - そのうえで、今回の結果かどうかを id で確かめる。failed:true か、id が script recompile の応答の id と同じか、
#   起動前の id と違えば今回の結果とする。リロードが起きない場合もこれで分かる。--id は付けない。付けると、
#   別のコンパイルに置き換えられたときに superseded だけが返り、その結果を読めないため
# - compilationFailed（Unity のネイティブなフラグ）は、エラーを直したコンパイルが終わってもリロードで消えるまで true の
#   まま返る（ソースで確認）。完了待ちの条件には使わず、結果が出た後の判定にだけ使う
# - Auto Refresh などでエディタ側のコンパイル・リロードがすでに走っているときに起動前の状態を控えると、
#   その進行中のリロードで回数が増えただけで「今回のリロードが終わった」と取り違える。起動前の状態は
#   compiling/domainReloadInProgress が両方falseのときに控える。script recompile が up_to_date でも、
#   エディタ側で別のコンパイルが進んでいれば、その結果が出るまで待つ
#
# 自動リカバリ（実測済み、2026-08-22）:
# - 実運用で、完了待ちが予算超過して exit 2 になった直後にコントローラーが
#   `unity cmd editor status` を直接叩くと実はreadyだった（＝一時切断が予算を使い切った後に
#   ちょうど解消していた）というケースが6回中2回観測された。これはドメインリロードの想定
#   継続時間（1〜2秒）を超える、より長い一時切断が起きうることを示している
# - このケースをコントローラーへの報告・再ディスパッチという往復に頼らずスクリプト内で
#   自己解決させるため、完了待ちは予算超過時に (a) editor status を直接確認し（この確認自体が
#   一時的失敗に当たって誤判定しないよう、他の単発コマンドと同じ run_unity_cmd_resilient で
#   一時的失敗のみ最大15秒リトライする）、(b) readyが裏取りできた場合に限り、同じ完了待ちを
#   新しい予算で1回だけやり直す。裏取りできない場合（本当にまだreadyでない場合）は即座に
#   exit 2 とし、盲目的に待ち時間を延ばすことはしない

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_lib.sh
source "${SCRIPT_DIR}/_lib.sh"

POLL_BUDGET_SECONDS="${1:-60}"
POLL_INTERVAL_SECONDS=1
CLI_TIMEOUT=30
ONESHOT_RETRY_BUDGET_SECONDS=15

# 起動前の状態（ステップ2で控える）。
#   BASELINE_CODE_LOAD_COUNT  … ドメインリロード回数
#   BASELINE_RECOMPILE_ID     … script recompile_status の id。まだ一度もコンパイルしていなければ空
#   BASELINE_RECOMPILE_KNOWN  … script recompile_status を読めたら 1。読めずに空なのを「前の結果は無い」と取り違えると、
#                               後で見えた前の結果を今回の結果と読んでしまうので、区別する
BASELINE_CODE_LOAD_COUNT=""
BASELINE_RECOMPILE_ID=""
BASELINE_RECOMPILE_KNOWN=0

# script recompile の応答（ステップ3で控える）。id は status が compiling / resolving のときだけ入る。
RECOMPILE_RESPONSE_STATUS=""
RECOMPILE_RESPONSE_ID=""

# 完了待ちが今回の結果と認めた script recompile_status の応答（ステップ5の判定に使う）。
RECOMPILE_RESULT_RAW=""

# 完了待ちが最後に読んだ script recompile_status から status を取り出せなければ、その応答（それ以外は空）。
UNREADABLE_STATUS_RAW=""

# editor status を直接確認する。予算超過後の自動リカバリを試みてよいかどうかの
# 裏取りにのみ使う。この確認自体がたまたま一時的失敗のタイミングに重なって「未回復」と
# 誤判定しないよう、run_unity_cmd_resilient で一時的失敗のみ有限予算（15秒）リトライする
# （盲目的な待機延長ではなく、他の単発コマンドと同じ既存の確認済みイディオム）。
EDITOR_READY_RAW=""
is_editor_ready_now() {
  local raw rc
  raw="$(run_unity_cmd_resilient "$CLI_TIMEOUT" "$ONESHOT_RETRY_BUDGET_SECONDS" editor status --json)" && rc=0 || rc=$?
  # 呼び出し元がダイアログかどうかを失敗の理由で判別できるよう、応答を残す
  EDITOR_READY_RAW="$raw"
  exit_on_version_mismatch "$rc" "$raw"
  if [ "$rc" -ne 0 ]; then
    return 1
  fi
  local compiling domain_reload
  compiling="$(echo "$raw" | jq -r '.compiling' 2>/dev/null || true)"
  domain_reload="$(echo "$raw" | jq -r '.domainReloadInProgress' 2>/dev/null || true)"
  [ "$compiling" = "false" ] && [ "$domain_reload" = "false" ]
}

# editor status の応答から codeLoadCount を読む。整数なら標準出力に出して 0、そうでなければ 1。
read_code_load_count() {
  local raw="$1" count
  count="$(echo "$raw" | jq -r '.codeLoadCount | if type == "number" and . == floor then tostring else empty end' 2>/dev/null || true)"
  [ -n "$count" ] || return 1
  echo "$count"
}

# codeLoadCount が無い（0.10 未満の Pipeline）ときの診断を出して exit 3 する（戻らない）。
exit_on_missing_code_load_count() {
  local raw="$1"
  echo "editor status の応答に codeLoadCount（ドメインリロードの回数）がありませんでした。com.unity.pipeline が古い可能性が高く（1.2.0 以降が必要です）、プラグイン・UPMパッケージ（com.warlockreport.unity-cli-test-runner）・com.unity.pipeline の版の組み合わせが揃っていません。" >&2
  echo "  リトライでは解消しません。README の「版番号と対応する com.unity.pipeline」の表で、3つの版を揃えてもらってください。" >&2
  echo "$raw"
  exit 3
}

# editor status を1回読み、結果をグローバル変数へ入れる。
#   ES_RAW / ES_COMPILING / ES_DOMAIN_RELOAD / ES_COUNT
# 戻り値: 0=読めた / 1=一時的失敗（ドメインリロード中の切断・busy。呼び出し元は待ち続けてよい） /
#         2=非一時的な理由で失敗した / 3=ダイアログブロックの可能性が高い
# コマンドまたは引数が見つからない応答、codeLoadCount の無い応答は版のずれとして exit 3 する（戻らない）。
read_editor_status_once() {
  ES_RAW=""; ES_COMPILING=""; ES_DOMAIN_RELOAD=""; ES_COUNT=""
  if run_unity_cmd_capture editor status --json --timeout "$CLI_TIMEOUT"; then
    ES_RAW="$UNITY_CMD_OUT"
    if is_legacy_cli_envelope "$ES_RAW"; then
      exit_on_version_mismatch 3 "$ES_RAW"
    fi
    ES_COMPILING="$(echo "$ES_RAW" | jq -r '.compiling' 2>/dev/null || true)"
    ES_DOMAIN_RELOAD="$(echo "$ES_RAW" | jq -r '.domainReloadInProgress' 2>/dev/null || true)"
    ES_COUNT="$(read_code_load_count "$ES_RAW")" || exit_on_missing_code_load_count "$ES_RAW"
    return 0
  fi
  if [ "$UNITY_CMD_RC" = "13" ] || is_command_not_found "$UNITY_CMD_DIAG"; then
    exit_on_version_mismatch 3 "${UNITY_CMD_OUT:-$UNITY_CMD_ERR}"
  fi
  if [ "$UNITY_CMD_RC" = "18" ]; then
    # unity CLI 1.0 はモーダルダイアログを終了コード 18（EDITOR_BLOCKED_BY_DIALOG）で報告する
    echo "editor status がダイアログブロック（unity CLI の終了コード 18）を返しました。モーダルダイアログによるメインスレッドブロックです（ハングではありません）。" >&2
    return 3
  fi
  if is_busy_blocked_by_dialog "$UNITY_CMD_DIAG"; then
    # is_transient_failure より先に判定する。busyReason=blocked_by_dialog は
    # is_transient_busy にも一致してしまい、そちらを先に見るとリトライを続けて
    # 予算を使い切るまでダイアログブロックと確定できない（0.6以降でこの応答が
    # 有効な環境向けの早期検知）。
    echo "editor status がダイアログブロックのbusy応答（busyReason=blocked_by_dialog）を返しました。モーダルダイアログによるメインスレッドブロックの可能性が高いです（ハングではありません）。" >&2
    return 3
  fi
  if is_transient_failure "$UNITY_CMD_DIAG"; then
    ES_RAW="$UNITY_CMD_DIAG"
    echo "  一時的失敗を検知（ドメインリロード中、またはサーバーbusy）。待ち続けます。" >&2
    return 1
  fi
  # 判別のプローブが UNITY_CMD_* を上書きするので、editor status の失敗を先に取っておく
  local failed_out="$UNITY_CMD_OUT" failed_rc="$UNITY_CMD_RC" failed_diag="$UNITY_CMD_DIAG"
  if is_queued_behind_other_command "$failed_diag"; then
    # 前のコマンドが終わっていない。ダイアログとは断定できないので、ハング・タイムアウトとして扱う
    report_queued_behind_other_command "editor status"
    return 2
  fi
  local dialog_rc=0
  is_blocked_by_dialog "$CLI_TIMEOUT" "$failed_diag" || dialog_rc=$?
  if [ "$dialog_rc" -eq 2 ]; then
    report_queued_behind_other_command "script recompile_status（ダイアログかどうかの確認）"
    return 2
  fi
  if [ "$dialog_rc" -eq 0 ]; then
    # busy応答が無効な版（Unity 6000.3.14f1等）向けのタイムアウトベースの判別。
    echo "editor status がタイムアウトしましたが、メインスレッド不要の script recompile_status は正常応答しました。モーダルダイアログによるメインスレッドブロックの可能性が高いです（ハングではありません）。" >&2
    return 3
  fi
  echo "editor status が失敗/タイムアウトしました。" >&2
  report_unity_cmd_failure "$failed_out" "$failed_rc"
  return 2
}

# 直前に読んだ editor status で、コンパイルもドメインリロードも走っていないか。
is_editor_settled() {
  [ "$ES_COMPILING" = "false" ] && [ "$ES_DOMAIN_RELOAD" = "false" ]
}

# read_editor_status_once の戻り値 2/3 を、終了コード 2/4 に変換して終える（戻らない）。
exit_on_editor_status_failure() {
  case "$1" in
    3) report_dialog_block_and_exit ;;
    *)
      echo "ハング・タイムアウト時の対応に従ってください。" >&2
      exit 2
      ;;
  esac
}

# コンパイルが進まない理由が、残っているテスト実行かどうかを 1 回だけ読み、そうなら標準エラーに出す。
# テスト実行の間、Unity はリロードを止めるか、PlayMode のテストなら Play Mode に入ったままになる。
# ここからは取り消さない。このスクリプトはテストを流さない利用者も使うので、ほかの利用者のテストを止めうるため。
# 戻り値: 0=残っていた（案内を出した） / 1=残っていない、または読めない（何も出さない）
report_leftover_test_run() {
  local payload
  run_unity_cmd_capture wr.testrunner batch_test_status --json --timeout 10 >/dev/null 2>&1 || true
  payload="$(extract_result_payload "$UNITY_CMD_OUT")" || return 1
  [ "$(json_field "$payload" frameworkActive)" = "true" ] || return 1
  echo "残っているのはテスト実行です（Test Framework の実行が終わっていません）。終わるまで、コンパイルは進まないことがあります。" >&2
  echo "  ほかの利用者のテストかもしれないため、このスクリプトからは取り消しません。スキルの終了コード 2 の「残っているのはテスト実行です」の対応に従ってください。" >&2
}

# [2/5] エディタが落ち着いている（compiling/domainReloadInProgress が両方false）ときの codeLoadCount を
# BASELINE_CODE_LOAD_COUNT に入れる。エディタ側のコンパイル・リロードがすでに走っていれば、落ち着くまで待つ。
take_baseline_code_load_count() {
  local budget="$1" start="$SECONDS" rc
  while :; do
    read_editor_status_once && rc=0 || rc=$?
    case "$rc" in
      0)
        if is_editor_settled; then
          BASELINE_CODE_LOAD_COUNT="$ES_COUNT"
          return 0
        fi
        echo "  エディタ側のコンパイル・ドメインリロードが進行中です（codeLoadCount=${ES_COUNT}）。落ち着くまで待ってから基準値を取ります。" >&2
        ;;
      1) ;;
      *) exit_on_editor_status_failure "$rc" ;;
    esac
    if [ $((SECONDS - start)) -ge "$budget" ]; then
      echo "editor status が${budget}秒以内に落ち着かず（compiling/domainReloadInProgress が false にならない）、基準値を取れませんでした。ハング・タイムアウト時の対応に従ってください。" >&2
      report_leftover_test_run || true
      exit 2
    fi
    sleep "$POLL_INTERVAL_SECONDS"
  done
}

# [2/5] 起動前の script recompile_status の id を控える。
# 起動の妨げにならないよう待ちは短くし、読めなくても止めない。その場合は、script recompile の応答の id か、ドメインリロードの回数で今回の結果かどうかを見分ける。
take_baseline_recompile_id() {
  local raw rc
  raw="$(run_unity_cmd_resilient 10 5 script recompile_status --json)" && rc=0 || rc=$?
  exit_on_version_mismatch "$rc" "$raw"
  if [ "$rc" -eq 0 ] && [ -n "$(read_result_field "$raw" status)" ]; then
    BASELINE_RECOMPILE_KNOWN=1
    BASELINE_RECOMPILE_ID="$(json_field "$raw" id)"
    return 0
  fi
  echo "  起動前の script recompile_status を読めませんでした。script recompile の応答の id で今回の結果を見分けます。" >&2
}

# script recompile_status の応答を、今回のコンパイルの結果として読んでよいかどうか。
# 直前の editor status が落ち着いていたときにだけ呼ぶ。迷う応答は「まだ」とし、呼び出し元が予算の中で待つ。
# 使い方: is_current_recompile_result <応答> <codeLoadCount が基準値より増えていれば 1、据え置きなら 0>
is_current_recompile_result() {
  local raw="$1" reloaded="$2" state id
  state="$(read_result_field "$raw" status)"
  case "$state" in
    completed|failed|up_to_date) ;;
    *) return 1 ;;
  esac
  if [ "$(read_result_field "$raw" failed)" = "true" ]; then
    return 0
  fi

  id="$(json_field "$raw" id)"
  if [ -n "$id" ]; then
    # 前からの登録待ち（resolving）に合流したときは、起動前と同じ id のまま終わる。応答の id との照合を先に行う
    [ "$id" != "$RECOMPILE_RESPONSE_ID" ] || return 0
    if [ "$BASELINE_RECOMPILE_KNOWN" -eq 1 ]; then
      # 起動前と違う id は、今回か、今回を置き換えた新しいコンパイル。同じ id なら、前の結果が残っているだけ
      [ "$id" != "$BASELINE_RECOMPILE_ID" ]
      return
    fi
  fi

  # id では見分けられない。script recompile 自身が変更なしと答えたか、リロードが済んでいれば今回の結果とする
  if [ "$state" = "up_to_date" ] && [ "$RECOMPILE_RESPONSE_STATUS" = "up_to_date" ]; then
    return 0
  fi
  [ "$reloaded" -eq 1 ]
}

# [4/5] 今回のコンパイルの結果が出るのを待ち、その応答を RECOMPILE_RESULT_RAW に入れる。
# 戻り値: 0=結果が出た（エラーの有無はステップ5で判定する） /
#         1=予算超過（自動リカバリの余地あり） /
#         2=unity cmd呼び出し自体が非一時的な理由で失敗した（リカバリの余地なし） /
#         3=ダイアログブロックの可能性が高い（真のハングとは区別して報告する）
# 起動前の状態はグローバルの BASELINE_* を使う（retry_once_if_recovered に予算だけ渡して呼べる形）。
poll_compile_done() {
  local budget="$1" start="$SECONDS" rc reloaded state last_state=""
  while :; do
    UNREADABLE_STATUS_RAW=""
    # editor status を先に読む。逆の順では、結果を読んだ後に始まって終わったコンパイルを見落とす
    read_editor_status_once && rc=0 || rc=$?
    case "$rc" in
      0)
        if is_editor_settled; then
          reloaded=0
          [ "$ES_COUNT" -le "$BASELINE_CODE_LOAD_COUNT" ] || reloaded=1
          if run_unity_cmd_capture script recompile_status --json --timeout "$CLI_TIMEOUT"; then
            state="$(read_result_field "$UNITY_CMD_OUT" status)"
            [ -n "$state" ] || UNREADABLE_STATUS_RAW="${UNITY_CMD_OUT:-（空の応答）}"
            last_state="script recompile_status=${state:-読み取れない}（codeLoadCount=${ES_COUNT}）"
            if is_current_recompile_result "$UNITY_CMD_OUT" "$reloaded"; then
              RECOMPILE_RESULT_RAW="$UNITY_CMD_OUT"
              echo "  コンパイルの結果が出ました（codeLoadCount ${BASELINE_CODE_LOAD_COUNT} → ${ES_COUNT}）。" >&2
              return 0
            fi
          elif is_transient_failure "$UNITY_CMD_DIAG"; then
            last_state="script recompile_status の一時的失敗（codeLoadCount=${ES_COUNT}）"
            echo "  一時的失敗を検知（ドメインリロード中、またはサーバーbusy）。待ち続けます。" >&2
          else
            if is_command_not_found "$UNITY_CMD_DIAG"; then
              exit_on_version_mismatch 3 "$UNITY_CMD_OUT"
            fi
            if is_queued_behind_other_command "$UNITY_CMD_DIAG"; then
              report_queued_behind_other_command "script recompile_status"
              return 2
            fi
            echo "script recompile_status が失敗/タイムアウトしました。" >&2
            report_unity_cmd_failure "$UNITY_CMD_OUT" "$UNITY_CMD_RC"
            return 2
          fi
        else
          last_state="compiling=${ES_COMPILING} domainReloadInProgress=${ES_DOMAIN_RELOAD}（codeLoadCount=${ES_COUNT}）"
        fi
        ;;
      1) last_state="一時的失敗が継続（Pipeline切断、またはサーバーbusy）" ;;
      *) return "$rc" ;;
    esac
    if [ $((SECONDS - start)) -ge "$budget" ]; then
      echo "コンパイル・ドメインリロードが${budget}秒以内に完了しませんでした（基準値 codeLoadCount=${BASELINE_CODE_LOAD_COUNT}、最終状態: ${last_state:-不明}）。" >&2
      return 1
    fi
    sleep "$POLL_INTERVAL_SECONDS"
  done
}

# 予算超過後の1回限りの自動リカバリ。$2にはリカバリ対象のポーリング関数名を渡す（poll_compile_done）。
# 戻り値: 0=リカバリ後に成功 / 1=失敗（回復していない。真のハングの可能性） /
#         2=失敗、かつメインスレッド不要のscript recompile_statusは正常応答した
#           （モーダルダイアログによるメインスレッドブロックの可能性が高い）
retry_once_if_recovered() {
  local label="$1"
  local poll_fn="$2"
  local budget="$3"

  echo "  予算超過。editor statusを直接確認し、回復していれば1回だけ自動リカバリします。" >&2
  if ! is_editor_ready_now; then
    if is_queued_behind_other_command "$EDITOR_READY_RAW"; then
      report_queued_behind_other_command "editor status"
      return 1
    fi
    local dialog_rc=0
    is_blocked_by_dialog "$CLI_TIMEOUT" "$EDITOR_READY_RAW" || dialog_rc=$?
    if [ "$dialog_rc" -eq 2 ]; then
      report_queued_behind_other_command "script recompile_status（ダイアログかどうかの確認）"
      return 1
    fi
    if [ "$dialog_rc" -eq 0 ]; then
      echo "  直接確認でも回復していませんでしたが、メインスレッド不要の script recompile_status は正常応答しました。モーダルダイアログによるメインスレッドブロックの可能性が高いです（ハングではありません）。" >&2
      return 2
    fi
    echo "  直接確認でも回復していませんでした。自動リカバリは行わず、ハング・タイムアウト時の対応に従ってください。" >&2
    return 1
  fi

  echo "  editor statusはreadyでした。予算をリセットして${label}を1回だけやり直します（自動リカバリ）。" >&2
  local retry_rc
  if "$poll_fn" "$budget"; then
    return 0
  else
    retry_rc=$?
  fi
  if [ "$retry_rc" -eq 3 ]; then
    # やり直し中に改めてダイアログブロックを検知したケース。
    # 真のハングではないので、この情報を握り潰さず呼び出し元へ伝える。
    return 2
  fi
  echo "  自動リカバリ（${label}のやり直し）も失敗しました。ハング・タイムアウト時の対応に従ってください。" >&2
  return 1
}

# ダイアログブロック検知時の統一メッセージを出してexit 4する。
report_dialog_block_and_exit() {
  echo "モーダルダイアログが開いている可能性が高いです（ハングではありません）。Unityエディタを確認し、開いているダイアログを閉じてください（Reload/Ignore等の外部変更確認ダイアログの可能性が高いです。.unity/.prefabファイルをUnity上で開いた状態のまま外部から変更するとこの状態になります）。エディタの再起動は不要です。" >&2
  exit 4
}

# script recompile / script recompile_status の結果から1フィールドを読む。
# 結果の取り出しは extract_result_payload（_lib.sh）が行う。
# jq の `//` はfalseも「無い」と扱ってしまい failed=false を空文字列に潰すので、
# 存在確認には has() を使う（jq 1.7.1 で実測）。
# 取り出せない場合は空文字列を返し、呼び出し元が「判定不能」として扱えるようにする。
read_result_field() {
  local raw="$1" field="$2" payload
  payload="$(extract_result_payload "$raw")" || return 0
  echo "$payload" | jq -r --arg f "$field" '
    if type == "object" and has($f) then .[$f] else empty end
  ' 2>/dev/null || true
}

# 失敗が確定した時点で、内容を標準出力に出して exit 1 する（戻らない）。
#   $1 … 判定の根拠にした生JSON
#   $2 … 標準出力の先頭に出す、何が起きたかの 1 文（文末の「。」は付けない）
# 標準出力は「1 文 → console get の応答 → （console get に内容が無いときだけ）script recompile_status の応答」の順になる。
# 先に console clear しているので、エラーを直さずにもう一度流すと console get は 0 件になる（実地検証済み、2026-12-30）。
# パッケージの登録の失敗も、コンソールに出ないことがある。どちらも内容は script recompile_status の errors にある。
# 判定は済んでいるので、内容を取れなくても覆さない。ここで成功に倒すと誤報告になる。
report_failure_and_exit() {
  local evidence_raw="$1" headline="$2"
  echo "${headline}。詳細を取得します。" >&2

  local console_raw entry_count=""
  if console_raw="$(run_unity_cmd_resilient "$CLI_TIMEOUT" "$ONESHOT_RETRY_BUDGET_SECONDS" console get --level error --tail 20 --json)"; then
    entry_count="$(echo "$console_raw" | jq -r 'if (.entries | type) == "array" then (.entries | length) else empty end' 2>/dev/null || true)"
    echo "${headline}。テスト対象の解決へ進まず、以下を報告してください:"
    echo "$console_raw"
    if [[ "$entry_count" =~ ^[1-9] ]]; then
      exit 1
    fi
  else
    echo "${headline}。テスト対象の解決へ進まず、以下を報告してください（console get からの詳細取得には失敗しました）:"
  fi

  # script recompile の応答には errors が無いので、script recompile_status を 1 回だけ読む
  if [ -z "$(read_result_field "$evidence_raw" errors)" ] \
    && run_unity_cmd_capture script recompile_status --json --timeout "$CLI_TIMEOUT"; then
    evidence_raw="$UNITY_CMD_OUT"
  fi
  if extract_result_payload "$evidence_raw" | jq -e '(.errors | type) == "array" and (.errors | length) > 0' >/dev/null 2>&1; then
    echo "console get ではエラーの内容を取れなかったので、script recompile_status の応答の errors を報告してください:"
  else
    echo "console get でも script recompile_status でもエラーの内容を取れませんでした。標準エラーに出ている理由（「error:」の行）もあわせて報告してください。最後に得た応答:"
  fi
  echo "$evidence_raw"
  exit 1
}

# script recompile_status の応答からエラーの有無を判定できないときの診断を出して exit 3 する（戻らない）。
exit_on_unreadable_result() {
  echo "script recompile_status から failed / compilationFailed を取り出せず、コンパイルエラーの有無を判定できませんでした。以下の生JSONを確認してください:" >&2
  echo "$1"
  exit 3
}

echo "[1/5] console clear" >&2
clear_raw="$(run_unity_cmd_resilient "$CLI_TIMEOUT" "$ONESHOT_RETRY_BUDGET_SECONDS" console clear)" && rc=0 || rc=$?
exit_on_version_mismatch "$rc" "$clear_raw"
if [ "$rc" -eq 4 ]; then
  report_dialog_block_and_exit
fi
if [ "$rc" -ne 0 ]; then
  if is_queued_behind_other_command "$clear_raw"; then
    report_queued_behind_other_command "console clear"
    echo "ハング・タイムアウト時の対応に従ってください。" >&2
    exit 2
  fi
  dialog_rc=0
  is_blocked_by_dialog "$CLI_TIMEOUT" "$clear_raw" || dialog_rc=$?
  if [ "$dialog_rc" -eq 2 ]; then
    report_queued_behind_other_command "script recompile_status（ダイアログかどうかの確認）"
    echo "ハング・タイムアウト時の対応に従ってください。" >&2
    exit 2
  fi
  if [ "$dialog_rc" -eq 0 ]; then
    report_dialog_block_and_exit
  fi
  echo "console clear が失敗/タイムアウトしました。ハング・タイムアウト時の対応に従ってください。" >&2
  report_unity_cmd_failure "$clear_raw"
  exit 2
fi

echo "[2/5] 起動前の状態（codeLoadCount と script recompile_status の id）を控える" >&2
take_baseline_code_load_count "$POLL_BUDGET_SECONDS"
take_baseline_recompile_id
echo "  基準値 codeLoadCount=${BASELINE_CODE_LOAD_COUNT} id=${BASELINE_RECOMPILE_ID:-（無し）}" >&2

echo "[3/5] script recompile" >&2
# --json を必ず付ける（付けないとTSV形式で返り、status を jq で読めない）。
recompile_raw="$(run_unity_cmd_resilient "$CLI_TIMEOUT" "$ONESHOT_RETRY_BUDGET_SECONDS" script recompile --json)" && rc=0 || rc=$?
exit_on_version_mismatch "$rc" "$recompile_raw"
if [ "$rc" -eq 4 ]; then
  report_dialog_block_and_exit
fi

RECOMPILE_RESPONSE_STATUS="$(read_result_field "$recompile_raw" status)"
if [ "$RECOMPILE_RESPONSE_STATUS" = "failed" ]; then
  # エラーが残ったまま変更が無いか、新しいパッケージの登録を始められなかった（ソースで確認）。応答の形は同じで見分けられない。
  # どちらもコンパイルは走っておらず、待っても状態は変わらないので、そのまま詳細取得へ飛ばす。
  # 結果を標準出力に出したうえで終了コード 6 で終わる（実地検証済み、2026-12-30）ため、rc を見る前に判定する
  echo "script recompile が status:\"failed\" を返しました。ポーリングを飛ばして詳細取得へ進みます。" >&2
  report_failure_and_exit "$recompile_raw" 'コンパイルエラーが残っているか、パッケージの登録を始められませんでした（script recompile: status="failed"）'
fi

if [ "$rc" -ne 0 ]; then
  if grep -q 'Unity compiles scripts only after play mode exits' <<<"$recompile_raw"; then
    # Preferences の Script Changes While Playing が Recompile After Finished Playing のとき、Play Mode の中では断られる
    echo "Play Mode の中なので、Unity がコンパイルを断りました（Preferences > General > Script Changes While Playing が Recompile After Finished Playing）。" >&2
    # テスト実行が残っているなら、Play Mode に入っているのはユーザーの操作ではなくテストなので、案内を変える
    if ! report_leftover_test_run; then
      echo "  Play Mode を終えてから実行し直してください。ユーザーが操作中かもしれないので、勝手に終わらせず、終えてもらってください。" >&2
    fi
    exit 2
  fi
  if is_queued_behind_other_command "$recompile_raw"; then
    report_queued_behind_other_command "script recompile"
    echo "ハング・タイムアウト時の対応に従ってください。" >&2
    exit 2
  fi
  dialog_rc=0
  is_blocked_by_dialog "$CLI_TIMEOUT" "$recompile_raw" || dialog_rc=$?
  if [ "$dialog_rc" -eq 2 ]; then
    report_queued_behind_other_command "script recompile_status（ダイアログかどうかの確認）"
    echo "ハング・タイムアウト時の対応に従ってください。" >&2
    exit 2
  fi
  if [ "$dialog_rc" -eq 0 ]; then
    report_dialog_block_and_exit
  fi
  echo "script recompile が失敗/タイムアウトしました。ハング・タイムアウト時の対応に従ってください。" >&2
  report_unity_cmd_failure "$recompile_raw"
  exit 2
fi

RECOMPILE_RESPONSE_ID="$(printf '%s' "$recompile_raw" | jq -r '.operation.id? // empty' 2>/dev/null || true)"

echo "[4/5] コンパイルの結果が出るまで待つ（script recompile: ${RECOMPILE_RESPONSE_STATUS:-不明}。予算 ${POLL_BUDGET_SECONDS}秒）" >&2
poll_compile_done "$POLL_BUDGET_SECONDS" && step4_rc=0 || step4_rc=$?
case "$step4_rc" in
  0) ;;
  2)
    echo "ハング・タイムアウト時の対応に従ってください。" >&2
    exit 2
    ;;
  3)
    report_dialog_block_and_exit
    ;;
  *)
    # Editor は応答しているのに応答の形が想定と違う。待ち直しても変わらないので、ハングとは分けて報告する
    [ -z "$UNREADABLE_STATUS_RAW" ] || exit_on_unreadable_result "$UNREADABLE_STATUS_RAW"
    if retry_once_if_recovered "完了待ち" poll_compile_done "$POLL_BUDGET_SECONDS"; then
      : # 成功。判定へ進む
    else
      recovery_rc=$?
      if [ "$recovery_rc" -eq 2 ]; then
        report_dialog_block_and_exit
      fi
      report_leftover_test_run || true
      exit 2
    fi
    ;;
esac

echo "[5/5] コンパイルエラーの有無を判定" >&2
# 判定の一次情報は、完了待ちが今回の結果と認めた script recompile_status の応答。読み直すと、その間に始まった別の
# コンパイルの途中の状態（failed:false）を「エラー無し」と読むことがあるため、同じ応答で判定する。
failed="$(read_result_field "$RECOMPILE_RESULT_RAW" failed)"
compilation_failed="$(read_result_field "$RECOMPILE_RESULT_RAW" compilationFailed)"

# どちらか一方でも真偽値として読めれば判定できる。両方読めない場合だけ判定不能とする。
if ! [[ "$failed" =~ ^(true|false)$ ]] && ! [[ "$compilation_failed" =~ ^(true|false)$ ]]; then
  exit_on_unreadable_result "$RECOMPILE_RESULT_RAW"
fi

if [ "$failed" = "true" ] || [ "$compilation_failed" = "true" ]; then
  report_failure_and_exit "$RECOMPILE_RESULT_RAW" "コンパイルエラーを検出しました（script recompile_status: failed=${failed:-n/a} compilationFailed=${compilation_failed:-n/a}）"
fi

echo "コンパイル確定・エラー無し。テスト対象の解決へ進んでよい。" >&2
exit 0
