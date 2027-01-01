#!/usr/bin/env bash
#
# unity-cli-test-runner スキルの通常の手順を 1 コマンドにまとめる。
# 前の実行が残っていないかの確認 → エディタの確認 → コンパイルの確定 → 未保存の変更の確認 → テスト名と Mode の確定 →
# 前の実行の確認をもう一度 → 実行 → 要約、を順に行い、問題があればその段階で止まる。各段階の中身は既存のスクリプトで、ここは順番・時間の配分・出力だけを受け持つ。
# 判断に迷う状況（名前が見つからない・複数に当たる・Mode が決まらない）では、1 件も流さずに止まる。
# 前の実行が残っているときも、取り消さずに止まる。続きを待つつもりで元のコマンドを打ち直しただけで、長いテストを失わないため。
# 起動の直前にも確かめるのは、コンパイルなどの間に、ほかの利用者の実行が始まることがあるため。
#
# 使い方:
#   run-tests.sh <名前>... [--mode EditMode|PlayMode] [--timeout <秒>] [--wait <秒>] [--compile-budget <秒>]
#   run-tests.sh [--assembly <名前>] [--exclude <CSV>] [--include-category <CSV>] [--exclude-category <CSV>] [--mode ...] [...]
#   run-tests.sh --resume <id> [--wait <秒>]
#   3 つの形は混ぜられない。前の 2 つには --replace <id> を足せる。
#   同じオプションは 1 回だけ指定できる（2 つ目で黙って上書きすると、除いたつもりのテストが流れるため）
#   <名前>              クラスかメソッドの名前。完全名でなくても、末尾の一致（FooTest、FooTest.Run）が 1 つに決まればよい。
#                       クラスの指定に、入れ子のクラス（Ns.Outer+Inner）は含まない。あれば NOTE で知らせる
#   --assembly など     run-tests-filtered-*.sh と同じ意味（完全一致）。少なくとも 1 つ指定する
#   --mode              依頼に Mode が書かれているときに渡す。実際と違えば実行しない
#   --wait              開始から戻るまでの目安の秒数（既定 540。Bash の上限 600 秒に余裕を持たせた値）。
#                       短くしても、テストの終わりを待つポーリングの予算は 10 秒より短くならない
#   --timeout           EditMode のテストを Unity 側で打ち切る秒数（既定 300）。PlayMode では使わない
#   --compile-budget    ensure-compile-clean.sh に渡すポーリング予算の秒数（既定 60）。全体ではこの 3 倍あまりかかることが
#                       あるので、--wait の残りの 3 分の 1 までに切り詰める。ただし 30 より短くはしない
#   --replace           残っている実行の id が <id> と一致するときだけ、取り消してから始める。自分が始めた実行か、
#                       止めてよいと分かっている実行にだけ使う。何も残っていなければ、付けていないのと同じ
#   --resume            すでに始まっている <id> の実行の続きを待ち、結果を要約する。起動も取り消しもしない
#
# 出力（標準出力は、報告にそのまま貼れる行だけにする。成功した段階は標準エラーにも何も出さない）:
#   MODE <EditMode|PlayMode>             確定した Mode
#   NOTE <補足>                          引数付きケースの拡大、打ち切りの切り詰め、0 件、結果に無い名前、流していない対象、
#                                        含まない入れ子のクラス、FAIL の行のうち失敗ではない件数、前の実行を確かめられなかったこと、
#                                        ダイアログの可能性（RUNNING と一緒に出る。断定ではない）など
#   SUMMARY / FAIL / MISMATCH / SOURCE   summarize-test-result.sh の出力のまま。SOURCE のファイルは消さずに残す。
#                                        FAIL は合格以外のテスト（Skipped・Inconclusive を含む）で、失敗の数は SUMMARY の failed
#   STOP <段階> exit=<n>                 止まった段階（previous-run・editor・compile・unsaved・resolve・run。--resume では run だけ）。
#                                        続けて、その段階の標準エラーと標準出力
#   RESOLVED <名前...>                   名前の問題で止まったときの、解決できた名前（空白などを含む名前は引用符で囲む）
#   RUNNING id=<id>                      実行中のテストの id。STOP previous-run の後ろでは、残っている前の実行の id
#   NEXT <コマンド>                      続きを待つコマンド（終了コード 5 のとき）。絶対パス付きで、そのまま実行できる
#   実行の段階の標準エラーは、そのまま標準エラーにも流す
#
# 前提: `unity`（Pipelineサーバー経由で起動中エディタに接続するCLI。1.4.0 以降）と `jq` がPATH上にあること。
#
# 終了コード（途中の段階の終了コードは、そのままこのスクリプトの終了コードになる）:
#   0  結果確定（PASS/FAILは問わない）
#   1  テストを 1 件も流していない。コンパイルエラー、未保存の変更、名前の問題、残っている前の実行、
#      時間の残りが足りないなど、片付ければ流せるもの
#      （EditMode の結果が出た後に PlayMode が止まった場合は、EditMode の結果を出したうえで、PlayMode 側の終了コードになる）
#   2  使い方の誤り、ハング・タイムアウト、結果を持たない終わり方。--replace で取り消した実行が止まらない、
#      --resume の実行の記録が Unity 側に無い場合も含む
#   3  版の組み合わせのずれ、想定外の応答。要約を取り出せない、--resume の id と違う実行しか見えない場合も含む
#   4  ダイアログで塞がれている（ensure-compile-clean.sh が 4 を返した場合）
#   5  まだ実行中（PlayMode と --resume だけ）。失敗ではない。流し直さず、NEXT のコマンドで続きを待つ

