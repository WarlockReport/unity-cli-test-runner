#!/usr/bin/env bash
#
# TestProject を開いた起動中の Unity Editor に対して、unity-cli-test-runner スキルのスクリプトを
# 順に実行し、終了コードとテスト結果のサマリーを期待値と照合する E2E 照合スクリプト。
# Pipeline の版上げやスクリプトの変更のあとに、実機での挙動が変わっていないかを 1 コマンドで確かめる。
#
# 使い方: bash e2e/run-all.sh [--pipeline <版>]   （リポジトリ内のどこから実行してもよい）
#
#   --pipeline <版>  起動中の Editor の com.unity.pipeline を一時的に <版>（例: 1.2.0）へ差し替えて照合し、
#                    終了時（失敗・中断時も）に TestProject/Packages の manifest.json / packages-lock.json を
#                    git の状態へ戻して再解決させる。1.2.0 以降の 1.x の別の版でも動くことを確かめるために使う。
#                    スクリプト群が 1.2.0 以降の 1.x 専用のため、それ以外の版には切り替えられない
#
# 前提: TestProject を Unity Editor で開いていること（com.unity.pipeline 1.2.0 以降の 1.x、com.unity.test-framework 1.4.0 以降）。
# unity CLI 1.4.0 以降の `unity` と `jq` が PATH 上にあること。
#
# 終了コード:
#   0  全段階が期待値どおり
#   1  1 つ以上の段階が期待値と食い違った（標準エラーの FAIL 行と e2e/.out/ を参照）
#   2  接続先が TestProject の Editor でない・Editor が見つからない、または前提の段階
#      （起動確認・コンパイル確定・未保存シーンが無いことの確認）が期待どおりでなかったため、照合を打ち切った。
#      --pipeline の版が不正・切り替えに失敗した場合もこの終了コード
#
# 固定台（TestProject/Assets/Fixtures）のテストを増減したら、下の期待値も同時に直すこと。

set -uo pipefail

E2E_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${E2E_DIR}/.." && pwd -P)"
SCRIPTS="${REPO_ROOT}/claude-plugin/skills/unity-cli-test-runner/scripts"
PROJECT_PATH="${REPO_ROOT}/TestProject"
OUT_DIR="${E2E_DIR}/.out"

# 子プロセス（スキルのスクリプト）が呼ぶ unity cmd の接続先を TestProject の Editor に固定する。
# 別プロジェクトの Editor が同時に起動していても、そちらでテストやコンパイルを走らせないため
export UNITY_PROJECT_PATH="${PROJECT_PATH}"

passed=0
failed=0

# --pipeline で差し替える版と、差し替えを行ったかどうか（戻す必要があるか）
PIPELINE_VERSION=""
PIPELINE_SWITCHED=0
PIPELINE_POLL_BUDGET_SECONDS=120
# package add は適用と再コンパイルが終わるまで時間がかかることがあるので、完了待ちは長めにする
PIPELINE_ADD_BUDGET_SECONDS=300

# 差し替えを戻す前に、進行中のパッケージの操作が終わるのを待つ秒数の上限
PIPELINE_SETTLE_BUDGET_SECONDS=60

# 自前コマンドに渡す request-id の接頭辞。Editor は、実行中のものか直近に終わったものと同じ id では実行を始めないので、
# 1 回の照合の中では固定にし、照合を流すたびに変える
REQUEST_ID_PREFIX="e2e-$(date +%Y%m%d%H%M%S)-$$-${RANDOM}"

record_pass() { passed=$((passed + 1)); echo "PASS  $1" >&2; }
record_fail() { failed=$((failed + 1)); echo "FAIL  $1: $2" >&2; }

# コマンドを実行し、標準出力を ${OUT_DIR}/<ラベル>.out、標準エラーを .err に保存する。
# 戻り値はコマンドの終了コード
run_saved() {
  local label="$1"; shift
  "$@" >"${OUT_DIR}/${label}.out" 2>"${OUT_DIR}/${label}.err"
}

# 終了コードが期待値と一致するかを照合する
# 使い方: expect_exit <ラベル> <期待する終了コード> <コマンド...>
expect_exit() {
  local label="$1" expected="$2"; shift 2
  local actual=0
  run_saved "$label" "$@" || actual=$?
  if [ "$actual" -eq "$expected" ]; then
    record_pass "$label"
    return 0
  fi
  record_fail "$label" "終了コード 期待=${expected} 実際=${actual}（${OUT_DIR}/${label}.err を参照）"
  return 1
}

# テスト実行スクリプトを実行し、終了コードが 0 であることと、summarize-test-result.sh の
# SUMMARY 行の total/passed/failed/skipped が期待値と一致することを照合する。
# テストの Pass/Fail は実行スクリプトの終了コードに出ない（呼び出しに成功すれば 0）ため、
# 結果の照合は SUMMARY 行で行う。duration は毎回変わるので照合から外す
# 使い方: run_test_case <ラベル> <editmode|playmode> "total=N passed=N failed=N skipped=N" <コマンド...>
run_test_case() {
  local label="$1" mode="$2" expected="$3"; shift 3
  expect_exit "$label" 0 "$@" || return 1
  local summary actual
  summary="$(bash "${SCRIPTS}/summarize-test-result.sh" "${OUT_DIR}/${label}.out" "$mode" 2>"${OUT_DIR}/${label}.summary.err")"
  printf '%s\n' "$summary" >"${OUT_DIR}/${label}.summary"
  # パイプ（printf … | grep -m1 / grep -q）にしない。grep が先に終わると書き手が SIGPIPE で落ち、pipefail で失敗と読まれる。
  actual="$(grep -m1 '^SUMMARY ' <<<"$summary" \
    | grep -oE '(total|passed|failed|skipped)=[0-9]+' | tr '\n' ' ' | sed 's/ $//')"
  if [ "$actual" != "$expected" ]; then
    record_fail "${label} SUMMARY" "期待=[${expected}] 実際=[${actual}]（${OUT_DIR}/${label}.summary を参照）"
    return 1
  fi
  # 件数が期待どおりでも、summary と個別の結果が食い違っている（MISMATCH 行がある）なら、
  # 応答の形が変わった可能性があるため不一致として扱う
  if grep -q '^MISMATCH ' <<<"$summary"; then
    record_fail "${label} SUMMARY" "件数は期待どおりだが MISMATCH が出ている（${OUT_DIR}/${label}.summary を参照）"
    return 1
  fi
  record_pass "${label} SUMMARY"
}

