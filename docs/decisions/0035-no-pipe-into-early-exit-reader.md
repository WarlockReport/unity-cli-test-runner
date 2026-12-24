# ADR-0035: 文字列の判定で、途中で読むのをやめる読み手へパイプしない

## Status

Accepted (2026-12-24)

## Context

利用プロジェクトで、`run-tests-batch-playmode.sh` が次を出して終了コード 3 で終わる事例が繰り返し起きた（v1.0.2、macOS）。
テストは全件合格し、結果の JSON にも指定した名前が全て入っていた。数十件から数百件をまとめて流したときに起き、
起きたときの結果の大きさは 35KB から 69KB だった。

```
wr.testrunner batch_test_statusの結果に完全名「…」の手がかりが見当たりません（取り違えの疑い）。
```

照合は次の形で書かれていた。

```bash
if ! printf '%s' "$OWN_STATUS_PAYLOAD" | grep -qF "$trimmed"; then
```

結果は `extract_result_payload` が最後に `jq .` で整形するので、複数行になっている。`grep -q` は、最初に一致した行で
読むのをやめて終わる。続きをまだ書いている `printf` は SIGPIPE で落ちる（`PIPESTATUS` は `141 0`）。各スクリプトは
`set -o pipefail` なので、`grep` が成功していてもパイプライン全体が失敗になり、`!` で「見つからない」に反転する。
名前が結果の前のほうにあるほど起きやすく、改行の無い 1 行の JSON では `grep` が行の終わりまで読むため起きない。

約 114KB の結果（561 件）で、同じ条件の照合を 20 回ずつ試した結果である（利用プロジェクトでの実測）。

| 照合の形 | 探した名前 | 誤検知 |
| --- | --- | --- |
| `printf … \| grep -qF` | 先頭のテスト | 20 / 20 |
| `printf … \| grep -qF` | 末尾のテスト | 1 / 20 |
| `printf … \| grep -qF`（`jq -c` で 1 行にした結果） | 先頭のテスト | 0 / 20 |
| `grep -qF … <<<"$P"` | 先頭のテスト | 0 / 20 |

同じ形は、`_lib.sh` の testName の照合（`run_pipeline_test_async`）と、応答を分類する関数（`is_transient_pipeline_unreachable`・
`is_transient_busy`・`is_command_not_found`・`is_busy_blocked_by_dialog`・`is_main_thread_timeout`・
`is_queued_behind_other_command` ほか）にもあった。どれも、一致しているのに「一致しない」と読む向きに誤る。

このリポジトリで追加で確かめたこと（2026-12-24、モック `unity` CLI と約 300KB〜470KB の入力。bash 3.2）:

- `report_unity_cmd_failure` の `printf … | head -n 40 | sed …` は、判定ではなく文として書かれている。40 行を超える大きな応答では
  `head` が先に終わり、`set -e` によりスクリプトごと終了コード 141 で終わる。この関数は `exit 2`・`exit 3` の直前に呼ばれるので、
  終了コードの約束から外れた値が呼び出し元に届く
- 応答を分類する関数は、先頭行に目印があり後ろに約 350KB が続く入力で、全て「一致しない」（戻り値 141）を返した
- `printf … | jq -e` は、約 470KB の JSON で 20 回試して誤検知が 0 回だった。`jq` は入力を最後まで読む

## Decision

文字列の中身を判定・切り出しするときは、途中で読むのをやめる読み手（`grep -q`・`grep -m`・`head`）へパイプで渡さず、
ヒアストリング（`<<<"$var"`）で渡す。書き手のプロセスが無いので、読み手が先に終わっても落ちるものが無い。

直した箇所:

- `run-tests-batch-playmode.sh` の完全名の照合と、`_lib.sh` の `run_pipeline_test_async` の testName の照合
- `_lib.sh` の応答を分類する関数、`run_unity_cmd_resilient` のダイアログのコードの判定、`run_pipeline_test_async` の一致 0 件の判定
- `_lib.sh` の `report_unity_cmd_failure`（`head -n 40 <<<"$out" | sed …`）
- `e2e/run-all.sh` の `grep -m1`・`grep -q`・`grep -qxF`（固定台の出力は小さく実際には起きていないが、形を揃える）

`grep` の `-F`・`-i`・`-E`・`-x` とパターンは変えていない。結果の JSON と、終了コードの意味も変わらない。

`printf … | jq -e` は直さない。`jq` は入力を最後まで読むので、書き手が先に落ちることが無い。入力が JSON として壊れていれば
途中で終わるが、その場合の判定は元から「失敗」である。

採らなかった案:

- `set -o pipefail` を外す: スクリプト全体で、パイプの途中の失敗を見落とすようになる
- `grep -q` をやめて `grep … >/dev/null` にする: 最後まで読むので落ちないが、理由が形から読み取れず、後で `-q` に戻されやすい
- 結果を 1 行の JSON にしてから照合する: 起きなくなるが、行の長さに依存した偶然の回避であり、標準出力の形にも触れることになる

## Consequences

- 結果の大きさにかかわらず、名前が結果にあれば 0、無ければ 3 で終わる。大きな失敗応答を報告しても、終了コードは決められた値になる
- ヒアストリングは文字列の末尾に改行を 1 つ足す。行単位で探す `grep` と `head` の結果は変わらない
  （`report_unity_cmd_failure` の出力の行数も変わらないことを確かめた）。元が `printf '%s'` だった 3 か所
  （完全名の照合・testName の照合・一致 0 件の判定）は、空の入力が「0 行」から「空行 1 行」に変わる。照合する結果は
  取り出しに成功した JSON で空にならず、一致 0 件のパターンは空行に一致しないので、判定は変わらない
- 理由は `_lib.sh` の冒頭と各箇所のコメントに書いた。新しい判定を足すときも同じ形にする
- 回帰テストは `tests/large-output.test.sh`（ローカル専用）。直す前のスクリプトでは、先頭の名前の照合（バッチ・testName）、
  応答の分類、`report_unity_cmd_failure` のケースが毎回落ち、直した後は全て通る
- 既存の小さな fixture では、直す前でも通ってしまう。応答の大きさに依存する不具合は、大きな入力を作って確かめる必要がある