set -euo pipefail

STARTED_AT=$SECONDS

# 呼び出し元の環境に残っていた値を子に伝えない。「まだ実行中」の 5 は、PlayMode の子にだけ頼む（run_group）
unset RUNNING_EXIT_CODE

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=_lib.sh
source "${SCRIPT_DIR}/_lib.sh"

SCRIPT_NAME="run-tests.sh"

# 子のポーリング予算と --wait の間に空ける秒数。起動と、予算を使い切った後の最後の読み取り・ダイアログの疑いの確認・要約の分
WAIT_MARGIN_SECONDS=20
# 残りがこれより少なければ、EditMode は起動しない
MIN_EDITMODE_SECONDS=60
# 名前の問題で出す候補の件数の上限
MAX_CANDIDATES=10
# 前の実行の後片付けを待つ秒数
PREVIOUS_RUN_WAIT_SECONDS=15
# ダイアログの疑いを調べる unity status を打ち切る秒数（ダイアログ中は 1 回に約 5 秒かかる）
UNITY_STATUS_LIMIT_SECONDS=10

# ---- 引数 ----

NAMES=()
MODE=""
ASSEMBLY=""
EXCLUDE=""
INCLUDE_CATEGORY=""
EXCLUDE_CATEGORY=""
TIMEOUT=300
TIMEOUT_GIVEN=0
WAIT_SECONDS=540
COMPILE_BUDGET=60
REPLACE_ID=""
RESUME_ID=""

# 使い方の誤りとして終える（戻らない）。使い方: exit_with_usage [理由]
exit_with_usage() {
  [ -z "${1:-}" ] || echo "${SCRIPT_NAME}: $1 テストは実行していません。" >&2
  echo "使い方: ${SCRIPT_NAME} <名前>... [--mode EditMode|PlayMode] [--timeout <秒>] [--wait <秒>] [--compile-budget <秒>] [--replace <id>]" >&2
  echo "        ${SCRIPT_NAME} [--assembly <名前>] [--exclude <CSV>] [--include-category <CSV>] [--exclude-category <CSV>] [--mode EditMode|PlayMode] [--timeout <秒>] [--wait <秒>] [--compile-budget <秒>] [--replace <id>]" >&2
  echo "        ${SCRIPT_NAME} --resume <id> [--wait <秒>]" >&2
  exit 2
}

parse_args() {
  local option value seen=" "
  while [ "$#" -gt 0 ]; do
    option="$1"
    case "$option" in
      --mode|--timeout|--wait|--compile-budget|--assembly|--exclude|--include-category|--exclude-category|--replace|--resume) ;;
      -*) exit_with_usage "未知の引数です: ${option}" ;;
      *)
        # 空白とカンマだけの値を通すと、流す対象が無いまま進む
        [ -n "$(normalize_csv "$option")" ] || exit_with_usage "空の名前が指定されています。"
        NAMES+=("$option")
        shift
        continue
        ;;
    esac

    [[ "$seen" != *" ${option} "* ]] || exit_with_usage "${option} が 2 回指定されています。"
    seen="${seen}${option} "
    value="${2:-}"
    # 「--」で始まる値は、値を書き忘れて次のオプションを飲み込んだもの
    if [[ "$value" == --* ]] || [ -z "$(normalize_csv "$value")" ]; then
      exit_with_usage "${option} に値がありません。"
    fi
    case "$option" in
      --mode)
        [ "$value" = "EditMode" ] || [ "$value" = "PlayMode" ] || exit_with_usage "--mode は EditMode か PlayMode で指定してください（指定された値: ${value}）。"
        MODE="$value"
        ;;
      --timeout)
        TIMEOUT="$(parse_positive_seconds "$SCRIPT_NAME" "$option" "$value")" || exit_with_usage
        TIMEOUT_GIVEN=1
        ;;
      --wait) WAIT_SECONDS="$(parse_positive_seconds "$SCRIPT_NAME" "$option" "$value")" || exit_with_usage ;;
      --compile-budget) COMPILE_BUDGET="$(parse_positive_seconds "$SCRIPT_NAME" "$option" "$value")" || exit_with_usage ;;
      --assembly) ASSEMBLY="$(sed 's/^[[:space:]]*//; s/[[:space:]]*$//' <<<"$value")" ;;
      --exclude) EXCLUDE="$value" ;;
      --include-category) INCLUDE_CATEGORY="$value" ;;
      --exclude-category) EXCLUDE_CATEGORY="$value" ;;
      --replace) REPLACE_ID="$value" ;;
      --resume) RESUME_ID="$value" ;;
    esac
    shift 2
  done

  if [ -n "$RESUME_ID" ]; then
    # 続きを待つだけなので、流すテストや流し方の指定は受け取らない。黙って無視すると、その指定で流したように見える
    seen="${seen/ --resume / }"
    seen="${seen/ --wait / }"
    [ "${#NAMES[@]}" -eq 0 ] && is_blank "$seen" || exit_with_usage "--resume と一緒に指定できるのは --wait だけです。"
    return 0
  fi

  local filters="${ASSEMBLY}${EXCLUDE}${INCLUDE_CATEGORY}${EXCLUDE_CATEGORY}"
  if [ "${#NAMES[@]}" -gt 0 ]; then
    [ -z "$filters" ] || exit_with_usage "名前と、--assembly などの絞り込みは同時に指定できません。"
  else
    [ -n "$filters" ] || exit_with_usage "流すテストの名前か、絞り込みの条件を指定してください。"
  fi
}