# 直前の run_test_case（同じラベル）の集計結果に、指定したテストの FAIL 行があるかを照合する
# 使い方: expect_fail_line <ラベル> <テストの FullName>
expect_fail_line() {
  local label="$1" fullname="$2"
  if grep -qxF "FAIL ${fullname}" "${OUT_DIR}/${label}.summary"; then
    record_pass "${label} FAIL 行"
    return 0
  fi
  record_fail "${label} FAIL 行" "「FAIL ${fullname}」が無い（${OUT_DIR}/${label}.summary を参照）"
  return 1
}

# 直前の run_test_case（同じラベル）の結果に、指定したテストが含まれ、別のテストが含まれないことを照合する。
# 結果は EditMode・PlayMode とも .results[].fullName（camelCase）にある
# 使い方: expect_names <ラベル> <含まれるべき FullName（空なら確かめない）> <含まれてはいけない FullName>
expect_names() {
  local label="$1" present="$2" absent="$3" names
  names="$(jq -r '(.results // [])[].fullName' "${OUT_DIR}/${label}.out" 2>/dev/null)"
  if [ -n "$present" ] && ! grep -qxF "$present" <<<"$names"; then
    record_fail "${label} テスト名" "「${present}」が結果に無い（${OUT_DIR}/${label}.out を参照）"
    return 1
  fi
  if grep -qxF "$absent" <<<"$names"; then
    record_fail "${label} テスト名" "除いたはずの「${absent}」が結果にある（${OUT_DIR}/${label}.out を参照）"
    return 1
  fi
  record_pass "${label} テスト名"
}

# 段階 0: 接続先が TestProject の Editor であることを確かめる。
# 違う Editor に対して以降を実行すると、そのプロジェクトでテストやコンパイルが走るため、
# 一致しなければ何も実行せずに打ち切る
check_connection() {
  local actual
  # 接続先のプロジェクトの Editor が起動していないと、unity cmd は別の Editor へはつながず失敗する。
  # そのときのエラーは --json の応答として標準出力に出るため、失敗時も .out に残す
  if ! run_saved "0-connection" unity cmd editor status --json --timeout 30; then
    echo "TestProject の Editor に接続できません。TestProject を Unity で開いてから再実行してください（${OUT_DIR}/0-connection.out を参照）。" >&2
    return 1
  fi
  actual="$(jq -r '.projectPath // empty' "${OUT_DIR}/0-connection.out" 2>/dev/null)"
  if [ -z "$actual" ] || [ "$(cd "$actual" 2>/dev/null && pwd -P)" != "$(cd "$PROJECT_PATH" && pwd -P)" ]; then
    echo "接続先が TestProject ではありません（projectPath=${actual:-取得できず}）。" >&2
    return 1
  fi
  record_pass "0-connection"
}

# 段階 3〜5: EditMode のクラス単位・アセンブリ単位・バッチ実行の集計を照合する
stage_editmode() {
  run_test_case "3-editmode-class-allpass" editmode "total=2 passed=2 failed=0 skipped=0" \
    bash "${SCRIPTS}/run-editmode-test.sh" "Fixtures.EditMode.AllPassFixture" testName

  if run_test_case "3-editmode-class-mixed" editmode "total=5 passed=3 failed=1 skipped=1" \
    bash "${SCRIPTS}/run-editmode-test.sh" "Fixtures.EditMode.MixedResultFixture" testName; then
    expect_fail_line "3-editmode-class-mixed" "Fixtures.EditMode.MixedResultFixture.Fail_Intentionally"
  fi

  # AllPass 2 + MixedResult 5 + Prefix 1 + PrefixExtra 1 + SameName 1 + Parameterized 4 + Categorized 2 + CategoryPrefix 1
  run_test_case "4-editmode-assembly" editmode "total=17 passed=15 failed=1 skipped=1" \
    bash "${SCRIPTS}/run-editmode-test.sh" "Fixtures.EditMode" assembly

  # 複数クラスにまたがる個別の FullName を 1 回で実行できるか（Pass 2 + Fail 1）
  run_test_case "5-editmode-batch" editmode "total=3 passed=2 failed=1 skipped=0" \
    bash "${SCRIPTS}/run-tests-batch-editmode.sh" \
    "Fixtures.EditMode.AllPassFixture.Pass_First,Fixtures.EditMode.MixedResultFixture.Fail_Intentionally,Fixtures.EditMode.PrefixFixtureExtra.Pass_Only"

  # 引数が 2 つある [TestCase] のメソッドを、他のテストと一緒にメソッドの FullName で 1 回で実行できるか
  # （Parameterized 4 ケース + AllPass 1）
  run_test_case "5-editmode-batch-parameterized" editmode "total=5 passed=5 failed=0 skipped=0" \
    bash "${SCRIPTS}/run-tests-batch-editmode.sh" \
    "Fixtures.EditMode.ParameterizedFixture.Multiplier_DependsOnPhase,Fixtures.EditMode.AllPassFixture.Pass_First"

  # ケースの FullName（引数をカンマ区切りで含む）を渡すと、名前が割れてそのケースが静かに抜け落ちるため、
  # スクリプトが実行前に終了コード 1 で止める
  expect_exit "5-editmode-batch-reject-case-name" 1 \
    bash "${SCRIPTS}/run-tests-batch-editmode.sh" \
    "Fixtures.EditMode.ParameterizedFixture.Multiplier_DependsOnPhase(First,2),Fixtures.EditMode.AllPassFixture.Pass_First"
}

