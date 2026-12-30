#!/usr/bin/env bash
#
# unity-cli-test-runner スキルの各スクリプトが共有するヘルパー関数。
# 単体では実行せず、各スクリプトから `source "$(dirname "${BASH_SOURCE[0]}")/_lib.sh"` で読み込んで使う。
#
# 一時的失敗（リトライすれば解消しうる失敗）には3種類ある。さらに、コマンドを「送れていない」ことが分かるものと、
# 「実行されたかもしれない」もの（is_maybe_executed_failure）に分かれる。何度送っても結果が変わらない呼び出し
# （状態の照会と、--request-id で二重起動を防いでいる自前コマンドの起動）は run_unity_cmd_resilient でどちらも再送するが、
# 本体の test run のように二重実行を避けたい呼び出しは run_unity_cmd_start を使い、後者では再送しない。
#
# 1. Pipelineサーバーへの到達不能
#    ドメインリロード中（コンパイル完了後の数秒間、およびPlayModeへの遷移直後）、Unity側の
#    Pipeline HTTPサーバーが一時的にダウンし、`unity cmd` が以下のエラーメッセージ付きで
#    失敗することが実測で確認されている（リロードは通常1〜2秒で完了し、Pipelineサーバーは
#    自動的に復帰する）:
#      "No Unity Editor instances found with reachable Pipeline servers."
#    com.unity.pipeline 0.9 では、接続先を UNITY_PROJECT_PATH で固定していると、同じ瞬断が
#    "No Pipeline instance found for project: <パス>. Make sure Unity Editor is running ..."
#    （unity cmd の終了コード 6）として現れることを実測で確認した（C# 変更直後の再コンパイル中）。
#    また、com.unity.pipeline 自体の版を差し替えた直後（サーバーの再起動中）は、接続そのものが
#    "Network error: An error occurred while sending the request." で失敗することも確認した。
#    com.unity.pipeline 0.10 + unity CLI 1.0.0-beta.13 では、ドメインリロードで落ちかけているサーバーから
#    応答が途中までしか返らず、"Failed to execute command '<名前>': Invalid response format from Pipeline server"
#    （unity cmd の終了コード 6）で失敗することがある（実地検証済み、2026-11-08。C# 変更直後の再コンパイル中）。
#
# 2. サーバーがbusyを返す（com.unity.pipeline 0.6.0-exp.1 以降）
#    0.6は、コマンドを実行できない状態を HTTP 503 と構造化エンベロープ
#    （error="Server Busy" / status="busy" / retryable=true / busyReason）で返すようになった。
#    busyReasonは "settling"（エディタ起動直後のインポート・コンパイル中）と
#    "blocked_by_dialog"（モーダルダイアログがメインスレッドを塞いでいる）。
#    本スキルのカスタムコマンドはすべて MainThreadRequired = true なのでどちらにも該当しうる。
#
# 3. 同時実行上限の超過（com.unity.pipeline 0.9.0-exp.1 以降）
#    実行待ちのコマンドが上限（100件）を超えると HTTP 429 と error="Too Many Queued Commands"
#    （ジョブの場合は "Too Many Queued Jobs"）を返す。retryable は付かないが、先行するコマンドが
#    捌ければ解消するのでリトライしてよい。
#
# unity CLI 1.0.0 では、CLI 側のエラーは {success:false, data:null, errors:[{code, message}]} の形で標準出力に出て、
# 終了コードでも種類が分かる（実地検証済み、2026-11-13）:
#   ドメインリロード中の切断 … 終了コード 6、"the Editor closed the connection without answering" または
#                              "the Editor closed the connection before the command finished"
#   エディタが見つからない   … 終了コード 12（EDITOR_NOT_RUNNING。リロード中の瞬断でも出る）
#   Pipeline に届かない      … 終了コード 12（PIPELINE_UNREACHABLE。"Found a running Unity Editor ... but its Pipeline server
#                              isn't reachable"）。エディタは見つかったがサーバーが応答しない状態で、再コンパイル後のドメインリロード中に
#                              出る（利用プロジェクトでの実測、2026-11-13。EDITOR_NOT_RUNNING に続いて出ることもある）
#   接続できない             … 終了コード 12（EDITOR_CONNECTION_REFUSED。"Cannot connect to Unity Editor Pipeline server at ..."）
#   コマンドを受け付けない   … 終了コード 14（EDITOR_NOT_READY。PlayMode 突入中・スクリプトのリロード中。実地検証済み、CLI 1.4.0、2026-12-30）
#   途中で接続を失った       … EDITOR_CONNECTION_LOST。届いたあとで切れたので、実行されたかもしれない
# 終了コード 12 は一律には一時的扱いにしない。待っても解消しない失敗まで巻き込み、予算を使い切ってから止まると原因が見えにくくなるため、
# 一時的と分かっているコード・文言だけを照合する。
# CLI の changelog には、busy（読み込み中・コンパイル中・リロード中・同時実行の上限超過）が終了コード 17（EDITOR_BUSY）、
# モーダルダイアログが終了コード 18（EDITOR_BLOCKED_BY_DIALOG）とある。17 は未実測で、一時的失敗として扱う。
# 18 はリトライしても解消しないので、run_unity_cmd_resilient が専用の戻り値（4）で即座に返す。ただし Unity 6000.3 では
# ダイアログ中のメインスレッド必須コマンドは 18 ではなく終了コード 14（タイムアウト。標準エラーに "did not complete within its
# N s timeout"）で失敗した（実地検証済み、2026-11-13）。その場合のダイアログの判別は is_blocked_by_dialog の非対称性で行う。
#
# 逆に「コマンドまたは引数が見つからない」応答（Command Not Found / No command named ... / has no parameter --...）は一時的失敗ではない。
# プラグイン・UPMパッケージ・com.unity.pipeline の版の組み合わせが揃っていないときに起き、
# リトライしても解消しない（is_command_not_found で判定し、一時的失敗の判定より先に見る）。
#
# いずれも「起動中のエディタが本当に落ちている / 応答しない」場合と区別が付くのは継続時間だけ
# なので、無条件にリトライし続けるのではなく、必ず呼び出し元の予算管理と組み合わせて使う。
# 特に blocked_by_dialog は、ユーザーがダイアログを閉じるまで解消しない（＝予算を使い切って
# 失敗するのが正しい振る舞いで、そのときエラー本文がダイアログの存在を伝える）。
#
# 文字列の中身を判定するときは、途中で読むのをやめる読み手（grep -q・grep -m・head）へパイプで渡さない。
# 読み手が先に終わると、まだ書いている printf / echo が SIGPIPE で落ち、各スクリプトの `set -o pipefail` により
# パイプライン全体が失敗になる。grep が一致していても「一致しない」と読まれ、`set -e` の下ではスクリプトごと
# 終了コード 141 で終わることもある。応答が大きく複数行のときにだけ起きるので、小さな応答では気付けない
# （数十 KB の結果で、全件合格なのに終了コード 3 になる事例を確認した）。
# ヒアストリング（`grep -q … <<<"$var"`）なら書き手のプロセスが無いので起きない。
# 入力を最後まで読む jq へのパイプ（`printf … | jq -e`）はこの問題を起こさないので、そのままでよい。

# AI エージェント向けの案内文を unity CLI の出力に混ぜさせない（応答の解析と文言の照合の邪魔になるため）。
export UNITY_NO_AGENT_HINTS=1

is_transient_pipeline_unreachable() {
  local raw="$1"
  grep -qE "No Unity Editor instances found with reachable Pipeline servers|No Pipeline instance found for project|Network error: An error occurred while sending the request|Invalid response format from Pipeline server|the Editor closed the connection|Pipeline server isn't reachable|Cannot connect to Unity Editor Pipeline server|\"code\"[[:space:]]*:[[:space:]]*\"(EDITOR_NOT_RUNNING|PIPELINE_UNREACHABLE|EDITOR_CONNECTION_REFUSED|EDITOR_NOT_READY|EDITOR_CONNECTION_LOST)\"" <<<"$raw"
}

# 0.6以降のbusy応答を検出する。`unity` CLIが503応答をどう整形するかは版によって異なりうるため、
# サーバーが返す構造化フィールドと、CLIが本文へ埋め込むメッセージの両方を拾う
# （既存の400応答では CLI が "Pipeline server returned 400 Bad Request: <error>. <errorDetails>"
# の形で error/errorDetails を本文に埋め込むことを実測で確認済み）。
is_transient_busy() {
  local raw="$1"
  grep -qE '"retryable"[[:space:]]*:[[:space:]]*true|"status"[[:space:]]*:[[:space:]]*"busy"|503 Service Unavailable|Server Busy|429 Too Many Requests|Too Many Queued (Commands|Jobs)|"code"[[:space:]]*:[[:space:]]*"EDITOR_BUSY"' <<<"$raw"
}

# 同時実行の上限超過（待ち行列に入る前に断られるので、コマンドは送れていない）以外の EDITOR_BUSY かどうか。
# メインスレッドが応答しない場合を含み、コマンドは受け取られて、あとで実行されうる。
is_busy_after_accept() {
  local raw="$1"
  grep -qE '"code"[[:space:]]*:[[:space:]]*"EDITOR_BUSY"' <<<"$raw" || return 1
  ! grep -qE 'too many commands|503 Service Unavailable|Server Busy|429 Too Many Requests|Too Many Queued (Commands|Jobs)' <<<"$raw"
}