# ---- 一時ファイル ----

# 段階の出力の控えなどを置くフォルダと、まだ結果と確かめていない子の標準出力。どちらも終わるときに消す
WORK_DIR=""
PENDING_RESULT=""

cleanup() {
  [ -z "$PENDING_RESULT" ] || rm -f "$PENDING_RESULT"
  if [ -n "$WORK_DIR" ]; then
    rm -f "${WORK_DIR:?}"/*
    rmdir "$WORK_DIR" 2>/dev/null || true
  fi
}

# ---- 出力と終わり方 ----

# 止まったときに、流していない対象として NOTE に出す文（無ければ空）
NOT_RUN_NOTE=""

note() {
  printf 'NOTE %s\n' "$1"
}

# ファイルの中身を標準出力に出す。末尾に改行が無いファイルの後ろに、次の行をつなげない
print_file() {
  cat "$1"
  [ -z "$(tail -c 1 "$1")" ] || echo
}

# 止まった段階と、その出力を標準出力に出す。長い JSON が先に来ると理由が埋もれるので、呼び出し元は標準エラーの控えを先に渡す。
# 使い方: print_stop <段階名> <終了コード> [出力のファイル...]
print_stop() {
  local file
  printf 'STOP %s exit=%s\n' "$1" "$2"
  shift 2
  for file in "$@"; do
    print_file "$file"
  done
}

# 流していない対象があれば添えて終える（戻らない）。使い方: finish <終了コード>
finish() {
  [ -z "$NOT_RUN_NOTE" ] || note "$NOT_RUN_NOTE"
  exit "$1"
}

# --wait の残りの秒数。使い切っていれば 0 以下になる
remaining_seconds() {
  echo $((WAIT_SECONDS - (SECONDS - STARTED_AT)))
}

# 1 つの段階を実行する。成功なら何も出さずに戻る。失敗なら STOP とその段階の出力を標準出力に出し、同じ終了コードで終わる（戻らない）。
# 関数も渡せる。サブシェルで動くので、結果は WORK_DIR のファイルで受け渡す。`||` の左では set -e が効かないため、
# 渡す関数は失敗を自分で確かめて exit する。
# 使い方: run_stage <段階名> <コマンド...>
run_stage() {
  local stage="$1" rc=0
  shift
  ("$@") >"${WORK_DIR}/stage.out" 2>"${WORK_DIR}/stage.err" || rc=$?
  [ "$rc" -ne 0 ] || return 0
  print_stop "$stage" "$rc" "${WORK_DIR}/stage.err" "${WORK_DIR}/stage.out"
  finish "$rc"
}

# ---- 残っている前の実行（previous-run の段階。run_stage から呼ぶ） ----

# 前の実行が残っていないかを確かめる。残っていれば、理由を標準出力に出して 1 で終わる。
# 取り消すのは、実行中の id が --replace の id と一致したときだけ（止められなければ 2 で終わる）。
# 状態を読めないとき、once なら WORK_DIR/previous_unread を残してすぐ戻る。エディタの確認が接続の回復を待つので、その後に
# wait で読み直す。wait でも最後まで読めなければ、previous_unread を残して戻る。テストの起動の直前にも once で確かめる。
# 読めなかったことを「残っていない」と扱うと、後の実行のスクリプトが、確かめていない実行を黙って取り消す。そのため、空・途中で
# 切れた応答・時間切れを含めて読み直し、すぐ戻るのは、待っても変わらないと分かる版のずれだけにする（後の段階が同じ理由で止まる）。
# 使い方: check_previous_run <once|wait>
check_previous_run() {
  local patience="$1" started=$SECONDS deadline active=0
  deadline=$((started + PREVIOUS_RUN_WAIT_SECONDS))
  rm -f "${WORK_DIR}/previous_unread"

  while true; do
    # メインスレッドを使わない照会なので、テストの実行中でも待たされない。応答が無いときに予算を 1 回で使い切らないよう、短く切り上げる
    if read_test_run_state own "$deadline" 5 && [ -n "$TEST_RUN_STATUS" ] && [ "$TEST_RUN_STATUS" != "malformed" ]; then
      if [ "$TEST_RUN_STATUS" = "running" ]; then
        replace_or_refuse "$(json_field "$UNITY_CMD_OUT" requestId)"
        return 0
      fi
      [ "$TEST_FRAMEWORK_ACTIVE" = "true" ] || return 0
      active=1
    elif [ "$TEST_FRAMEWORK_ACTIVE" = "true" ]; then
      # ステータスファイルの書き込みの途中でも、実行が残っていることは分かる
      active=1
    elif [ "$active" -eq 0 ]; then
      ! is_last_read_version_mismatch || return 0
      [ "$patience" = "wait" ] || break
    fi
    [ "$SECONDS" -lt "$deadline" ] || break
    poll_sleep "$started"
  done

  if [ "$active" -eq 0 ]; then
    touch "${WORK_DIR}/previous_unread" || exit 2
    return 0
  fi
  echo "前のテスト実行か、その後片付けが ${PREVIOUS_RUN_WAIT_SECONDS} 秒以内に終わらなかったため、テストは始めず、この実行も取り消していません。"
  echo "Test Runner ウィンドウや本体の test run から始めた実行か、ダイアログで止まっている可能性があります。終わったことを確かめてもらってから流し直してください。"
  exit 1
}

# テストの起動の直前に、前の実行をもう一度確かめる。実行のスクリプトは、残っている実行を id を確かめずに取り消すので、最初の確認の
# 後（コンパイルなどの間）に始まったほかの実行も、ここで断る。読めなければ NOTE を出して進む。最初の確認で読めなかったことは、
# ここで読めれば問題にならないので、NOTE を出すのはここだけにする。
confirm_no_previous_run() {
  run_stage previous-run check_previous_run once
  [ ! -e "${WORK_DIR}/previous_unread" ] || note "前の実行が残っているかを確かめられないまま進みました。残っていれば、テストの起動の前に取り消されることがあります"
}

# 直前の unity cmd を読めなかった理由が、待っても変わらない版のずれかどうか
is_last_read_version_mismatch() {
  [ "$UNITY_CMD_RC" -eq 13 ] || is_command_not_found "$UNITY_CMD_DIAG" || is_test_framework_missing "$UNITY_CMD_DIAG" ||
    is_legacy_cli_envelope "$UNITY_CMD_OUT" || is_legacy_upm_payload "$UNITY_CMD_OUT"
}

# 実行中の前の実行を、--replace の id と一致すれば取り消し、後片付けを待って戻る。それ以外は断って 1 で終わる。
# 使い方: replace_or_refuse <実行中の id（読めなければ空）>
replace_or_refuse() {
  local id="$1"
  if [ -z "$id" ]; then
    echo "前のテスト実行が残っていますが、id を読めないため、誰の実行かを確かめられません。テストは始めず、この実行も取り消していません。"
    echo "終わるのを待ってから流し直すか、この内容を報告してください。"
    exit 1
  fi
  if [ "$id" = "$REPLACE_ID" ]; then
    cancel_running_tests own 30 "$SCRIPT_NAME"
    return 0
  fi
  echo "RUNNING id=${id}"
  [ -z "$REPLACE_ID" ] || echo "--replace の id（${REPLACE_ID}）は、実行中の id と一致しません。"
  echo "前のテスト実行が終わっていないため、テストは始めず、この実行も取り消していません。"
  echo "自分が始めた実行なら、続きを待つ: $(resume_command "$id")"
  echo "止めてよいと分かっている実行なら、元のコマンドに足して流し直す: --replace $(quote_word "$id")"
  echo "どちらとも分からなければ、この id を報告して判断を任せる。"
  exit 1
}

# ---- 名前と Mode の確定（resolve の段階。どれも run_stage から呼ぶ） ----

# 両方の Mode の test list を 1 回ずつ読み、つないで WORK_DIR/list に置く。読めなければ 2、版のずれなら 3 で終わる
read_test_lists() {
  local mode raw rc
  for mode in EditMode PlayMode; do
    raw="$(run_unity_cmd_resilient 30 15 test list --mode "$mode" --json)" && rc=0 || rc=$?
    exit_on_version_mismatch "$rc" "$raw"
    if [ "$rc" -ne 0 ]; then
      echo "${SCRIPT_NAME}: test list（${mode}）の unity cmd 呼び出し自体が失敗/タイムアウトしました。ハング・タイムアウト時の対応に従ってください。" >&2
      report_unity_cmd_failure "$raw"
      exit 2
    fi
    printf '%s\n' "$raw" >>"${WORK_DIR}/list" || exit 2
  done
}

# 一覧を読めなかったことを伝えて 3 で終わる（戻らない）
exit_on_unreadable_list() {
  echo "${SCRIPT_NAME}: test list の応答を読めませんでした（想定外の形）。" >&2
  report_unity_cmd_failure "$(cat "${WORK_DIR}/list")"
  exit 3
}

# NAMES を resolve-test-names.jq で確定し、結果を WORK_DIR/resolved に置く。
# 1 つでも確定できなければ、理由と候補、確定できた名前（RESOLVED）を標準出力に出して 1 で終わる
resolve_names() {
  local names
  read_test_lists
  # 名前は JSON の配列にして渡す（空白や引用符を含む名前を壊さないため）
  names="$(jq -cn '$ARGS.positional' --args "${NAMES[@]}")" || exit 3
  jq -s --argjson names "$names" --arg mode "$MODE" -f "${SCRIPT_DIR}/resolve-test-names.jq" \
    "${WORK_DIR}/list" >"${WORK_DIR}/resolved" || exit_on_unreadable_list

  if jq -e '.problems == [] and .groups != []' "${WORK_DIR}/resolved" >/dev/null; then
    return 0
  fi

  echo "次の名前を確定できないため、テストは 1 件も流していません。"
  jq -r --arg mode "$MODE" --argjson max "$MAX_CANDIDATES" '
    def other_mode: if $mode == "EditMode" then "PlayMode" else "EditMode" end;
    def explain:
      if .reason == "not-found" then
        "test list に見つかりません。" + (if .candidates == [] then "" else "名前が似ているクラス:" end)
      elif .reason == "ambiguous" then "複数のクラス・メソッドに当たります。完全名で指定してください:"
      elif .reason == "both-modes" then "EditMode と PlayMode の両方にあります。--mode で指定してください:"
      elif .reason == "mode-mismatch" then "指定された Mode は \($mode) ですが、実際は \(other_mode) にあります:"
      elif .reason == "namespace" then "名前空間の名前です。クラスかメソッドの名前で指定してください。"
      elif .reason == "assembly" then "アセンブリの名前です。アセンブリ全体を流すなら --assembly \(.name) で指定してください。"
      elif .reason == "parameterized-fixture" then "名前では流せないテストに当たります（引数付きのフィクスチャなど）:"
      else .reason end;
    # そのまま貼って呼び直せるように、シェルが特別に扱う文字や空白を含む名前は引用符で囲む
    def quoted_name: if test("^[\\p{L}\\p{N}_.]+$") then . else @sh end;
    (.problems[]
      | "\(.name): \(explain)",
        (.candidates[:$max][] | "  " + .),
        # この 2 つの候補は、確定の処理の側で先に 10 件に切られていて、残りの件数が分からない
        (if (.reason == "not-found" or .reason == "parameterized-fixture") and (.candidates | length) == 10 then
           "  （10 件まで表示。ほかにもある可能性があります）" else empty end),
        (if (.candidates | length) > $max then "  ほか \((.candidates | length) - $max) 件" else empty end)),
    (if .resolved == [] then empty else "RESOLVED " + (.resolved | map(quoted_name) | join(" ")) end),
    (.notes[] | "NOTE " + .)
  ' "${WORK_DIR}/resolved" || exit 3
  exit 1
}

# 絞り込みの実行の Mode を決め、WORK_DIR/filter_mode に書く。決められなければ理由を標準出力に出して 1 で終わる。
# 除く名前・カテゴリが実在するかは、絞り込みスクリプトが確かめる
resolve_filter_mode() {
  local found
  if [ -z "$ASSEMBLY" ]; then
    if [ -z "$MODE" ]; then
      echo "アセンブリの指定が無い絞り込みでは、どちらの Mode を流すかを決められません。--mode EditMode か --mode PlayMode を付けてください。テストは流していません。"
      exit 1
    fi
    echo "$MODE" >"${WORK_DIR}/filter_mode" || exit 2
    return 0
  fi

  read_test_lists
  # アセンブリ名は完全一致で、大文字小文字は区別しない（絞り込みスクリプトと Unity 側の照合に合わせる）
  found="$(jq -r -s --arg assembly "$ASSEMBLY" '
    (if all(.[]; type == "object" and has("FullName") and (.Mode == "EditMode" or .Mode == "PlayMode")) then .
     else error("unexpected test list shape") end)
    | ($assembly | ascii_downcase) as $a
    | [.[] | select((.Assembly // "" | ascii_downcase) == $a) | .Mode] | unique | join(" ")
  ' "${WORK_DIR}/list")" || exit_on_unreadable_list

  if [ -z "$found" ]; then
    echo "アセンブリ ${ASSEMBLY}: test list に見つかりません。テストは流していません。"
    jq -r -s --arg assembly "$ASSEMBLY" --argjson max "$MAX_CANDIDATES" '
      ($assembly | ascii_downcase) as $a
      | [.[] | (.Assembly // "") | select(ascii_downcase | contains($a))] | unique
      | if . == [] then empty else "名前が似ているアセンブリ:", (.[:$max][] | "  " + .) end
    ' "${WORK_DIR}/list" || exit 3
    exit 1
  elif [ -n "$MODE" ]; then
    if [[ " ${found} " != *" ${MODE} "* ]]; then
      echo "アセンブリ ${ASSEMBLY}: 指定された Mode は ${MODE} ですが、実際は ${found} にあります。テストは流していません。"
      exit 1
    fi
    found="$MODE"
  elif [ "$found" = "EditMode PlayMode" ]; then
    echo "アセンブリ ${ASSEMBLY}: EditMode と PlayMode の両方にあります。--mode で指定してください。テストは流していません。"
    exit 1
  fi
  echo "$found" >"${WORK_DIR}/filter_mode" || exit 2
}

# ---- 実行 ----

# 実行の終わりを待つ秒数を --wait の残りから決め、標準出力に出す。後の処理の分を空けるが、10 秒より短くはしない
poll_budget() {
  local budget=$(($(remaining_seconds) - WAIT_MARGIN_SECONDS))
  [ "$budget" -ge 10 ] || budget=10
  echo "$budget"
}

# 子に渡す秒数を --wait の残りから決め、GROUP_TIMEOUT と GROUP_BUDGET に入れる。
# EditMode の timeout は Unity 側の打ち切りを兼ねるので、残りに収まる長さに切り詰め、足りなければ起動せずに終わる（戻らない）。
# PlayMode は続きを待てるので、残りが少なくても起動する。timeout は起動の応答を待つ秒数にだけ使う。
# 使い方: plan_group_seconds <editmode|playmode>
GROUP_TIMEOUT=""
GROUP_BUDGET=""
plan_group_seconds() {
  local remaining
  remaining="$(remaining_seconds)"
  GROUP_BUDGET="$(poll_budget)"

  if [ "$1" = "playmode" ]; then
    GROUP_TIMEOUT="$remaining"
    [ "$GROUP_TIMEOUT" -ge 30 ] || GROUP_TIMEOUT=30
    [ "$GROUP_TIMEOUT" -le 120 ] || GROUP_TIMEOUT=120
    [ "$TIMEOUT_GIVEN" -eq 0 ] || note "--timeout は PlayMode では使いません（Unity 側に打ち切りの期限が無いため）"
    return 0
  fi

  if [ "$remaining" -lt "$MIN_EDITMODE_SECONDS" ]; then
    print_stop run 1
    echo "--wait ${WAIT_SECONDS} 秒の残りが ${MIN_EDITMODE_SECONDS} 秒未満のため、EditMode のテストは起動していません。--wait を長くして流し直してください。"
    finish 1
  fi
  GROUP_TIMEOUT="$TIMEOUT"
  if [ "$GROUP_BUDGET" -lt "$TIMEOUT" ]; then
    GROUP_TIMEOUT="$GROUP_BUDGET"
    note "--wait の残りに合わせて、EditMode の打ち切りを ${TIMEOUT} 秒から ${GROUP_TIMEOUT} 秒に切り詰めました"
  fi
}

# 子の標準出力を、終わっても消さない結果のファイルとして KEPT_RESULT に移す
KEPT_RESULT=""
keep_result() {
  KEPT_RESULT="$PENDING_RESULT"
  PENDING_RESULT=""
}

# シェルにそのまま貼れる形に引用する。C ロケールにするのは、bash 3.2 の %q が日本語などの文字を途中で割って、
# 読めないバイトを出すため。使い方: quote_word <文字列>
quote_word() {
  (LC_ALL=C; printf '%q' "$1")
}

# 続きを待つコマンドを標準出力に出す。使い方: resume_command <実行の id>
resume_command() {
  echo "$(quote_word "${SCRIPT_DIR}/${SCRIPT_NAME}") --resume $(quote_word "$1")"
}

# 子を動かし、標準出力を PENDING_RESULT に、終了コードを CHILD_RC に入れる。標準エラーは流しながら WORK_DIR/stage.err に控える。
# 関数も渡せる。パイプの左なのでサブシェルで動き、途中で exit してもここに戻る。使い方: run_child <コマンド...>
CHILD_RC=0
run_child() {
  CHILD_RC=0
  PENDING_RESULT="$(mktemp -t unity-test)"
  # パイプなら、bash は tee が書き終わるまで待つ（プロセス置換では待たない）
  "$@" 2>&1 >"$PENDING_RESULT" | tee "${WORK_DIR}/stage.err" >&2 || CHILD_RC="${PIPESTATUS[0]}"
}

# 結果を得られなかった子の終了コードと出力を出して終える（戻らない）。使い方: finish_failed_child <終了コード>
finish_failed_child() {
  print_stop run "$1" "${WORK_DIR}/stage.err" "$PENDING_RESULT"
  # 完了した実行の結果なのに要約の元が無いときは、調べられるようにファイルを残す
  if jq -e '.status == "completed" and ((.summary | type) != "object" or (.results | type) != "array")' "$PENDING_RESULT" >/dev/null 2>&1; then
    keep_result
    printf 'SOURCE %s\n' "$KEPT_RESULT"
  fi
  finish "$1"
}

# 対象の Editor がダイアログで塞がれている疑いがあるか。unity status の一覧で、対象の行の state が unreachable なら 0 を返す。
# ダイアログが開いている間は、終了コード 12 と一緒にこの行が返り、ready のままの長い PlayMode テストと見分けられる
# （実地検証済み、2027-01-01）。終了コードは見ない。
# 応答しない・読めない・対象の行を決められないときは 1 を返す。
is_dialog_suspected() {
  local pid started=$SECONDS state
  unity status >"${WORK_DIR}/status.out" 2>/dev/null &
  pid=$!
  # macOS には timeout コマンドが無いので、自分で打ち切る。止めるのは、いま起動したプロセスだけ
  while kill -0 "$pid" 2>/dev/null; do
    if [ $((SECONDS - started)) -ge "$UNITY_STATUS_LIMIT_SECONDS" ]; then
      kill -KILL "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
      return 1
    fi
    sleep 0.2
  done
  wait "$pid" 2>/dev/null || true

  # 列はヘッダの名前で探す。複数の Editor があるときは UNITY_PROJECT_PATH で選ぶ（project の列はパスでも名前でもよい）。
  # 1 行に決まらなければ何も出さない
  state="$(PROJECT="${UNITY_PROJECT_PATH:-}" awk -F '\t' '
    { sub(/\r$/, "") }
    NR == 1 { for (i = 1; i <= NF; i++) column[tolower($i)] = i; next }
    /^[[:space:]]*$/ || !("state" in column) { next }
    {
      if (ENVIRON["PROJECT"] != "") {
        if (!("project" in column)) next
        wanted = ENVIRON["PROJECT"]; sub(/\/+$/, "", wanted)
        project = $column["project"]; sub(/\/+$/, "", project)
        if (project !~ /\//) sub(/^.*\//, "", wanted)
        if (project != wanted) next
      }
      count++
      state = $column["state"]
    }
    END { if (count == 1) print state }
  ' "${WORK_DIR}/status.out" 2>/dev/null)" || return 1
  [ "$state" = "unreachable" ]
}

# まだ実行中であることと、続きを待つコマンドを出して 5 で終える（戻らない）。使い方: finish_running <実行の id>
finish_running() {
  printf 'RUNNING id=%s\n' "$1"
  printf 'NEXT %s\n' "$(resume_command "$1")"
  # 時間のかかることがある照会なので、続きを待つための行を出し終えてから行う
  if is_dialog_suspected; then
    note "ダイアログの可能性: unity status が unreachable です。Unity エディタにダイアログが出ていないかを確かめてもらってください（ほかの理由で応答が止まっていることもあります）"
  fi
  finish 5
}

# 1 つの Mode のテストを流し、要約を標準出力に出して戻る。結果を得られなければ終わる（戻らない）。
# 使い方: run_group <editmode|playmode> <コマンド...>   結果にあるかを確かめる名前の CSV は GROUP_NAMES（絞り込みでは空）
run_group() {
  local mode="$1" running_id=""
  shift
  if [ "$mode" = "playmode" ]; then
    set -- env RUNNING_EXIT_CODE=5 "$@"
  fi
  run_child "$@"

  if [ "$CHILD_RC" -eq 5 ]; then
    # 「まだ実行中」は PlayMode の子にだけ頼んでいる。id が無ければ続きを待てない
    [ "$mode" != "playmode" ] || running_id="$(json_field "$(cat "$PENDING_RESULT")" requestId)"
    [ -z "$running_id" ] || finish_running "$running_id"
    echo "実行のスクリプトが想定外の終了コード 5 で終わりました。テストが残っている可能性があります。" >>"${WORK_DIR}/stage.err"
    finish_failed_child 3
  fi
  [ "$CHILD_RC" -eq 0 ] || finish_failed_child "$CHILD_RC"
  report_result "$mode"
}

# 結果の要約と補足を標準出力に出して戻る。要約を取り出せなければ 3 で終わる（戻らない）。使い方: report_result <editmode|playmode>
GROUP_NAMES=""
report_result() {
  local mode="$1" rc=0 missing not_failed
  keep_result
  "${SCRIPT_DIR}/summarize-test-result.sh" "$KEPT_RESULT" "$mode" >"${WORK_DIR}/summary.out" 2>"${WORK_DIR}/summary.err" || rc=$?
  if [ "$rc" -ne 0 ]; then
    # 途中まで出た SUMMARY は出さない。数だけが報告されると、失敗の一覧が欠けたことに気付けない
    print_stop run 3
    echo "テストは完了しましたが、結果から要約を取り出せませんでした。件数は報告せず、SOURCE のファイルを確かめてください。"
    print_file "${WORK_DIR}/summary.err"
    printf 'SOURCE %s\n' "$KEPT_RESULT"
    finish 3
  fi
  print_file "${WORK_DIR}/summary.out"

  # FAIL の行には Skipped・Inconclusive も並ぶので、失敗と読み違えないように件数を添える。数えられなければ、推測せずに何も出さない
  not_failed="$(jq '[.results[] | select(.status == "Skipped" or .status == "Inconclusive")] | length' "$KEPT_RESULT" 2>/dev/null)" || not_failed=0
  [ "$not_failed" -eq 0 ] || note "FAIL の行のうち ${not_failed} 件は Skipped / Inconclusive です（失敗ではありません）"

  if jq -e '.summary.total == 0' "$KEPT_RESULT" >/dev/null 2>&1; then
    note "実行されたテストは 0 件でした"
  else
    missing="$(list_missing_names "$(cat "$KEPT_RESULT")" "$GROUP_NAMES")"
    [ -z "$missing" ] || note "結果に無い名前（実行されていません）: $(paste -sd ' ' - <<<"$missing")"
  fi
}

# 確定した名前のうち、指定した Mode のものを CSV で出す。使い方: names_of <EditMode|PlayMode>
names_of() {
  jq -r --arg mode "$1" '[.groups[] | select(.mode == $mode) | .names[]] | join(",")' "${WORK_DIR}/resolved"
}

# 名前の指定を流す。EditMode、PlayMode の順
run_names() {
  local editmode_names playmode_names
  editmode_names="$(names_of EditMode)"
  playmode_names="$(names_of PlayMode)"
  jq -r '.notes[] | "NOTE " + .' "${WORK_DIR}/resolved"

  if [ -n "$editmode_names" ]; then
    [ -z "$playmode_names" ] || NOT_RUN_NOTE="PlayMode の対象（${playmode_names}）は、EditMode の結果を得られなかったため流していません"
    echo "MODE EditMode"
    GROUP_NAMES="$editmode_names"
    plan_group_seconds editmode
    run_group editmode "${SCRIPT_DIR}/run-tests-batch-editmode.sh" "$editmode_names" "$GROUP_TIMEOUT" "$GROUP_BUDGET"
    NOT_RUN_NOTE=""
  fi
  if [ -n "$playmode_names" ]; then
    echo "MODE PlayMode"
    GROUP_NAMES="$playmode_names"
    plan_group_seconds playmode
    run_group playmode "${SCRIPT_DIR}/run-tests-batch-playmode.sh" "$playmode_names" "$GROUP_TIMEOUT" "$GROUP_BUDGET"
  fi
}

# アセンブリ・カテゴリなどの絞り込みを流す
run_filter() {
  local mode key args=()
  mode="$(cat "${WORK_DIR}/filter_mode")"
  key=editmode
  [ "$mode" = "EditMode" ] || key=playmode
  # 指定された条件だけを渡す
  [ -z "$ASSEMBLY" ] || args+=(--assembly "$ASSEMBLY")
  [ -z "$EXCLUDE" ] || args+=(--exclude "$EXCLUDE")
  [ -z "$INCLUDE_CATEGORY" ] || args+=(--include-category "$INCLUDE_CATEGORY")
  [ -z "$EXCLUDE_CATEGORY" ] || args+=(--exclude-category "$EXCLUDE_CATEGORY")

  echo "MODE ${mode}"
  plan_group_seconds "$key"
  run_group "$key" "${SCRIPT_DIR}/run-tests-filtered-${key}.sh" "${args[@]}" --timeout "$GROUP_TIMEOUT" --poll-budget "$GROUP_BUDGET"
}

# ---- 続きを待つ（--resume） ----

# --resume の子。RESUME_ID の実行が終わるまで待ち、結果の JSON を標準出力に出す。起動も取り消しも送らない
wait_for_resumed_run() {
  local raw rc payload
  raw="$(run_unity_cmd_resilient 30 15 wr.testrunner batch_test_status --json)" && rc=0 || rc=$?
  exit_on_version_mismatch "$rc" "$raw"
  # この後の待ちは no_tests を「まだ始まっていない」と読んで待ち続けるので、記録が無いことは先に確かめる。
  # ほかの失敗は、待ちの中で判断される
  if payload="$(extract_result_payload "$raw")" && [ "$(json_field "$payload" status)" = "no_tests" ]; then
    echo "${SCRIPT_NAME}: id ${RESUME_ID} の実行を待てません。Unity 側にテスト実行の記録がありません（Editor の再起動で消えた可能性があります）。" >&2
    exit 2
  fi
  RUNNING_EXIT_CODE=5
  wait_test_result own "$SCRIPT_NAME" "$(poll_budget)" "$RESUME_ID"
  printf '%s\n' "$TEST_RESULT"
}

# 続きを待ち、要約を標準出力に出して戻る。結果を得られなければ終わる（戻らない）
run_resume() {
  local result mode key filter
  run_child wait_for_resumed_run
  result="$(cat "$PENDING_RESULT")"
  mode="$(json_field "$result" mode)"

  if [ "$CHILD_RC" -eq 5 ]; then
    [ -z "$mode" ] || echo "MODE ${mode}"
    finish_running "$RESUME_ID"
  fi
  [ "$CHILD_RC" -eq 0 ] || finish_failed_child "$CHILD_RC"

  case "$mode" in
    EditMode) key=editmode ;;
    PlayMode) key=playmode ;;
    *)
      keep_result
      print_stop run 3
      echo "テストは完了しましたが、結果の mode（${mode:-なし}）が想定外です。件数は報告せず、SOURCE のファイルを確かめてください。"
      printf 'SOURCE %s\n' "$KEPT_RESULT"
      finish 3
      ;;
  esac
  echo "MODE ${mode}"
  # 名前を指定した実行なら、起動のときの名前が結果にあるかを確かめる
  filter="$(json_field "$result" filterApplied)"
  if [[ "$filter" == "full-names: "* ]]; then
    GROUP_NAMES="${filter#full-names: }"
  fi
  report_result "$key"
}

# ---- 流れ ----

# コンパイルの段階に渡す予算。ensure-compile-clean.sh は途中の待ちごとに予算を使い、合計で 3 倍あまりになりうるので、--wait の
# 残りの 3 分の 1 までにする。30 秒より短いと正常なコンパイルも時間切れになるので、それより短くしない
compile_budget() {
  local budget limit
  budget="$COMPILE_BUDGET"
  limit=$(($(remaining_seconds) / 3))
  [ "$budget" -le "$limit" ] || budget="$limit"
  [ "$budget" -ge 30 ] || budget=30
  echo "$budget"
}

parse_args "$@"
trap cleanup EXIT
WORK_DIR="$(mktemp -d)"

if [ -n "$RESUME_ID" ]; then
  run_resume
  exit 0
fi

# アセンブリも --mode も無い絞り込みは、Editor に聞かなくても流せないと分かる。コンパイルを待たせずに断る
if [ "${#NAMES[@]}" -eq 0 ] && [ -z "$ASSEMBLY" ]; then
  run_stage resolve resolve_filter_mode
fi

# 実行のスクリプトは、残っている実行を id を確かめずに取り消してから始める。コンパイルより前に、ここで確かめて断る
run_stage previous-run check_previous_run once
run_stage editor "${SCRIPT_DIR}/check-editor-ready.sh"
if [ -e "${WORK_DIR}/previous_unread" ]; then
  run_stage previous-run check_previous_run wait
fi
run_stage compile "${SCRIPT_DIR}/ensure-compile-clean.sh" "$(compile_budget)"
run_stage unsaved "${SCRIPT_DIR}/check-dirty-scenes.sh"

if [ "${#NAMES[@]}" -gt 0 ]; then
  run_stage resolve resolve_names
  confirm_no_previous_run
  run_names
else
  [ -z "$ASSEMBLY" ] || run_stage resolve resolve_filter_mode
  confirm_no_previous_run
  run_filter
fi