# 保存した応答が、jq の条件を満たすか。空の応答は満たさないものとする（jq 1.6 は空の入力で -e が 0 を返すので、先に確かめる）。
# 使い方: json_matches <ラベル> <jq の条件> [jq の引数...]
json_matches() {
  local file="${OUT_DIR}/$1.out" condition="$2"
  shift 2
  grep -q '[^[:space:]]' "$file" 2>/dev/null || return 1
  jq -e "$@" "$condition" "$file" >/dev/null 2>&1
}

# batch_test_status を、指定した jq の条件を満たすまで読む。最後に読んだ応答は ${OUT_DIR}/<ラベル>.out に残る。
# 読めない応答（PlayMode を抜けるときのドメインリロード中など）は、条件を満たさないものとして予算内で読み直す。
# 打ち切りの条件は、待っても条件を満たす見込みが無い状態を表す。無ければ false を渡す。
# 戻り値: 0=条件を満たした / 1=予算内に満たさなかった / 2=打ち切りの条件に当たった
# 使い方: wait_batch_status <ラベル> <予算秒> <jq の条件> <打ち切りの jq の条件> [jq の引数...]
wait_batch_status() {
  local label="$1" budget="$2" condition="$3" abort_condition="$4" started=$SECONDS
  shift 4
  while true; do
    # 失敗テストを含む完了などでは終了コードが 0 でないので、終了コードではなく応答の中身で判断する
    run_saved "$label" unity cmd wr.testrunner batch_test_status --json --timeout 30 || true
    json_matches "$label" "$condition" "$@" && return 0
    json_matches "$label" "$abort_condition" "$@" && return 2
    [ $((SECONDS - started)) -lt "$budget" ] || return 1
    sleep 1
  done
}

# 自前の起動コマンドを呼び、指定した request-id の実行が受け付けられた（running が返った）ことを確かめる。
# 同じ id では二重に実行されないので、応答を受け取れなかったときは同じ引数で送り直す。
# Unity 側が断った応答（success が false）は送り直さない。応答が無いまま timeout の秒数が過ぎたときも、
# timeout の何倍も待たないよう送り直さない
# 使い方: start_batch_run <ラベル> <request-id> <timeout秒> <コマンド名> <コマンドの引数...>
start_batch_run() {
  local label="$1" request_id="$2" timeout="$3" attempt started=$SECONDS
  shift 3
  for attempt in 1 2 3 4 5; do
    run_saved "$label" unity cmd wr.testrunner "$@" --request-id "$request_id" --timeout "$timeout" --json || true
    if json_matches "$label" '.success == true and .result == "running" and .requestId == $id' --arg id "$request_id"; then
      return 0
    fi
    json_matches "$label" '.success == false and (has("data") | not)' && return 1
    [ $((SECONDS - started)) -lt "$timeout" ] || return 1
    sleep 2
  done
  return 1
}

# 完了した実行と同じ request-id で起動し直しても、2 回目が走らないことを照合する。
# 2 回目が走ったなら、起動の時点で前のステータスが消えるので、直後の batch_test_status は前回の完了と食い違う
# <秒数> は、起動に渡す --timeout と、完了待ちの予算の両方に使う
# 使い方: run_idempotent_case <ラベル> <秒数> <request-id> <コマンド名> <コマンドの引数...>
run_idempotent_case() {
  local label="$1" timeout="$2" request_id="$3" wait_rc=0 first second
  shift 3

  # 前の実行の後片付けが残っていると、起動が断られる
  if ! wait_batch_status "${label}-idle" 30 '.frameworkActive == false' false; then
    record_fail "$label" "前の実行の後片付けが終わらない（${OUT_DIR}/${label}-idle.out を参照）"
    return 1
  fi
  if ! start_batch_run "${label}-start1" "$request_id" "$timeout" "$@"; then
    record_fail "$label" "1 回目の起動が受け付けられない（${OUT_DIR}/${label}-start1.out を参照）"
    return 1
  fi
  # 後片付けまで待つ。新しい実行を始められる状態で送り直さないと、二重起動しないことの確認にならない。
  # 結果が 1 件も無い完了は、実行できたことにならない。error・cancelled は、待っても完了に変わらない
  wait_batch_status "${label}-completed" "$timeout" \
    '.requestId == $id and .status == "completed" and .frameworkActive == false and (.results | length) > 0' \
    '.requestId == $id and (.status == "error" or .status == "cancelled")' \
    --arg id "$request_id" || wait_rc=$?
  case "$wait_rc" in
    0) ;;
    2)
      record_fail "$label" "1 回目の実行が結果を残さずに終わった（${OUT_DIR}/${label}-completed.out を参照）"
      return 1
      ;;
    *)
      record_fail "$label" "1 回目の実行が完了しない（${OUT_DIR}/${label}-completed.out を参照）"
      return 1
      ;;
  esac
  if ! start_batch_run "${label}-start2" "$request_id" "$timeout" "$@"; then
    record_fail "$label" "同じ request-id の 2 回目の起動が受け付けられない（${OUT_DIR}/${label}-start2.out を参照）"
    return 1
  fi
  if ! wait_batch_status "${label}-after" 30 'has("status") and has("frameworkActive")' false; then
    record_fail "$label" "2 回目の起動の後の状態を読めない（${OUT_DIR}/${label}-after.out を参照）"
    return 1
  fi
  # frameworkActive は完了の後にも変わる値なので、比較から外す
  first="$(jq -S 'del(.frameworkActive)' "${OUT_DIR}/${label}-completed.out" 2>/dev/null)"
  second="$(jq -S 'del(.frameworkActive)' "${OUT_DIR}/${label}-after.out" 2>/dev/null)"
  if [ -n "$first" ] && [ "$first" = "$second" ]; then
    record_pass "$label"
    return 0
  fi
  record_fail "$label" "2 回目の起動の後の状態が前回の完了と違う（${OUT_DIR}/${label}-completed.out と ${label}-after.out を参照）"
  return 1
}