# 失敗したコマンドが、実行されたかもしれないものかどうか（送ったあとで接続が切れた・応答が壊れた・受け取られたまま busy）。
# 当てはまらない一時的失敗は、コマンドが送れていないので、そのまま再送しても二重実行にならない。
# 送信の失敗（Network error）は送ったあとの切断でも出うるため、確かめずに再送しないようこちらに含める。
# 使い方: is_maybe_executed_failure <応答>   戻り値: 0=実行されたかもしれない / 1=それ以外
is_maybe_executed_failure() {
  local raw="$1"
  grep -qE 'the Editor closed the connection|Invalid response format from Pipeline server|Network error: An error occurred while sending the request|"code"[[:space:]]*:[[:space:]]*"EDITOR_CONNECTION_LOST"' <<<"$raw" && return 0
  is_busy_after_accept "$raw"
}

# 「コマンドまたは引数が見つからない」応答かどうか。0.9 以降は旧名を "No command named '<名前>' is available. ..."
# で拒否し、0.9 未満のサーバーは 2 語のコマンドを "Command Not Found" で拒否する。
# 0.10 以降は引数名を宣言名との完全一致で照合し、名前の合わない引数を "<グループ> has no parameter --<名前>"
# で拒否する（引数名の kebab-case 化をまたいだ版の組み合わせで起きる）。同じ INVALID_COMMAND_ARGS でも
# 値の誤りは版のずれではないため、コード全体ではなく「その名前の引数が無い」ことを示す文言に限って見る。
is_command_not_found() {
  local raw="$1"
  grep -qE 'Command Not Found|No command named|has no parameter --' <<<"$raw"
}

# テスト系のコマンドが「com.unity.test-framework が要る」と答えた応答かどうか（未導入、または古い）。
# Pipeline 本体の下限は 1.1.33 だが、自前コマンドは 1.4.0 以降を前提にするため、案内では 1.4.0 以降を求める。
# リトライしても解消しないので、版の組み合わせのずれとして扱う。
is_test_framework_missing() {
  local raw="$1"
  grep -q 'need the com.unity.test-framework package' <<<"$raw"
}