# 段階 5 の続き: 同じ request-id の起動が 2 回目を走らせないことを、両モードで照合する
stage_idempotent_start() {
  run_idempotent_case "5-idempotent-editmode" 120 "${REQUEST_ID_PREFIX}-editmode" \
    run_tests_batch_editmode --full-names "Fixtures.EditMode.AllPassFixture.Pass_First"
  run_idempotent_case "5-idempotent-playmode" 300 "${REQUEST_ID_PREFIX}-playmode" \
    run_tests_batch_playmode --full-names "Fixtures.PlayMode.PlayModeFixture.Pass_AfterOneFrame" --async-tests true
}

# 段階 2: 未保存の変更も Prefab Mode も無いときの unsaved_state の応答の形を照合する。
# Test Framework の実行中は無題のシーンを数えないので、実行が残っていない状態で読む
check_unsaved_state() {
  local label="2-unsaved-state" actual
  if ! wait_batch_status "${label}-idle" 30 '.frameworkActive == false' false; then
    record_fail "$label" "テスト実行が残っている、または状態を読めない（${OUT_DIR}/${label}-idle.out を参照）"
    return 1
  fi
  if ! expect_exit "$label" 0 unity cmd wr.testrunner unsaved_state --json --timeout 30; then
    return 1
  fi
  actual="$(jq -cS . "${OUT_DIR}/${label}.out" 2>/dev/null)"
  if [ "$actual" != '{"prefabStage":null,"scenes":[]}' ]; then
    record_fail "${label} 応答" "実際=[${actual}]（${OUT_DIR}/${label}.out を参照）"
    return 1
  fi
  record_pass "${label} 応答"
}

# 段階 6: スキルが前提にしている Unity 側の挙動が、今も変わっていないかを確かめる
stage_unity_traps() {
  # testName にカンマ区切りで複数名を渡すと、どのテストにも一致しない（Pipeline 1.2 では「一致 0 件」として起動が断られ、
  # スクリプトは終了コード 1 を返す）。この罠があるためにバッチ専用コマンドを用意している。挙動が変わったら設計を見直す合図になる
  expect_exit "6-trap-comma-testname" 1 \
    bash "${SCRIPTS}/run-editmode-test.sh" "Fixtures.EditMode.AllPassFixture,Fixtures.EditMode.PrefixFixture" testName

  # testName は FullName に対する大文字小文字を区別しない部分一致で照合される。そのためクラスの
  # 完全名を渡しても、名前の先頭が同じ別クラス（PrefixFixtureExtra）まで実行される。
  # この罠があるため、スキルは単一テスト・クラスの実行に完全一致のバッチ実行を使う
  run_test_case "6-trap-testname-substring" editmode "total=2 passed=2 failed=0 skipped=0" \
    bash "${SCRIPTS}/run-editmode-test.sh" "Fixtures.EditMode.PrefixFixture" testName

  # バッチ実行は完全一致: 同じ相手に対して、指定した 1 件だけが実行される
  run_test_case "6-batch-exact-match" editmode "total=1 passed=1 failed=0 skipped=0" \
    bash "${SCRIPTS}/run-tests-batch-editmode.sh" "Fixtures.EditMode.PrefixFixture.Pass_Only"

  # test list の Mode でモードを裏取りする手順の前提: 同名クラスがモードごとに別々に列挙される
  local label="6-trap-list-tests-mode" em pm
  if ! run_saved "${label}-editmode" unity cmd test list --mode EditMode --json --timeout 30 \
    || ! run_saved "${label}-playmode" unity cmd test list --mode PlayMode --json --timeout 30; then
    record_fail "$label" "test list の呼び出しに失敗（${OUT_DIR}/${label}-*.out を参照）"
    return 1
  fi
  # unity CLI の --json の test list は 1 行 1 テストで出るので、-s で配列にまとめて読む
  em="$(jq -r -s '[.[] | select(.FullName | test("\\.SameNameFixture\\.")) | "\(.FullName)@\(.Mode)"] | sort | join(",")' \
    "${OUT_DIR}/${label}-editmode.out" 2>/dev/null)"
  pm="$(jq -r -s '[.[] | select(.FullName | test("\\.SameNameFixture\\.")) | "\(.FullName)@\(.Mode)"] | sort | join(",")' \
    "${OUT_DIR}/${label}-playmode.out" 2>/dev/null)"
  if [ "$em" = "Fixtures.EditMode.SameNameFixture.Pass_Only@EditMode" ] \
    && [ "$pm" = "Fixtures.PlayMode.SameNameFixture.Pass_Only@PlayMode" ]; then
    record_pass "$label"
    return 0
  fi
  record_fail "$label" "EditMode=[${em}] PlayMode=[${pm}]"
  return 1
}

# 段階 7: PlayMode の非同期実行（ドメインリロードを越えたポーリング）の集計を照合する。
# PlayMode は 1 回の実行に時間がかかるため、timeout とポーリング予算を広めに取る
stage_playmode() {
  if run_test_case "7-playmode-class" playmode "total=3 passed=2 failed=1 skipped=0" \
    bash "${SCRIPTS}/run-playmode-test.sh" "Fixtures.PlayMode.PlayModeFixture" testName 300 300; then
    expect_fail_line "7-playmode-class" "Fixtures.PlayMode.PlayModeFixture.Fail_Intentionally"
  fi

  run_test_case "7-playmode-batch" playmode "total=2 passed=2 failed=0 skipped=0" \
    bash "${SCRIPTS}/run-tests-batch-playmode.sh" \
    "Fixtures.PlayMode.PlayModeFixture.Pass_AfterOneFrame,Fixtures.PlayMode.SameNameFixture.Pass_Only" 300 300

  # 引数付きのメソッドをメソッドの FullName で指定し、全ケースが実行されるか
  # （Parameterized 2 ケース + SameName 1）
  run_test_case "7-playmode-batch-parameterized" playmode "total=3 passed=3 failed=0 skipped=0" \
    bash "${SCRIPTS}/run-tests-batch-playmode.sh" \
    "Fixtures.PlayMode.ParameterizedFixture.Increment_AddsOne,Fixtures.PlayMode.SameNameFixture.Pass_Only" 300 300

  # アセンブリ全体の実行。アセンブリ名と名前空間が一致しない固定台を使い、結果の FullName に
  # アセンブリ名が現れなくても結果として受け取れることを確かめる
  run_test_case "7-playmode-assembly-ns-mismatch" playmode "total=1 passed=1 failed=0 skipped=0" \
    bash "${SCRIPTS}/run-playmode-test.sh" "Fixtures.NamespaceMismatch.PlayMode" assembly 300 300
}

# 段階 9: アセンブリ・カテゴリ・除く完全名による絞り込み実行。除いたクラス・メソッド・カテゴリが実行されず、
# 名前の先頭が同じ別クラス（PrefixFixtureExtra）・別カテゴリ（SlowView）が巻き込まれないことを、件数とテスト名で確かめる
stage_filtered() {
  local em="${SCRIPTS}/run-tests-filtered-editmode.sh" pm="${SCRIPTS}/run-tests-filtered-playmode.sh"

  # クラスの完全名で除くと、そのクラスだけが除かれる（前方一致する PrefixFixtureExtra は残る）
  run_test_case "9-filtered-exclude-class" editmode "total=16 passed=14 failed=1 skipped=1" \
    bash "$em" --assembly Fixtures.EditMode --exclude Fixtures.EditMode.PrefixFixture \
    && expect_names "9-filtered-exclude-class" "Fixtures.EditMode.PrefixFixtureExtra.Pass_Only" "Fixtures.EditMode.PrefixFixture.Pass_Only"

  # メソッドの完全名で除くと、同じクラスの他のメソッドは残る
  run_test_case "9-filtered-exclude-method" editmode "total=16 passed=14 failed=1 skipped=1" \
    bash "$em" --assembly Fixtures.EditMode --exclude Fixtures.EditMode.MixedResultFixture.Pass_One \
    && expect_names "9-filtered-exclude-method" "Fixtures.EditMode.MixedResultFixture.Pass_Two" "Fixtures.EditMode.MixedResultFixture.Pass_One"

  # 引数付きメソッドはメソッドの完全名で除くと全ケース（4 件）が除かれる
  run_test_case "9-filtered-exclude-parameterized" editmode "total=13 passed=11 failed=1 skipped=1" \
    bash "$em" --assembly Fixtures.EditMode --exclude Fixtures.EditMode.ParameterizedFixture.Multiplier_DependsOnPhase

  # クラスに付けたカテゴリで除くと配下が除かれ、前方一致する別カテゴリ（SlowView）は残る
  run_test_case "9-filtered-exclude-category" editmode "total=15 passed=13 failed=1 skipped=1" \
    bash "$em" --assembly Fixtures.EditMode --exclude-category Slow \
    && expect_names "9-filtered-exclude-category" "Fixtures.EditMode.CategoryPrefixFixture.Pass_Only" "Fixtures.EditMode.CategorizedFixture.Pass_First"

  # アセンブリを省略し、カテゴリだけで含める（前方一致する別カテゴリは含まない）
  run_test_case "9-filtered-include-category" editmode "total=2 passed=2 failed=0 skipped=0" \
    bash "$em" --include-category Slow \
    && expect_names "9-filtered-include-category" "Fixtures.EditMode.CategorizedFixture.Pass_First" "Fixtures.EditMode.CategoryPrefixFixture.Pass_Only"

  # アセンブリ + 除くカテゴリ 2 つ + 除くクラスの組み合わせ（17 - Slow 2 - ExpectedFailure 1 - Parameterized 4）
  run_test_case "9-filtered-combined" editmode "total=10 passed=9 failed=0 skipped=1" \
    bash "$em" --assembly Fixtures.EditMode --exclude-category Slow,ExpectedFailure --exclude Fixtures.EditMode.ParameterizedFixture

  # 名前空間の完全名でも除ける（名前は実在するので止めず、何も残らないので 0 件）
  run_test_case "9-filtered-exclude-namespace" editmode "total=0 passed=0 failed=0 skipped=0" \
    bash "$em" --include-category Slow --exclude Fixtures.EditMode

  # 綴りを誤った名前（境界の無い前方一致）・存在しないカテゴリ・引数付きケースの名前は実行せずに止める
  expect_exit "9-filtered-not-found-name" 1 \
    bash "$em" --assembly Fixtures.EditMode --exclude Fixtures.EditMode.PrefixFix
  expect_exit "9-filtered-not-found-category" 1 \
    bash "$em" --include-category Slo
  expect_exit "9-filtered-reject-case-name" 1 \
    bash "$em" --exclude "Fixtures.EditMode.ParameterizedFixture.Multiplier_DependsOnPhase(First,2)"

  # PlayMode: アセンブリ 7 件から、カテゴリ Slow（1 件）と失敗するメソッド（1 件）を除く
  run_test_case "9-filtered-playmode" playmode "total=5 passed=5 failed=0 skipped=0" \
    bash "$pm" --assembly Fixtures.PlayMode --exclude-category Slow \
    --exclude Fixtures.PlayMode.PlayModeFixture.Fail_Intentionally --timeout 300 --poll-budget 300 \
    && expect_names "9-filtered-playmode" "Fixtures.PlayMode.PlayModeFixture.Pass_AfterOneFrame" "Fixtures.PlayMode.CategorizedPlayModeFixture.Pass_AfterOneFrame"

  # PlayMode で何も残らない組み合わせでも、ハング扱いにならず 0 件の結果として返る
  run_test_case "9-filtered-playmode-zero" playmode "total=0 passed=0 failed=0 skipped=0" \
    bash "$pm" --include-category Slow --exclude Fixtures.PlayMode --timeout 300 --poll-budget 300
}