# unity CLI が 1.4.0 より古ければ、案内を標準エラーに出して exit 3 する（戻らない）。それ以外は 0 で戻る。
# `unity --version` が失敗する・版を読み取れないときは、ここでは止めずに後続のコマンドの結果で判断する。
# 使い方: exit_on_old_cli
exit_on_old_cli() {
  local version major minor
  version="$(unity --version 2>/dev/null)" || return 0
  [[ $version =~ ([0-9]+)\.([0-9]+)\.([0-9]+) ]] || return 0
  # 10# は、先頭が 0 の数字を 8 進数と解釈させないため
  major=$((10#${BASH_REMATCH[1]}))
  minor=$((10#${BASH_REMATCH[2]}))
  # 下限が 1.4.0 なので、パッチ番号は結果に影響しない
  if [ "$major" -gt 1 ] || { [ "$major" -eq 1 ] && [ "$minor" -ge 4 ]; }; then
    return 0
  fi
  echo "unity CLI の版が古いです（現在: ${BASH_REMATCH[0]}）。このプラグインは unity CLI 1.4.0 以降を前提にしています。" >&2
  echo "  リトライでは解消しません。unity CLI を 1.4.0 以降に上げてもらってください（unity self-update）。" >&2
  exit 3
}

# 標準出力が unity CLI 側のエラー（接続不能・切断・busy 等）のエンベロープかどうか。
# CLI は CLI 側のエラーだけを {success:false, data, errors:[...]} で出し、コマンドの結果（自前コマンドの success:false を含む）には
# data キーが無い。data は null とは限らず、PIPELINE_UNREACHABLE では接続先の候補（candidates）、busy では busyReason などが入る。
is_cli_error_envelope() {
  printf '%s' "$1" | jq -e 'type == "object" and .success == false and has("data") and (.errors | type) == "array"' >/dev/null 2>&1
}

# 標準出力が unity CLI 1.0.0-beta.15 以前のエンベロープ（結果を data.result に包む形）かどうか。
# CLI 1.0 以降はエンベロープを付けないため、これが見えたら CLI が古い（このプラグインは CLI 1.4.0 以降が前提）。
is_legacy_cli_envelope() {
  printf '%s' "$1" | jq -e 'type == "object" and (.data | type) == "object" and (.data | has("command"))' >/dev/null 2>&1
}

# 自前コマンドの応答・ステータスが旧版 UPM パッケージ（結果のキーが PascalCase）のものかどうか。
# プラグインと UPM パッケージは別々に更新されるため、新しいプラグインと古い UPM パッケージの組み合わせを
# 黙って読み違えず、版のずれとして止めるために使う。
is_legacy_upm_payload() {
  printf '%s' "$1" | jq -e 'type == "object" and (has("Summary") or has("Results") or has("RequestId") or ((.results // [])[0] | type == "object" and has("FullName")))' >/dev/null 2>&1
}

# 戻り値が 3（版の組み合わせのずれ）なら、診断を標準エラーに、生の応答を標準出力に出して exit 3 する（戻らない）。
# それ以外の戻り値では何もしない。案内文は応答の中身で変える:
#   旧 CLI のエンベロープ             → unity CLI を上げる
#   旧版 UPM パッケージの応答         → UPM パッケージを上げる
#   Test Framework が無い・古い       → com.unity.test-framework を入れる
#   それ以外（コマンド・引数が無い等） → 3 つの版を揃える
# 使い方: exit_on_version_mismatch <戻り値> <応答>
exit_on_version_mismatch() {
  local rc="$1" raw="$2"
  [ "$rc" = "3" ] || return 0
  if is_legacy_cli_envelope "$raw"; then
    echo "unity CLI の応答が古い形式（結果を data.result に包む形）でした。このプラグインは unity CLI 1.4.0 以降を前提にしています。" >&2
    echo "  リトライでは解消しません。unity CLI を 1.4.0 以降に上げてもらってください（unity self-update）。" >&2
  elif is_legacy_upm_payload "$raw"; then
    echo "自前コマンドの応答が旧版の形式（キーが PascalCase）でした。プラグインと UPM パッケージの版が揃っていません。" >&2
    echo "  リトライでは解消しません。UPM パッケージ（com.warlockreport.unity-cli-test-runner）を v1.2.0 以降に上げてもらってください。" >&2
  elif is_test_framework_missing "$raw"; then
    echo "テスト系のコマンドに必要な com.unity.test-framework がプロジェクトに無いか、古い版です。" >&2
    echo "  リトライでは解消しません。com.unity.test-framework 1.4.0 以降をプロジェクトに入れてもらってください。" >&2
  else
    echo "unity cmd がコマンドまたは引数を見つけられませんでした。プラグイン・UPMパッケージ（com.warlockreport.unity-cli-test-runner）・com.unity.pipeline の版の組み合わせが揃っていない可能性が高いです。" >&2
    echo "  リトライでは解消しません。README の「版番号と対応する com.unity.pipeline」の表で、3つの版を揃えてもらってください。" >&2
    echo "  あわせて、com.unity.test-framework 1.4.0 以降がプロジェクトに入っているかも確認してもらってください。" >&2
  fi
  report_unity_cmd_failure "$raw"
  echo "$raw"
  exit 3
}

# カンマ区切りの FullName 一覧に、引数付きケースの FullName（`(` を含むもの）があれば、
# 診断を標準エラーに出して exit 1 する（戻らない）。含まなければ何もしない。
# NUnit は [TestCase] の FullName に引数をカンマ区切りで入れる（例: Ns.Class.Method(First,2)）ため、
# そのまま渡すと名前の途中で割れ、どのテストにも一致しない断片になる。EditMode ではエラーにならず
# そのケースだけが静かに実行されないため、実行前に止める。メソッドの FullName（引数部分を外した名前）を
# 渡せば、そのメソッドの全ケースが実行される（実地検証済み、2026-10-25）。
# 使い方: exit_on_parameterized_case_names <カンマ区切りFullName> <スクリプト名>
exit_on_parameterized_case_names() {
  local full_names="$1" script_name="$2"
  case "$full_names" in
    *"("*) ;;
    *) return 0 ;;
  esac
  echo "${script_name}: 引数付きケースの FullName（括弧を含む名前）は指定できません。名前の中のカンマで区切りが割れ、そのケースが実行されないためです。" >&2
  echo "  末尾の「(引数)」を外したメソッドの FullName（例: Ns.Class.Method(First,2) → Ns.Class.Method）を、重複を除いて渡してください。そのメソッドの全ケースが実行されます。" >&2
  echo "  指定された値: ${full_names}" >&2
  exit 1
}

# 一時的失敗（＝有限予算内でリトライしてよい失敗）かどうか。
is_transient_failure() {
  local raw="$1"
  is_transient_pipeline_unreachable "$raw" || is_transient_busy "$raw"
}

# 0.6以降のbusy応答のうち、busyReason="blocked_by_dialog"（モーダルダイアログによる
# メインスレッドブロック）を明示的に検出する。is_transient_busy はこれも「リトライしてよい
# 一時的失敗」として扱ってしまうため（実際、リトライしても解消せず予算を浪費するだけになる）、
# ダイアログブロックを早期に確定させたい呼び出し元（poll_editor_status_settle等）は、
# is_transient_failure より先にこちらで判定すること。
is_busy_blocked_by_dialog() {
  local raw="$1"
  grep -qE '"busyReason"[[:space:]]*:[[:space:]]*"blocked_by_dialog"' <<<"$raw"
}

# メインスレッド必須コマンドが、処理を始めたあと時間内に終わらなかった失敗かどうか。
# Unity 6000.3 では、モーダルダイアログ中のメインスレッド必須コマンドはこの形（終了コード 14、
# "did not complete within its N s timeout"）で失敗する（実地検証済み、2026-11-13）。"timed out after" は 0.9 以前の文言。
is_main_thread_timeout() {
  local raw="$1"
  grep -qE 'did not complete within|timed out after' <<<"$raw"
}

# モーダルダイアログが原因かもしれないが断定はできないときの案内を、標準エラーに出す。
report_possible_dialog() {
  echo "  ダイアログの可能性があります。Unityエディタにモーダルダイアログが出ていないかをユーザーに確かめてもらってください。" >&2
}

# 前のコマンドが終わっていないため、コマンドが始められないまま時間切れになった失敗かどうか
# （"'<cmd>' did not start within its N s timeout while waiting for another command to finish; it did not run."。
# 実機で、取り消されたテスト実行のコマンドが終わらずに残っている間に観測した。2026-12-19）。
# 前のコマンドがダイアログで止まっている場合にも、まだ実行中の場合にも起きるので、ダイアログとは断定できない。
is_queued_behind_other_command() {
  local raw="$1"
  grep -q 'did not start within' <<<"$raw" && grep -q 'waiting for another command' <<<"$raw"
}

# is_queued_behind_other_command に当たったときの案内を標準エラーに出す。
# 使い方: report_queued_behind_other_command <コマンド名>
report_queued_behind_other_command() {
  local command_label="$1"
  echo "${command_label} は、前のコマンドがまだ終わっていないため始められず、時間切れになりました。" >&2
  echo "  前のコマンドの実行が続いているか、ダイアログの可能性があります（そのコマンドがモーダルダイアログで止まっている）。" >&2
  echo "  Unityエディタにダイアログが出ていないかをユーザーに確かめてもらい、出ていれば閉じてもらう（シーンの保存確認なら Cancel）。" >&2
  echo "  出ていなければ、前のコマンドが終わるまで待ってから実行し直す。" >&2
}

# メインスレッド必須コマンドの失敗が、モーダルダイアログによるメインスレッドブロックかどうかを判別する。
# メインスレッド不要な script recompile_status を1回叩き、応答すれば「Pipelineサーバー自体は生きて
# いてメインスレッドだけが塞がれている」＝ダイアログブロックと判定する（check-editor-ready.sh
# のステップ0で先に実測・確認済みだったロジックを共通化したもの）。
# ただしダイアログと判定するのは、失敗が「始めたが終わらなかった」タイムアウト（is_main_thread_timeout）か、
# サーバーが busy 応答でダイアログを報告した（is_busy_blocked_by_dialog。リトライ予算を使い切ってここに来る）ときだけ。
# Pipeline 側の例外のような即座の失敗でも script recompile_status は応答するので、失敗の理由を見ずに判定すると
# 存在しないダイアログを探させることになる。前のコマンド待ち（is_queued_behind_other_command）も呼び出し元が先に分ける。
# 戻り値: 0=ダイアログブロックと判定（タイムアウトか busy のダイアログ報告で失敗し、script recompile_statusが正常応答した）
#         1=ダイアログとは判定しない（それ以外の失敗、または script recompile_status も失敗＝真のハングの可能性が高い）
#         2=判別できない。script recompile_status 自体が前のコマンドの終了待ちで始められなかった
#           （テストのコマンドが出したダイアログが開いたままのとき、実機でこうなった。2026-12-19）。
#           前のコマンドがダイアログで止まっているか、まだ実行中なので、呼び出し元は report_queued_behind_other_command で案内する
# プローブ自体が「コマンドが見つからない」で失敗した場合は、ダイアログでもハングでもなく版の組み合わせの
# ずれなので、exit_on_version_mismatch で終える（戻らない）。0.9 未満のサーバーでは、同名のフラットな
# コマンドがある `console clear` 等が引数エラーで失敗し、ここで初めて版のずれが分かることがある。
# そのためタイムアウト以外の失敗でもプローブは打つ。
# 使い方: is_blocked_by_dialog <timeout秒> <失敗したコマンドの出力（標準出力＋標準エラー）>
is_blocked_by_dialog() {
  local timeout="$1" failure="${2:-}"
  if run_unity_cmd_capture script recompile_status --json --timeout "$timeout" >/dev/null 2>&1; then
    is_main_thread_timeout "$failure" || is_busy_blocked_by_dialog "$failure" || return 1
    printf '%s' "$UNITY_CMD_OUT" | jq -e '.status | type == "string"' >/dev/null 2>&1
    return
  fi
  if is_command_not_found "$UNITY_CMD_DIAG"; then
    exit_on_version_mismatch 3 "$UNITY_CMD_OUT"
  fi
  if is_queued_behind_other_command "$UNITY_CMD_DIAG"; then
    return 2
  fi
  return 1
}

# `unity cmd` を1回実行し、結果を4つのグローバル変数へ入れる。
#   UNITY_CMD_OUT  … 標準出力のみ（jqでパースするのはこちら）
#   UNITY_CMD_ERR  … 標準エラーのみ（CLI 1.0 では Pipeline 側のエラーの理由がここに平文で出る）
#   UNITY_CMD_DIAG … 標準出力＋標準エラー（is_transient_failure に渡すのはこちら）
#   UNITY_CMD_RC   … `unity cmd` 自体の終了コード（失敗時の診断出力に使う）
# 一時的失敗のメッセージが標準出力・標準エラーのどちらに出るかはCLIの版・失敗種別に依存するため、
# 判定には両方を結合したものを使い、呼び出し元がパースする値は標準出力だけに保つ。
# 戻り値は `unity cmd` 自体の終了コード。
UNITY_CMD_OUT=""
UNITY_CMD_ERR=""
UNITY_CMD_DIAG=""
UNITY_CMD_RC=0
run_unity_cmd_capture() {
  local err_file rc
  err_file="$(mktemp)"
  UNITY_CMD_OUT="$(unity cmd "$@" 2>"$err_file")" && rc=0 || rc=$?
  UNITY_CMD_RC="$rc"
  UNITY_CMD_ERR="$(cat "$err_file")"
  UNITY_CMD_DIAG="${UNITY_CMD_OUT}
${UNITY_CMD_ERR}"
  # 改修前の `raw="$(unity cmd ...)"` という形では標準エラーはそのまま端末へ素通りしていた。
  # ここで握り潰すと、標準出力が空で標準エラーにだけ理由が出る失敗（CLIとサーバーの
  # 版不整合などがこの形になる）で「失敗しました」以外の手がかりが消えるため、素通りさせる。
  cat "$err_file" >&2
  rm -f "$err_file"
  return "$rc"
}

# `unity cmd` が一時的でない理由で失敗したとき、その応答を標準エラーへ出す。
# `--json` を付けた呼び出しは失敗時も理由（`.errors[].message` 等）を標準出力のJSONに載せ、標準エラーは
# 空のことがある。呼び出し元はその標準出力を変数に取り込んだまま捨てるため、ここで出さないと
# 「失敗/タイムアウトしました」以外の手がかりが残らない（実機で、PlayModeのポーリング中に test status が
# 一度だけこの形で失敗し、理由を辿れなかった事例がある）。標準エラーの内容は run_unity_cmd_capture が
# すでに素通りさせているので、ここでは扱わない。
# 使い方: report_unity_cmd_failure <応答（標準出力）> [unity cmd の終了コード]
report_unity_cmd_failure() {
  local out="$1" rc="${2:-}"
  local rc_note=""
  # ダイアログ中でも終了コード 18 ではなく busy で返ることがありうるので、可能性を添える
  if is_busy_after_accept "$out"; then
    report_possible_dialog
  fi
  [ -n "$rc" ] && rc_note="（unity cmd 終了コード ${rc}）"
  if [ -z "$(printf '%s' "$out" | tr -d '[:space:]')" ]; then
    echo "  unity cmd の応答は空でした${rc_note}。応答前のタイムアウト、またはCLI自体の失敗の可能性があります。" >&2
    return 0
  fi
  echo "  unity cmd の応答${rc_note}（先頭40行）:" >&2
  # パイプ（printf … | head）にしない。head が先に終わると書き手が SIGPIPE で落ち、set -e でスクリプトが 141 で終わる。
  head -n 40 <<<"$out" | sed 's/^/    /' >&2
}

# ポーリングループを持たない単発コマンド用。一時的失敗の場合のみ
# 有限のリトライ予算内でリトライし、それ以外の失敗は即座に呼び出し元へ返す。
# 標準出力に生JSONを出す。終了コード:
#   0  成功
#   1  一時的ではない失敗（標準出力をそのまま出す。標準出力が空なら標準エラーを出す。呼び出し元で内容を確認すること）。
#      unity CLI 1.0 は、失敗したテストを含む test status の完了や、自前コマンドの success:false の結果を
#      終了コード 6 で返す。そのときも結果は標準出力に出ているので、呼び出し元は 1 でも中身を読んで判断する
#      （呼び出しは $(...) のサブシェルで行われるため、unity cmd 自体の終了コードは呼び出し元に届かない）
#   2  一時的失敗のままリトライ予算を使い切った（真のハング、またはユーザー操作待ちのダイアログ）
#   3  版の組み合わせのずれ（コマンドまたは引数が見つからない、unity CLI が古い、または Test Framework が無い・古い）。
#      標準出力が空なら標準エラーの理由を出す。exit_on_version_mismatch に渡す
#   4  モーダルダイアログがエディタを塞いでいる（unity CLI の終了コード 18）。リトライしても解消しないので即座に返す
#
# 実行されたかもしれない失敗も再送するので、何度送っても結果が変わらない呼び出し（状態の照会、同じ --request-id での
# 自前コマンドの起動）に使う。
# 使い方: run_unity_cmd_resilient <timeout秒> <リトライ予算秒> <unity cmdへの引数...>
run_unity_cmd_resilient() {
  run_unity_cmd_with_retry 0 "$@"
}

# テストの起動のように、二重に実行させたくないコマンド用。送れていない一時的失敗だけをリトライする。
# 戻り値と出力は run_unity_cmd_resilient の 0〜4 に加えて次の 1 つ:
#   5  実行されたかもしれない失敗（is_maybe_executed_failure）。再試行せずに戻る。応答は標準出力
# 使い方: run_unity_cmd_start <timeout秒> <リトライ予算秒> <unity cmdへの引数...>
run_unity_cmd_start() {
  run_unity_cmd_with_retry 1 "$@"
}

# 上の 2 つの本体。直接は呼ばない。
# 使い方: run_unity_cmd_with_retry <実行されたかもしれない失敗で止まるか 0|1> <timeout秒> <リトライ予算秒> <unity cmdへの引数...>
run_unity_cmd_with_retry() {
  local stop_on_maybe_executed="$1"
  local timeout="$2"
  local retry_budget="$3"
  shift 3

  local retry_interval=1
  local elapsed=0

  while true; do
    if run_unity_cmd_capture "$@" --timeout "$timeout"; then
      echo "$UNITY_CMD_OUT"
      if is_legacy_cli_envelope "$UNITY_CMD_OUT"; then
        return 3
      fi
      return 0
    fi

    if [ "$UNITY_CMD_RC" = "18" ] || grep -qE '"code"[[:space:]]*:[[:space:]]*"EDITOR_BLOCKED_BY_DIALOG"' <<<"$UNITY_CMD_OUT"; then
      echo "$UNITY_CMD_OUT"
      return 4
    fi

    if [ "$UNITY_CMD_RC" = "13" ] || is_command_not_found "$UNITY_CMD_DIAG" || is_test_framework_missing "$UNITY_CMD_DIAG"; then
      if [ -n "$(printf '%s' "$UNITY_CMD_OUT" | tr -d '[:space:]')" ]; then
        echo "$UNITY_CMD_OUT"
      else
        echo "$UNITY_CMD_ERR"
      fi
      return 3
    fi

    if ! is_transient_failure "$UNITY_CMD_DIAG"; then
      # unity CLI 1.0 は Pipeline 側のエラー（一致 0 件・引数の値の誤り等）を標準出力を空にして標準エラーに出すため、
      # 標準出力が空なら標準エラーを返し、呼び出し元が理由を判定・表示できるようにする
      if [ -n "$(printf '%s' "$UNITY_CMD_OUT" | tr -d '[:space:]')" ]; then
        echo "$UNITY_CMD_OUT"
      else
        echo "$UNITY_CMD_ERR"
      fi
      return 1
    fi

    if [ "$stop_on_maybe_executed" = "1" ] && is_maybe_executed_failure "$UNITY_CMD_DIAG"; then
      echo "$UNITY_CMD_DIAG"
      return 5
    fi

    if [ "$elapsed" -ge "$retry_budget" ]; then
      echo "$UNITY_CMD_DIAG"
      return 2
    fi

    sleep "$retry_interval"
    elapsed=$((elapsed + retry_interval))
  done
}

# `unity cmd ... --json` の標準出力から結果を取り出し、整形したJSONとして標準出力へ出す。
# unity CLI 1.0 は結果だけを出す（エンベロープは無い）ので、標準出力全体が JSON のオブジェクトか配列 1 個なら
# それが結果である。CLI 側のエラーのエンベロープは結果ではないので取り出さない。
# 戻り値: 0=取り出せた / 1=取り出せなかった（空・null・スカラー・パース不能・CLI のエラー。何も出力しない）
extract_result_payload() {
  local raw="$1" payload
  is_cli_error_envelope "$raw" && return 1
  payload="$(printf '%s' "$raw" | jq -c -s '
    if length == 1 and (.[0] | type == "object" or type == "array") then .[0] else error("unexpected result shape") end
  ' 2>/dev/null)" || return 1
  [ -n "$payload" ] || return 1
  printf '%s\n' "$payload" | jq .
}

# カンマ区切りの値を、各要素の前後の空白を除き、空の要素を捨てて、カンマで連結し直す。
# 使い方: normalize_csv <カンマ区切りの値>
normalize_csv() {
  printf '%s' "$1" | tr ',' '\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | grep -v '^$' | paste -sd ',' - || true
}

# run-tests-filtered-*.sh の名前付き引数を解析し、次のグローバル変数を設定する。
#   SEL_ASSEMBLY / SEL_EXCLUDE / SEL_INCLUDE_CATEGORY / SEL_EXCLUDE_CATEGORY（カンマ区切りは normalize_csv 済み）
#   SEL_TIMEOUT（既定300。主な用途がアセンブリ規模の実行のため）
#   SEL_POLL_BUDGET（指定が無ければ空。既定はモードで違うので、各スクリプトが決める）
# 未知のオプション・値の欠落は使い方の誤りとして exit 2、絞り込み条件が 1 つも無ければ exit 1、
# 除く名前に引数付きケースの FullName（括弧を含む名前）があれば exit 1（いずれも戻らない）。
# 使い方: parse_filtered_args <スクリプト名> <使い方の文字列> "$@"
parse_filtered_args() {
  local script_name="$1" usage="$2"
  shift 2
  SEL_ASSEMBLY=""
  SEL_EXCLUDE=""
  SEL_INCLUDE_CATEGORY=""
  SEL_EXCLUDE_CATEGORY=""
  SEL_TIMEOUT=300
  SEL_POLL_BUDGET=""

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --assembly|--exclude|--include-category|--exclude-category|--timeout|--poll-budget)
        if [ "$#" -lt 2 ]; then
          echo "${script_name}: $1 に値がありません。" >&2
          echo "使い方: ${usage}" >&2
          exit 2
        fi
        case "$1" in
          --assembly) SEL_ASSEMBLY="$(printf '%s' "$2" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')" ;;
          --exclude) SEL_EXCLUDE="$(normalize_csv "$2")" ;;
          --include-category) SEL_INCLUDE_CATEGORY="$(normalize_csv "$2")" ;;
          --exclude-category) SEL_EXCLUDE_CATEGORY="$(normalize_csv "$2")" ;;
          --timeout) SEL_TIMEOUT="$2" ;;
          --poll-budget) SEL_POLL_BUDGET="$2" ;;
        esac
        shift 2
        ;;
      *)
        echo "${script_name}: 未知の引数です: $1" >&2
        echo "使い方: ${usage}" >&2
        exit 2
        ;;
    esac
  done

  if [ -z "${SEL_ASSEMBLY}${SEL_EXCLUDE}${SEL_INCLUDE_CATEGORY}${SEL_EXCLUDE_CATEGORY}" ]; then
    echo "${script_name}: 絞り込み条件がありません。--assembly / --exclude / --include-category / --exclude-category のいずれかを指定してください。" >&2
    echo "  アセンブリの全件を流すだけなら run-editmode-test.sh / run-playmode-test.sh の assembly 指定を使ってください。" >&2
    exit 1
  fi

  exit_on_parameterized_case_names "$SEL_EXCLUDE" "$script_name"
}