# run-tests.sh の標準出力の SUMMARY 行が、期待どおりの順と件数で並んでいるかを照合する。
# 期待は 1 行ごとに "<editmode|playmode> total=N passed=N failed=N skipped=N" で渡す。
# 行の数も比べるので、片方の Mode が流れていない・余分に流れた場合も不一致になる
# 使い方: expect_summaries <ラベル> <期待の行...>
expect_summaries() {
  local label="$1" expected actual
  shift
  expected="$(printf '%s\n' "$@")"
  actual="$(sed -n 's/^SUMMARY mode=\([a-z]*\) \(total=[0-9]* passed=[0-9]* failed=[0-9]* skipped=[0-9]*\) .*/\1 \2/p' \
    "${OUT_DIR}/${label}.out")"
  if [ "$actual" != "$expected" ]; then
    record_fail "${label} SUMMARY" "期待=[${expected//$'\n'/ / }] 実際=[${actual//$'\n'/ / }]（${OUT_DIR}/${label}.out を参照）"
    return 1
  fi
  if grep -q '^MISMATCH ' "${OUT_DIR}/${label}.out"; then
    record_fail "${label} SUMMARY" "件数は期待どおりだが MISMATCH が出ている（${OUT_DIR}/${label}.out を参照）"
    return 1
  fi
  record_pass "${label} SUMMARY"
}

# run-tests.sh の標準出力に、指定した行がすべて（行全体の一致で）あるかを照合する
# 使い方: expect_lines <ラベル> <行...>
expect_lines() {
  local label="$1" line
  shift
  for line in "$@"; do
    if ! grep -qxF -- "$line" "${OUT_DIR}/${label}.out"; then
      record_fail "${label} 出力" "「${line}」の行が無い（${OUT_DIR}/${label}.out を参照）"
      return 1
    fi
  done
  record_pass "${label} 出力"
}

# 段階 10: テストの確認から要約までを 1 コマンドで行う run-tests.sh を照合する。
# 名前と Mode の確定、両 Mode にまたがる実行、アセンブリの指定に加えて、待ち時間より長い実行が「まだ実行中」で戻り、
# その間の次の起動が取り消さずに断られ、--resume で同じ実行の結果を受け取れることを確かめる
stage_run_tests() {
  local run="${SCRIPTS}/run-tests.sh" id=""

  expect_exit "10-short-name" 0 bash "$run" PrefixFixture \
    && expect_summaries "10-short-name" "editmode total=1 passed=1 failed=0 skipped=0"

  # 両方の Mode にある名前は、候補を両方出して 1 件も流さずに止まる
  expect_exit "10-ambiguous" 1 bash "$run" SameNameFixture \
    && expect_lines "10-ambiguous" "STOP resolve exit=1" \
      "  Fixtures.EditMode.SameNameFixture（EditMode）" "  Fixtures.PlayMode.SameNameFixture（PlayMode）"

  expect_exit "10-ambiguous-mode" 0 bash "$run" SameNameFixture --mode PlayMode \
    && expect_summaries "10-ambiguous-mode" "playmode total=1 passed=1 failed=0 skipped=0"

  expect_exit "10-mode-mismatch" 1 bash "$run" Fixtures.EditMode.PrefixFixture --mode PlayMode \
    && expect_lines "10-mode-mismatch" "STOP resolve exit=1" "  Fixtures.EditMode.PrefixFixture（EditMode）"

  expect_exit "10-cross-mode" 0 bash "$run" PrefixFixture PlayModeFixture \
    && expect_summaries "10-cross-mode" \
      "editmode total=1 passed=1 failed=0 skipped=0" "playmode total=3 passed=2 failed=1 skipped=0"

  expect_exit "10-assembly" 0 bash "$run" --assembly Fixtures.PlayMode \
    && expect_summaries "10-assembly" "playmode total=7 passed=6 failed=1 skipped=0"

  # 40 秒かかるテストを 15 秒の待ち時間で流すと、続きを待つ id を出して戻る
  if expect_exit "10-running" 5 bash "$run" SlowPlayModeFixture --wait 15; then
    id="$(sed -n 's/^RUNNING id=//p' "${OUT_DIR}/10-running.out")"
    if [ -n "$id" ]; then
      record_pass "10-running 出力"
    else
      record_fail "10-running 出力" "「RUNNING id=」の行が無い（${OUT_DIR}/10-running.out を参照）"
    fi
  fi
  if [ -z "$id" ]; then
    record_fail "10-refused" "10-running で実行中の id を得られなかったため、照合していない"
    record_fail "10-resume" "10-running で実行中の id を得られなかったため、照合していない"
    # 実行が残っていると後の段階に影響するので、終わりまで待つ。id を読めないので --resume は使えない
    wait_batch_status "10-running-drain" 120 '.frameworkActive == false' false || true
    return 1
  fi

  # 実行中の次の起動は、同じ id を示して断る。取り消していないことは、次の 10-resume が結果を受け取れることで確かめる
  expect_exit "10-refused" 1 bash "$run" PrefixFixture \
    && expect_lines "10-refused" "STOP previous-run exit=1" "RUNNING id=${id}"

  expect_exit "10-resume" 0 bash "$run" --resume "$id" \
    && expect_summaries "10-resume" "playmode total=1 passed=1 failed=0 skipped=0"
}

# 段階 8 で壊れた .cs を書き込む場所（TestProject/.gitignore で除外済み）
INJECTED_DIR="${PROJECT_PATH}/Assets/E2EInjected"

# 書き込んだコンパイルエラーの仕掛けを削除し、コンパイル状態を回復させる。
# 途中で失敗・中断しても TestProject が壊れたまま残らないよう、EXIT の trap からも呼ぶ
cleanup_injected() {
  if [ -e "$INJECTED_DIR" ] || [ -e "${INJECTED_DIR}.meta" ]; then
    rm -rf "$INJECTED_DIR" "${INJECTED_DIR}.meta"
    echo "後片付け: コンパイルエラーの仕掛けを削除し、コンパイル状態を回復させます" >&2
    if ! bash "${SCRIPTS}/ensure-compile-clean.sh" >/dev/null 2>&1; then
      echo "警告: 後片付け後のコンパイル確認が exit 0 になりませんでした。TestProject の状態を確認してください。" >&2
    fi
  fi
}

# 段階 8: コンパイルエラーを検出できること（exit 1）と、取り除いた後に回復すること（exit 0）を照合する
stage_compile_error() {
  mkdir -p "$INJECTED_DIR"
  cat >"${INJECTED_DIR}/E2EBrokenScript.cs" <<'CS'
// e2e/run-all.sh が一時的に書き込むコンパイルエラーの仕掛け。照合後に削除される
public class E2EBrokenScript
{
    private int broken = ;
}
CS
  expect_exit "8-compile-error-detected" 1 bash "${SCRIPTS}/ensure-compile-clean.sh"
  rm -rf "$INJECTED_DIR" "${INJECTED_DIR}.meta"
  expect_exit "8-compile-error-recovered" 0 bash "${SCRIPTS}/ensure-compile-clean.sh"
}

# 1.2.0 以降の 1.x かどうか（major が 1 で minor が 2 以上）。当てはまれば 0 を返す。
# 1.2.0-exp.1 のような 1.2.0 のプレリリースは、1.2.0 より古いので当てはまらない
is_pipeline_1_2_or_later() {
  case "$1" in 1.2.0-*) return 1 ;; esac
  [[ $1 =~ ^1\.([0-9]+)\. ]] || return 1
  # 10# は、先頭が 0 の数字を 8 進数と解釈させないため
  [ $((10#${BASH_REMATCH[1]})) -ge 2 ]
}

# package add の適用が終わるのを待つ。再コンパイルに伴う切断の間は読めないので、予算内で読み直す。
# 前の操作の完了を読み違えないよう、operation が add で、対象が今回の指定であるものだけを結果とする。
# 戻り値: 0=完了した / 1=失敗した、または予算内に完了しない
# 使い方: wait_package_add <パッケージの指定>
wait_package_add() {
  local identifier="$1" started=$SECONDS state
  while true; do
    run_saved "pipeline-switch-status" unity cmd package status --json --timeout 30 || true
    state="$(jq -r --arg argument "$identifier" \
      'if .operation == "add" and .argument == $argument then .status // empty else empty end' \
      "${OUT_DIR}/pipeline-switch-status.out" 2>/dev/null)"
    case "$state" in
      completed) return 0 ;;
      failed) return 1 ;;
    esac
    [ $((SECONDS - started)) -lt "$PIPELINE_ADD_BUDGET_SECONDS" ] || return 1
    sleep 2
  done
}

# --pipeline 指定時に、起動中の Editor の com.unity.pipeline を差し替えてコンパイル完了まで待つ
switch_pipeline() {
  local identifier="com.unity.pipeline@$1"
  echo "Pipeline を $1 へ一時的に差し替えます" >&2
  # ここから先は失敗しても manifest を戻す必要がある
  PIPELINE_SWITCHED=1
  # --wait は付けない。CLI が自分の引数として受け取り、適用されない（status が dry_run になる）ため
  if ! run_saved "pipeline-switch" unity cmd package add --name "$identifier" --confirm true --json --timeout 300 \
    || ! json_matches "pipeline-switch" '.status == "in_progress" or .status == "completed"'; then
    echo "${identifier} への差し替えを始められませんでした（${OUT_DIR}/pipeline-switch.out を参照）。" >&2
    return 1
  fi
  if ! wait_package_add "$identifier"; then
    echo "${identifier} への差し替えが完了しませんでした（${OUT_DIR}/pipeline-switch-status.out を参照）。" >&2
    return 1
  fi
  if ! bash "${SCRIPTS}/ensure-compile-clean.sh" 300 >"${OUT_DIR}/pipeline-switch-compile.out" 2>"${OUT_DIR}/pipeline-switch-compile.err"; then
    echo "差し替え後のコンパイルが確定しませんでした（${OUT_DIR}/pipeline-switch-compile.err を参照）。" >&2
    return 1
  fi
}