# parse_filtered_args で設定した絞り込み条件の名前が、test list に実在するかを確かめる。
# 綴りを誤った名前で実行すると、除いたつもりのテストが黙って流れる（または含めたつもりで 0 件になる）ため、
# 1 つでも見つからなければ実行せずに止める。照合の規則は Unity 側の照合に合わせる:
#   アセンブリ … 完全一致、大文字小文字を区別しない
#   除く名前   … 基準のアセンブリ内のテストの FullName と完全一致するか、名前の直後が「.」か「(」で続く
#               （クラス・メソッド・名前空間の完全名。「(」は test list が引数付きケースを Method(1,2) の名前で返すため。
#                境界の文字を必須にして、FooTest で FooTestExtra を見つけたことにしない）
#   カテゴリ   … 基準のアセンブリ内のテストの Categories と完全一致（大文字小文字を区別する）
# 見つからない名前を標準エラーに列挙して exit 1、test list の呼び出し自体の失敗は exit 2、版ずれは exit 3（いずれも戻らない）。
# 使い方: exit_on_unknown_selection <EditMode|PlayMode> <timeout秒> <スクリプト名>
exit_on_unknown_selection() {
  local mode="$1" timeout="$2" script_name="$3" raw rc missing

  echo "test list --mode ${mode} で絞り込み条件の名前が実在するかを確認" >&2
  raw="$(run_unity_cmd_resilient "$timeout" 15 test list --mode "$mode" --json)" && rc=0 || rc=$?
  exit_on_version_mismatch "$rc" "$raw"
  if [ "$rc" -ne 0 ]; then
    echo "${script_name}: test list の unity cmd 呼び出し自体が失敗/タイムアウトしました。ハング・タイムアウト時の対応に従ってください。" >&2
    report_unity_cmd_failure "$raw"
    exit 2
  fi

  # unity CLI 1.0 は test list の結果を 1 行 1 テストのストリームで出すので、-s で配列にまとめて読む
  missing="$(printf '%s' "$raw" | jq -r -s \
    --arg assembly "$SEL_ASSEMBLY" \
    --arg excludes "$SEL_EXCLUDE" \
    --arg includeCats "$SEL_INCLUDE_CATEGORY" \
    --arg excludeCats "$SEL_EXCLUDE_CATEGORY" '
    def csv: if . == "" then [] else split(",") end;
    (if all(.[]; type == "object" and has("FullName")) then . else error("unexpected test list shape") end) as $all
    | ($all | if $assembly == "" then . else map(select((.Assembly // "" | ascii_downcase) == ($assembly | ascii_downcase))) end) as $base
    | (if $assembly != "" and ($base | length) == 0 then ["アセンブリ: " + $assembly] else [] end)
      + [($excludes | csv)[] as $n
          | select(($base | map(.FullName) | any(. == $n or startswith($n + ".") or startswith($n + "("))) | not)
          | "除く名前: " + $n]
      + [(($includeCats | csv) + ($excludeCats | csv))[] as $c
          | select(($base | map(.Categories // []) | add // [] | index($c)) == null)
          | "カテゴリ: " + $c]
    | .[]
  ' 2>/dev/null)" || {
    echo "${script_name}: test list の応答を読めませんでした（想定外の形）。" >&2
    report_unity_cmd_failure "$raw"
    exit 3
  }

  if [ -n "$missing" ]; then
    echo "${script_name}: 次の名前が test list（${mode}${SEL_ASSEMBLY:+、アセンブリ ${SEL_ASSEMBLY}}）に見つかりません。綴りを確かめてください。実行はしていません。" >&2
    printf '%s\n' "$missing" | sed 's/^/  /' >&2
    echo "  除く名前はクラスかメソッドの完全名（FullName）で、引数付きのケースはメソッドの完全名で指定します。カテゴリ名は大文字小文字を区別します。" >&2
    exit 1
  fi
}

# Pipeline 本体のテストを `test run --async-tests` で起動し、`test status` をポーリングして結果を確定させる
# （run-editmode-test.sh / run-playmode-test.sh の本体）。unity CLI 1.0 の同期 `test run` は summary の無い
# 結果のストリームしか返さないため、EditMode も PlayMode と同じく test status の 1 オブジェクト
# {status, duration, summary:{total,passed,failed,skipped,inconclusive}, results:[{fullName,status,duration,message,stackTrace}]}
# で結果を読む。確定した test status のオブジェクトを標準出力に出し、戻らずに exit する。
#
# 終了コード:
#   0  結果確定（status=completed、summary あり。PASS/FAIL は問わない。失敗テストを含む完了では unity CLI が
#      終了コード 6 を返すが、結果は標準出力に出ているのでそのまま確定とする）
#   1  指定した filter に一致するテストが無い（標準出力は空。test status が「0 件で完了」を返す。
#      起動時に Pipeline が一致 0 件で拒否した場合も同じ）
#   2  ハング・タイムアウト（ポーリング予算超過、unity cmd 呼び出し自体の失敗、一時的失敗の予算超過）、
#      Unity 側で受理されなかった、summary を持たない終端状態（error / failed / cancelled、取り消しの終了コード 130）、
#      またはモーダルダイアログ（unity CLI の終了コード 18）
#   3  版の組み合わせのずれ、または完了は検知したが結果が信用できない（前回の結果と同一＝stale の疑い、
#      testName の手がかりが結果に無い、summary を取り出せない）
#
# 使い方: run_pipeline_test_async <EditMode|PlayMode> <filter> <filter-type> <timeout秒> <ポーリング予算秒> <スクリプト名>
run_pipeline_test_async() {
  local mode="$1" filter="$2" filter_type="$3" timeout="$4" poll_budget="$5" script_name="$6"
  local poll_interval=3 oneshot_budget=15
  local baseline="" raw rc payload status message elapsed=0 normalized

  echo "[1/4] test status でベースラインを取得（同一filter連続実行時のstale検知用）" >&2
  # 失敗テストを含む完了は終了コード 6 で返るので、終了コードではなく中身で判断する
  run_unity_cmd_capture test status --json --timeout "$timeout" >/dev/null 2>&1 || true
  if payload="$(extract_result_payload "$UNITY_CMD_OUT")"; then
    baseline="$(printf '%s' "$payload" | jq -cS .)"
  else
    echo "  ベースラインを取得できませんでした（セッション内で一度もテストを実行していない場合など正常系の可能性があります）。ベースライン無しで続行します。" >&2
  fi

  echo "[2/4] test run --mode ${mode} --filter ${filter} --filter-type ${filter_type} --async-tests" >&2
  raw="$(run_unity_cmd_resilient "$timeout" "$oneshot_budget" test run --mode "$mode" --filter "$filter" --filter-type "$filter_type" --async-tests --json)" && rc=0 || rc=$?
  exit_on_version_mismatch "$rc" "$raw"
  case "$rc" in
    0) ;;  # 受理（unity CLI 1.0 は受理時に何も出力しない）
    4)
      echo "${script_name}: モーダルダイアログがエディタを塞いでいます（unity CLI がダイアログを報告しました。ハングではありません）。Unityエディタを確認し、開いているダイアログを閉じてもらってください。" >&2
      report_unity_cmd_failure "$raw"
      exit 2
      ;;
    1)
      if grep -qE "No [A-Za-z]+ tests matched" <<<"$raw"; then
        echo "${script_name}: 指定した filter に一致するテストがありません（filter=${filter}、filter-type=${filter_type}）。実行はしていません。" >&2
        printf '%s\n' "$raw" | sed 's/^/  /' >&2
        exit 1
      fi
      echo "${script_name}: test run がUnity側で受理されませんでした。" >&2
      report_unity_cmd_failure "$raw"
      exit 2
      ;;
    *)
      echo "${script_name}: test run のunity cmd呼び出し自体が失敗/タイムアウトしました（一時的なドメインリロード切断のリトライ予算超過を含む）。ハング・タイムアウト時の対応に従ってください。" >&2
      report_unity_cmd_failure "$raw"
      exit 2
      ;;
  esac

  echo "[3/4] test status をポーリング（予算 ${poll_budget}秒）" >&2
  status=""
  payload=""
  # 起動後に、ベースラインと異なる応答（running 等）を一度でも観測したか。観測した後の完了は、前回と同一でも
  # 今回の実行の結果とみなす（全件スキップ等で duration まで前回と同じになる実行を stale と誤判定しないため）
  local seen_change=0 zero_same_polls=0
  while [ "$elapsed" -lt "$poll_budget" ]; do
    run_unity_cmd_capture test status --json --timeout "$timeout" >/dev/null 2>&1 && rc=0 || rc=$?
    # 終了コード 6 = 失敗テストを含む完了、2 = 一致 0 件の完了（"No selected tests found."）、130 = 取り消し。
    # どれも結果は標準出力に出ているので、まず中身を読む
    if [ "$rc" -eq 0 ] || [ "$rc" -eq 6 ] || [ "$rc" -eq 2 ] || [ "$rc" -eq 130 ]; then
      if payload="$(extract_result_payload "$UNITY_CMD_OUT")"; then
        status="$(printf '%s' "$payload" | jq -r 'if type == "object" then (.status // empty) else empty end' 2>/dev/null || true)"
        normalized="$(printf '%s' "$payload" | jq -cS .)"
        if [ -z "$baseline" ] || [ "$normalized" != "$baseline" ]; then
          seen_change=1
        fi
        case "$status" in
          completed)
            # 前回と同一で、まだ変化を観測していない = test run 発行前の古い結果を読んでいる可能性がある
            if [ "$seen_change" -eq 0 ]; then
              # 一致 0 件の完了（--async-tests の起動は受理され、test status が「0 件で完了」を終了コード 2 で返す。
              # 実地検証済み、2026-11-13）が前回と同一のとき、同じ filter で続けて 0 件になったのか、直した filter の
              # 実行がまだ反映されていないのかを区別できないので、2 回のポーリングだけ待ってから 0 件と確定する
              if printf '%s' "$payload" | jq -e '.summary.total == 0' >/dev/null 2>&1; then
                zero_same_polls=$((zero_same_polls + 1))
                if [ "$zero_same_polls" -ge 3 ]; then
                  echo "${script_name}: 指定した filter に一致するテストがありません（filter=${filter}、filter-type=${filter_type}）。" >&2
                  [ -n "$UNITY_CMD_ERR" ] && printf '%s\n' "$UNITY_CMD_ERR" | sed 's/^/  /' >&2
                  exit 1
                fi
              fi
              # 0 件以外は完了とみなさず待つ（予算内に新しい結果へ更新されれば抜ける。更新されなければ下の比較で exit 3）
            elif printf '%s' "$payload" | jq -e '.summary.total == 0' >/dev/null 2>&1; then
              echo "${script_name}: 指定した filter に一致するテストがありません（filter=${filter}、filter-type=${filter_type}）。" >&2
              [ -n "$UNITY_CMD_ERR" ] && printf '%s\n' "$UNITY_CMD_ERR" | sed 's/^/  /' >&2
              exit 1
            else
              break
            fi
            ;;
          error|failed|cancelled)
            message="$(printf '%s' "$payload" | jq -r '.message // .error // empty' 2>/dev/null || true)"
            echo "${script_name}: test status が結果を持たない終端状態（status=${status}${message:+、${message}}）になりました。ハング・タイムアウト時の対応に従ってください。" >&2
            printf '%s\n' "$payload"
            exit 2
            ;;
        esac
        if [ "$rc" -eq 130 ]; then
          echo "${script_name}: テスト実行が取り消されました（unity CLI の終了コード 130）。" >&2
          printf '%s\n' "$payload"
          exit 2
        fi
      elif [ "$rc" -ne 0 ] && ! is_transient_failure "$UNITY_CMD_DIAG"; then
        echo "${script_name}: test status が失敗しました。ハング・タイムアウト時の対応に従ってください。" >&2
        report_unity_cmd_failure "${UNITY_CMD_OUT:-$UNITY_CMD_ERR}" "$UNITY_CMD_RC"
        exit 2
      fi
      # 終了コード 0 で中身を読めない応答（空・途中で切れた JSON）は、ドメインリロード直前の書きかけとみなして待つ
    elif [ "$rc" -eq 18 ]; then
      echo "${script_name}: モーダルダイアログがエディタを塞いでいます（unity CLI の終了コード 18。ハングではありません）。Unityエディタを確認し、開いているダイアログを閉じてもらってください。" >&2
      exit 2
    elif [ "$rc" -eq 13 ] || is_command_not_found "$UNITY_CMD_DIAG"; then
      exit_on_version_mismatch 3 "${UNITY_CMD_OUT:-$UNITY_CMD_ERR}"
    elif ! is_transient_failure "$UNITY_CMD_DIAG"; then
      echo "${script_name}: test status が失敗/タイムアウトしました。ハング・タイムアウト時の対応に従ってください。" >&2
      report_unity_cmd_failure "${UNITY_CMD_OUT:-$UNITY_CMD_ERR}" "$UNITY_CMD_RC"
      exit 2
    fi
    # PlayMode 突入直後などのドメインリロードによる一時的な切断・busy は、予算内で待ち続ける
    sleep "$poll_interval"
    elapsed=$((elapsed + poll_interval))
  done

  if [ "$status" != "completed" ]; then
    echo "${script_name}: test status が${poll_budget}秒以内に完了状態になりませんでした（最終状態: ${status:-不明}）。ハング・タイムアウト時の対応に従ってください。" >&2
    exit 2
  fi

  echo "[4/4] 結果の整合性チェック（ベースライン比較・filter文字列の手がかり確認）" >&2
  if [ "$seen_change" -eq 0 ]; then
    echo "${script_name}: test status の結果が test run 発行前のベースラインと完全一致しました。新しい実行結果を確認できませんでした（同一filter連続実行時のstale結果の疑い）。" >&2
    echo "  Unityコンソールログで InvalidOperationException(TestResultCollector.RunFinished) の有無を確認してください。" >&2
    printf '%s\n' "$payload"
    exit 3
  fi

  # filter 文字列の手がかり確認は testName のときだけ行う。test status の結果には filter 自体が含まれず、
  # results[].fullName（名前空間.クラス.メソッド）しか手がかりが無い。assembly 指定ではアセンブリ名と名前空間が
  # 一致しないプロジェクトで必ず不一致になり、category 指定ではカテゴリ名が結果に出ないため、どちらも正常な結果を
  # 誤って exit 3 にしてしまう（別プロジェクトでのアセンブリ全体実行で、件数・集計とも正しいのに exit 3 になる事例を確認した）。
  # testName の照合は Unity 側が大文字小文字を区別しない部分一致なので、こちらも -i で揃える。
  if [ "$filter_type" = "testName" ]; then
    # パイプ（printf … | grep -q）にしない。grep が先に終わると書き手が SIGPIPE で落ち、pipefail で「見つからない」と読まれる。
    if ! grep -qiF "$filter" <<<"$payload"; then
      echo "${script_name}: test status の結果に指定filter「${filter}」の手がかりが見当たりません（異なるfilterへの取り違えの疑い）。" >&2
      echo "  Unityコンソールログで InvalidOperationException(TestResultCollector.RunFinished) の有無を確認してください。" >&2
      printf '%s\n' "$payload"
      exit 3
    fi
  else
    echo "  filter-type=${filter_type} は結果に filter 文字列が現れないため、手がかり確認を省略します（ベースライン比較のみ）。" >&2
  fi

  if ! printf '%s' "$payload" | jq -e '(.summary | type) == "object" and (.results | type) == "array"' >/dev/null 2>&1; then
    echo "${script_name}: test status の結果から summary / results を取り出せませんでした（想定外の形）。" >&2
    printf '%s\n' "$payload"
    exit 3
  fi

  printf '%s\n' "$payload"
  exit 0
}