# 進行中のパッケージの操作（中断・時間切れで残った package add）が終わるのを待つ。適用の途中で manifest を戻すと、
# 後から終わった操作に書き換えられて、差し替えた版のまま残ることがあるため。
# 適用に伴う再コンパイルの間は読めないので、読めない間も待つ。終わらなくても、読めないままでも、予算が切れたら戻る。
# 待っている間に中断されたら、待つのをやめて戻る（manifest を戻す前にスクリプトが終わらないようにするため）。
# 後片付け自体が Ctrl+C で始まったときは、bash が次の Ctrl+C を後片付けの終わりまで保留するので、予算まで待つ
wait_package_operation() {
  local started=$SECONDS state="" interrupted=0
  trap 'interrupted=1' INT TERM
  while [ "$interrupted" -eq 0 ]; do
    run_saved "pipeline-restore-status" unity cmd package status --json --timeout 10 || true
    state="$(jq -r '.status // empty' "${OUT_DIR}/pipeline-restore-status.out" 2>/dev/null)"
    case "$state" in
      ""|in_progress) ;;
      *) break ;;
    esac
    if [ $((SECONDS - started)) -ge "$PIPELINE_SETTLE_BUDGET_SECONDS" ]; then
      echo "警告: パッケージの操作が終わったことを確かめられませんでした（package status=${state:-取得できず}）。このまま戻します。" >&2
      break
    fi
    sleep 2
  done
  trap 'exit 130' INT
  trap 'exit 143' TERM
}

# 差し替えた Pipeline を git の状態へ戻し、再解決とコンパイル完了まで待つ
restore_pipeline() {
  [ "$PIPELINE_SWITCHED" = "1" ] || return 0
  PIPELINE_SWITCHED=0
  wait_package_operation
  echo "後片付け: TestProject/Packages を git の状態へ戻し、パッケージを再解決します" >&2
  git -C "$REPO_ROOT" checkout -- TestProject/Packages/manifest.json TestProject/Packages/packages-lock.json
  # 照合の直後は Pipeline サーバーが再起動中で接続自体が失敗することがあるため、予算内で再試行する
  local elapsed=0 status=""
  until unity cmd package resolve --json --timeout 120 >/dev/null 2>&1; do
    if [ "$elapsed" -ge "$PIPELINE_POLL_BUDGET_SECONDS" ]; then
      echo "警告: package resolve に失敗しました。TestProject のパッケージ状態を確認してください。" >&2
      return 0
    fi
    sleep 2
    elapsed=$((elapsed + 2))
  done
  elapsed=0
  while [ "$elapsed" -lt "$PIPELINE_POLL_BUDGET_SECONDS" ]; do
    status="$(unity cmd package status --json --timeout 30 2>/dev/null | jq -r '.status // empty' 2>/dev/null || true)"
    case "$status" in completed|failed) break ;; esac
    sleep 2
    elapsed=$((elapsed + 2))
  done
  if [ "$status" != "completed" ]; then
    echo "警告: パッケージの再解決が完了しませんでした（package status=${status:-取得できず}）。" >&2
  fi
  if ! bash "${SCRIPTS}/ensure-compile-clean.sh" 300 >/dev/null 2>&1; then
    echo "警告: 再解決後のコンパイル確認が exit 0 になりませんでした。TestProject の状態を確認してください。" >&2
  fi
}

on_exit() {
  cleanup_injected
  restore_pipeline
}

report() {
  echo "----" >&2
  echo "E2E 集計: 一致 ${passed} 件 / 不一致 ${failed} 件（生の出力: ${OUT_DIR}）" >&2
}

main() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --pipeline)
        PIPELINE_VERSION="${2:-}"
        if [ -z "$PIPELINE_VERSION" ]; then
          echo "--pipeline には版を指定してください（例: --pipeline 1.2.0）。" >&2
          exit 2
        fi
        shift 2
        ;;
      *)
        echo "使い方: bash e2e/run-all.sh [--pipeline <版>]" >&2
        exit 2
        ;;
    esac
  done
  if [ -n "$PIPELINE_VERSION" ] && ! is_pipeline_1_2_or_later "$PIPELINE_VERSION"; then
    echo "${PIPELINE_VERSION} には切り替えられません（スクリプト群が 1.2.0 以降の 1.x 専用のため）。" >&2
    exit 2
  fi

  # 中断（Ctrl+C・kill）されても EXIT の trap を通して後片付けが走るようにする
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap on_exit EXIT

  mkdir -p "$OUT_DIR"
  rm -f "${OUT_DIR}"/*

  if ! check_connection; then report; exit 2; fi
  if [ -n "$PIPELINE_VERSION" ] && ! switch_pipeline "$PIPELINE_VERSION"; then report; exit 2; fi
  if ! expect_exit "1-check-editor-ready" 0 bash "${SCRIPTS}/check-editor-ready.sh"; then report; exit 2; fi
  if ! expect_exit "2-ensure-compile-clean" 0 bash "${SCRIPTS}/ensure-compile-clean.sh"; then report; exit 2; fi
  # dirty なシーンがあると、EditMode でも PlayMode でも保存確認ダイアログが出てテストが進まない（押すボタン次第でシーンが
  # 保存・破棄される）。照合の前提なので、dirty なら照合を打ち切る
  if ! expect_exit "2-check-dirty-scenes" 0 bash "${SCRIPTS}/check-dirty-scenes.sh"; then report; exit 2; fi

  check_unsaved_state

  # --- 段階 3 以降 ---
  stage_editmode
  stage_idempotent_start
  stage_unity_traps
  stage_playmode
  stage_compile_error
  stage_filtered
  stage_run_tests

  report
  [ "$failed" -eq 0 ]
}

main "$@"