# ---- 残っているテスト実行の確認と取り消し ----

# ポーリングの間隔だけ眠る。短い実行をすぐ拾えるよう、開始から 10 秒までは 1 秒、以後は 3 秒にする。
# 使い方: poll_sleep <開始時の SECONDS>
poll_sleep() {
  if [ $((SECONDS - $1)) -lt 10 ]; then
    sleep 1
  else
    sleep 3
  fi
}

# JSON オブジェクトの最上位の値を 1 つ、文字列で標準出力に出す。無い・null・false・オブジェクトでないときは何も出さない。
# 使い方: json_field <JSON> <キー>
json_field() {
  printf '%s' "$1" | jq -r --arg key "$2" 'if type == "object" then (.[$key] // empty) else empty end' 2>/dev/null || true
}

# 1 回の応答待ちに使う秒数を標準出力に出す。期限までの残り秒数で、<上限秒> を超えない。期限を過ぎていても 1 秒は待つ。
# 使い方: call_timeout_until <期限（SECONDS の値）> <上限秒>
call_timeout_until() {
  local remaining=$(($1 - SECONDS))
  [ "$remaining" -le "$2" ] || remaining="$2"
  [ "$remaining" -ge 1 ] || remaining=1
  echo "$remaining"
}

# テスト実行の状態を読み、次の 2 つに入れる。
#   TEST_RUN_STATUS       … 指定した側（own = 自前コマンド、pipeline = 本体の test run）の status
#   TEST_FRAMEWORK_ACTIVE … Test Framework の実行が、起動元を問わず残っていれば true（取り消し後の後片付けを含む）。
#                           batch_test_status だけが返す値なので、本体の側を調べるときも読む
# batch_test_status が無い・frameworkActive を返さない版では、TEST_FRAMEWORK_ACTIVE を false とする。
# 戻り値: 0=読めた / 1=読めなかった項目がある（その項目は空・false。最後の応答は UNITY_CMD_* に残る）
# 使い方: read_test_run_state <own|pipeline> <期限（SECONDS の値）> <1 回の応答待ちの上限秒>
TEST_RUN_STATUS=""
TEST_FRAMEWORK_ACTIVE=false
read_test_run_state() {
  local side="$1" deadline="$2" max_timeout="$3" payload own_status=""
  TEST_RUN_STATUS=""
  TEST_FRAMEWORK_ACTIVE=false
  if [ "$side" = "pipeline" ]; then
    run_unity_cmd_capture test status --json --timeout "$(call_timeout_until "$deadline" "$max_timeout")" >/dev/null 2>&1 || true
    payload="$(extract_result_payload "$UNITY_CMD_OUT")" || return 1
    TEST_RUN_STATUS="$(json_field "$payload" status)"
  fi

  run_unity_cmd_capture wr.testrunner batch_test_status --json --timeout "$(call_timeout_until "$deadline" "$max_timeout")" >/dev/null 2>&1 || true
  if payload="$(extract_result_payload "$UNITY_CMD_OUT")"; then
    own_status="$(json_field "$payload" status)"
    [ "$(json_field "$payload" frameworkActive)" = "true" ] && TEST_FRAMEWORK_ACTIVE=true
  elif [ "$side" = "own" ] || ! { [ "$UNITY_CMD_RC" -eq 13 ] || is_command_not_found "$UNITY_CMD_DIAG"; }; then
    return 1
  fi
  if [ "$side" = "own" ]; then
    TEST_RUN_STATUS="$own_status"
  fi
  return 0
}

# 取り消しのコマンドを 1 つ送る。
# 戻り値: 0=届いた（コマンドが無い版を含む。送り直しても変わらないため） / 1=届いたか分からない（切断・時間切れなど）
# 使い方: send_cancel_command <期限（SECONDS の値）> <応答待ちの上限秒> <コマンド...>
send_cancel_command() {
  local deadline="$1" max_timeout="$2"
  shift 2
  run_unity_cmd_capture "$@" --json --timeout "$(call_timeout_until "$deadline" "$max_timeout")" >/dev/null 2>&1 || true
  extract_result_payload "$UNITY_CMD_OUT" >/dev/null && return 0
  [ "$UNITY_CMD_RC" -eq 13 ] || is_command_not_found "$UNITY_CMD_DIAG"
}

# 指定した側のテスト実行が残っていれば取り消し、Test Framework の後片付けが終わるまで待つ（確認を含めて最大 15 秒）。
# 後片付けの途中で次の実行を始めると、一時シーンの保存確認ダイアログで Editor が止まることがあるため、
# テストを起動する前に own と pipeline の両方について呼ぶ。止められなければ exit 2 する（戻らない）。
# 残っていない・最初の確認で状態を読めない・コマンドが無いときは何もせずに戻る（問題があれば、後の起動が同じ理由で失敗する）。
# 使い方: cancel_running_tests <own|pipeline> <timeout秒> <スクリプト名>
cancel_running_tests() {
  local side="$1" timeout="$2" script_name="$3"
  local wait_budget=15 started=$SECONDS deadline cancel_delivered=0 read_failed failure=""
  deadline=$((started + wait_budget))

  read_test_run_state "$side" "$deadline" "$timeout" || true
  if [ "$TEST_RUN_STATUS" = "running" ]; then
    echo "前のテスト実行が残っているため、取り消してから始めます（最大 ${wait_budget}秒待ちます）。" >&2
  elif [ "$TEST_FRAMEWORK_ACTIVE" = "true" ]; then
    # 前の実行が完了した直後の後片付けでもここに来る
    echo "前のテスト実行の後片付けを待っています（実行が残っていれば取り消します。最大 ${wait_budget}秒待ちます）。" >&2
  else
    return 0
  fi

  while true; do
    # 取り消しは切断で失われることがあるので、まだ running なら送り直す。frameworkActive だけが残っているときは、
    # 届いた後の後片付けの最中なので、届いたか分からない場合だけ送り直す
    if [ "$TEST_RUN_STATUS" = "running" ] || { [ "$TEST_FRAMEWORK_ACTIVE" = "true" ] && [ "$cancel_delivered" -eq 0 ]; }; then
      cancel_delivered=1
      if [ "$TEST_RUN_STATUS" = "running" ]; then
        if [ "$side" = "own" ]; then
          send_cancel_command "$deadline" "$timeout" wr.testrunner batch_cancel_tests || cancel_delivered=0
        else
          send_cancel_command "$deadline" "$timeout" test cancel || cancel_delivered=0
        fi
      else
        # どちらの側の実行が残っているのか分からない（本体は、ドメインリロードで応答を失った実行を error と答えたまま
        # 残すことがある）。片方の取り消しだけを送って待つと、もう片方の実行が残ったまま時間切れになるので、両方へ送る。
        # 残っていない側への取り消しは、実行には影響しない
        send_cancel_command "$deadline" "$timeout" wr.testrunner batch_cancel_tests || cancel_delivered=0
        send_cancel_command "$deadline" "$timeout" test cancel || cancel_delivered=0
      fi
    fi

    # PlayMode を抜けるときのドメインリロードで読めないことがある。読めない間は、止まったとはみなさない
    read_failed=0
    read_test_run_state "$side" "$deadline" "$timeout" || read_failed=1
    if [ "$read_failed" -eq 0 ] && [ "$TEST_RUN_STATUS" != "running" ] && [ "$TEST_FRAMEWORK_ACTIVE" != "true" ]; then
      return 0
    fi
    [ "$SECONDS" -lt "$deadline" ] || break
    poll_sleep "$started"
  done

  if [ "$read_failed" -eq 1 ]; then
    failure="${UNITY_CMD_OUT:-$UNITY_CMD_ERR}"
    echo "${script_name}: 前のテスト実行が止まったかどうかを ${wait_budget}秒以内に確かめられませんでした。新しい実行は始めていません。ハング・タイムアウト時の対応に従ってください。" >&2
    report_unity_cmd_failure "$failure" "$UNITY_CMD_RC"
  else
    echo "${script_name}: 前のテスト実行が ${wait_budget}秒以内に止まりませんでした。新しい実行は始めていません。ハング・タイムアウト時の対応に従ってください。" >&2
    echo "  Test Runner ウィンドウから始めた実行はここからは取り消せません。終わるのを待つか、ウィンドウで取り消してもらってください。" >&2
  fi
  # この形の busy では report_unity_cmd_failure が同じ案内を出している
  if ! is_busy_after_accept "$failure"; then
    report_possible_dialog
  fi
  exit 2
}

# ---- 自前コマンド（wr.testrunner）によるテスト実行 ----
# 起動コマンドは両モードとも running だけを返し、結果は wr.testrunner batch_test_status が返す。
#   {status, requestId, mode, filterApplied, frameworkActive, duration, summary:{total,passed,failed,skipped,inconclusive},
#    results:[{fullName,status,duration,message,stackTrace}]}
# requestId は起動のときに渡した --request-id の値で、今回の実行の結果かどうかはこれで見分ける。
# success:false のとき unity CLI は終了コード 6 を返すが、結果は標準出力に出ているので中身で判断する。

# 自前の起動コマンドを 1 回（一時的失敗の間は同じ引数で繰り返し）呼び、受理されたかを確かめる。
# Unity 側は受け付け済みの request-id では新しい実行を始めないので、どの一時的失敗でもそのまま送り直してよい。
# 戻り値: 0=受理された / 1=前の実行が残っているため断られた（PREVIOUS_RUN_ACTIVE。待ってから送り直せる）
# それ以外は exit する（戻らない）:
#   1 … 未保存の変更・Prefab Mode のため実行していない（UNSAVED_CHANGES）
#   2 … 呼び出し自体の失敗、Unity 側で受理されなかった、ダイアログ
#   3 … 版のずれ、想定外の形
# 使い方: start_own_test <スクリプト名> <timeout秒> <コマンド名> <コマンドの引数...>
start_own_test() {
  local script_name="$1" timeout="$2" command_label="wr.testrunner $3"
  local retry_budget=15 raw rc payload error_code error_message
  shift 2

  raw="$(run_unity_cmd_resilient "$timeout" "$retry_budget" wr.testrunner "$@" --json)" && rc=0 || rc=$?
  exit_on_version_mismatch "$rc" "$raw"
  if [ "$rc" -eq 4 ]; then
    echo "${script_name}: モーダルダイアログがエディタを塞いでいます（unity CLI がダイアログを報告しました。ハングではありません）。Unityエディタを確認し、開いているダイアログを閉じてもらってください。" >&2
    report_unity_cmd_failure "$raw"
    exit 2
  fi

  if ! payload="$(extract_result_payload "$raw")"; then
    if [ "$rc" -eq 0 ]; then
      echo "${script_name}: ${command_label} の応答を読めませんでした（想定外の形）。" >&2
      report_unity_cmd_failure "$raw"
      exit 3
    fi
    if is_queued_behind_other_command "$raw"; then
      echo "${script_name}: テストを起動できませんでした。ハング・タイムアウト時の対応に従ってください。" >&2
      report_queued_behind_other_command "$command_label"
      exit 2
    fi
    # Unity が受け取った後に失敗した可能性があるので、受理されなかったとも、実行されていないとも言い切らない
    echo "${script_name}: ${command_label} の unity cmd 呼び出しが失敗/タイムアウトしました（一時的な切断のリトライ予算超過を含む）。起動が Unity に届き、テストが実行されている可能性があります。ハング・タイムアウト時の対応に従ってください。" >&2
    if is_main_thread_timeout "$raw"; then
      report_possible_dialog
    fi
    report_unity_cmd_failure "$raw"
    exit 2
  fi

  if is_legacy_upm_payload "$payload"; then
    exit_on_version_mismatch 3 "$payload"
  fi
  if [ "$(json_field "$payload" success)" = "true" ]; then
    return 0
  fi

  error_code="$(json_field "$payload" errorCode)"
  error_message="$(json_field "$payload" error)"
  case "$error_code" in
    PREVIOUS_RUN_ACTIVE)
      echo "${command_label} は、前のテスト実行が終わっていないため始められませんでした: ${error_message}" >&2
      return 1
      ;;
    UNSAVED_CHANGES)
      echo "${script_name}: ${error_message:-未保存の変更があるため、テストを実行していません。}" >&2
      exit 1
      ;;
  esac
  echo "${script_name}: ${command_label} がUnity側で受理されませんでした（success が true ではありません）: ${error_message:-(no error message)}" >&2
  exit 2
}

# batch_test_status を予算まで読み、今回の実行の結果を OWN_TEST_RESULT に入れて戻る。結果を得られなければ exit する（戻らない）:
#   2 … 予算超過、結果を持たない終端状態（error / cancelled / failed）、一時的でない失敗、ダイアログ
#   3 … 別の実行の状態を読んでいる（requestId が違う・無い）、結果が想定外の形、版のずれ
# 予算は眠った回数ではなく経過時間で測る。応答に時間がかかると、回数では予算を大きく超えるため。
# 予算を使い切った後にも 1 回だけ読む。最後に眠っている間に終わった実行（Unity 側の時間切れを含む）を取りこぼさないため。
# 使い方: wait_own_test_result <スクリプト名> <ポーリング予算秒> <request-id>
OWN_TEST_RESULT=""
wait_own_test_result() {
  local script_name="$1" poll_budget="$2" request_id="$3"
  local status_label="wr.testrunner batch_test_status"
  local started=$SECONDS call_timeout is_last_read=0 rc payload status="" status_id message last_failure=""

  while true; do
    call_timeout=$((poll_budget - (SECONDS - started)))
    if [ "$call_timeout" -le 0 ]; then
      # 予算はもう使い切っているので、最後の 1 回は短く切り上げる
      is_last_read=1
      call_timeout=2
    else
      # 1 回の応答待ちは残りの予算までにする。短すぎて正常な応答を切らないよう 5 秒、照会としての上限は 30 秒
      [ "$call_timeout" -ge 5 ] || call_timeout=5
      [ "$call_timeout" -le 30 ] || call_timeout=30
    fi

    last_failure=""
    run_unity_cmd_capture wr.testrunner batch_test_status --json --timeout "$call_timeout" >/dev/null 2>&1 && rc=0 || rc=$?
    if payload="$(extract_result_payload "$UNITY_CMD_OUT")"; then
      if is_legacy_upm_payload "$payload"; then
        exit_on_version_mismatch 3 "$payload"
      fi
      status="$(json_field "$payload" status)"
      status_id="$(json_field "$payload" requestId)"
      if [ "$status_id" != "$request_id" ] && { [ -n "$status_id" ] || [ "$status" = "completed" ]; }; then
        echo "${script_name}: ${status_label} の requestId（${status_id:-なし}）が、起動に渡した request-id（${request_id}）と一致しません。別の実行の状態を読んでいるため、結果として扱いません。" >&2
        printf '%s\n' "$payload"
        exit 3
      fi
      case "$status" in
        completed)
          if ! printf '%s' "$payload" | jq -e '(.summary | type) == "object" and (.results | type) == "array"' >/dev/null 2>&1; then
            echo "${script_name}: ${status_label} の結果から summary / results を取り出せませんでした（想定外の形）。" >&2
            printf '%s\n' "$payload"
            exit 3
          fi
          OWN_TEST_RESULT="$payload"
          return 0
          ;;
        error|cancelled|failed)
          message="$(json_field "$payload" message)"
          echo "${script_name}: テスト実行が結果を持たない終端状態（status=${status}）になりました${message:+: ${message}}" >&2
          echo "  ハング・タイムアウト時の対応に従ってください。" >&2
          printf '%s\n' "$payload"
          exit 2
          ;;
      esac
      # running・no_tests・malformed（ステータスファイルの書き込み途中）は待つ
    elif [ "$rc" -eq 18 ]; then
      echo "${script_name}: モーダルダイアログがエディタを塞いでいます（unity CLI の終了コード 18。ハングではありません）。Unityエディタを確認し、開いているダイアログを閉じてもらってください。" >&2
      exit 2
    elif [ "$rc" -eq 13 ] || is_command_not_found "$UNITY_CMD_DIAG"; then
      exit_on_version_mismatch 3 "${UNITY_CMD_OUT:-$UNITY_CMD_ERR}"
    elif [ "$rc" -ne 0 ]; then
      last_failure="${UNITY_CMD_OUT:-$UNITY_CMD_ERR}"
      # 応答待ちの上限はこの関数が短く決めたものなので、その時間切れは失敗とせず、次の読み取りに任せる
      if ! is_transient_failure "$UNITY_CMD_DIAG" && ! is_main_thread_timeout "$UNITY_CMD_DIAG"; then
        echo "${script_name}: ${status_label} が失敗しました。ハング・タイムアウト時の対応に従ってください。" >&2
        report_unity_cmd_failure "$last_failure" "$rc"
        exit 2
      fi
    fi
    # PlayMode 突入直後などのドメインリロードによる一時的な切断・busy、中身を読めない応答は、予算内で待ち続ける
    [ "$is_last_read" -eq 0 ] || break
    poll_sleep "$started"
  done

  echo "${script_name}: テスト実行が${poll_budget}秒以内に完了状態になりませんでした（最終状態: ${status:-不明}）。ハング・タイムアウト時の対応に従ってください。" >&2
  if [ -n "$last_failure" ]; then
    report_unity_cmd_failure "$last_failure" "$rc"
  fi
  exit 2
}

# 秒数の引数が正の整数かを確かめ、10 進数として読み直した値を標準出力に出す（090 → 90。0 で始まる値を
# そのまま算術式に渡すと 8 進数の誤りになる）。正の整数でなければ理由を標準エラーに出して 1 を返す。
# 使い方: parse_positive_seconds <スクリプト名> <引数の説明> <値>
parse_positive_seconds() {
  # 桁数の上限は、算術式で桁あふれさせないため
  if ! [[ $3 =~ ^0*[1-9][0-9]{0,8}$ ]]; then
    echo "$1: $2 には秒数を正の整数で指定してください（指定された値: $3）。テストは実行していません。" >&2
    return 1
  fi
  echo $((10#$3))
}

# 自前コマンドでテストを実行し、結果（batch_test_status のオブジェクト）を標準出力に出して exit する（戻らない）。
# 残っている実行の取り消し → 起動 → requestId で照合しながらのポーリング → 見つからない名前の案内、の順に行う。
# 終了コード:
#   0  結果確定（PASS/FAIL は問わない。0 件・見つからない名前は標準エラーに出す）
#   1  未保存の変更があるシーン・開いている Prefab Mode があるため、実行していない
#   2  ハング・タイムアウト、Unity 側で受理されなかった、結果を持たない終端状態、前の実行を止められない、ダイアログ、
#      秒数が正の整数でない（使い方の誤り。実行していない）
#   3  版の組み合わせのずれ、別の実行の結果を読んでいる、応答が想定外の形
# 使い方: run_own_test_async <スクリプト名> <コマンド名> <timeout秒> <ポーリング予算秒> <0件のときの説明> \
#           <確かめる名前のCSV。無ければ空> <コマンドの引数...>
run_own_test_async() {
  local script_name="$1" command_name="$2" timeout="$3" poll_budget="$4" zero_note="$5" expected_names="$6"
  local request_id missing
  shift 6

  # 起動した後に秒数の誤りで止まると、テストだけが残る。何も始めないうちに確かめる
  timeout="$(parse_positive_seconds "$script_name" timeout "$timeout")" || exit 2
  poll_budget="$(parse_positive_seconds "$script_name" ポーリング予算 "$poll_budget")" || exit 2

  echo "[1/3] 残っているテスト実行を確認" >&2
  cancel_running_tests own "$timeout" "$script_name"
  cancel_running_tests pipeline "$timeout" "$script_name"

  # 送り直しのときも作り直さない。別の id で送ると、応答だけが失われた起動と合わせて二重に実行される
  request_id="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
  echo "[2/3] wr.testrunner ${command_name} を起動（request-id ${request_id}）" >&2
  if ! start_own_test "$script_name" "$timeout" "$command_name" "$@" --request-id "$request_id"; then
    cancel_running_tests own "$timeout" "$script_name"
    cancel_running_tests pipeline "$timeout" "$script_name"
    if ! start_own_test "$script_name" "$timeout" "$command_name" "$@" --request-id "$request_id"; then
      echo "${script_name}: 前のテスト実行が終わらないため、テストを実行していません。ハング・タイムアウト時の対応に従ってください。" >&2
      exit 2
    fi
  fi

  echo "[3/3] wr.testrunner batch_test_status をポーリング（予算 ${poll_budget}秒）" >&2
  wait_own_test_result "$script_name" "$poll_budget" "$request_id"

  if printf '%s' "$OWN_TEST_RESULT" | jq -e '.summary.total == 0' >/dev/null 2>&1; then
    echo "$zero_note" >&2
  fi
  # 名前の直後に続いてよいのは「(」（引数付きのケース・フィクスチャ）と「.」（クラスの中のテスト）だけ。
  # 境界を決めないと、名前の先頭が同じだけの別のテストを見つけたことにしてしまう
  missing="$(printf '%s' "$OWN_TEST_RESULT" | jq -r --arg names "$(normalize_csv "$expected_names")" '
    [.results[] | .fullName? // "" | tostring] as $found
    | $names | split(",")[] as $name
    | select(any($found[]; . == $name or startswith($name + "(") or startswith($name + ".")) | not)
    | $name
  ')"
  if [ -n "$missing" ]; then
    echo "指定した完全名のうち、次の名前が結果に見つかりません（実行されていません）。名前の綴りとモードを確かめてください。" >&2
    sed 's/^/  /' <<<"$missing" >&2
  fi

  printf '%s\n' "$OWN_TEST_RESULT"
  exit 0
}
