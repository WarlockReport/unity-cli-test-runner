# Unity CLI Test Runner (Unity Package)

`com.unity.pipeline` パッケージ向けに、EditMode/PlayModeテストを名前の一覧や絞り込み条件でまとめて実行するためのカスタムコマンドを追加するEditor専用パッケージです。

## 前提条件

- Unity 6000.3（LTS）以降（`package.json` の `unity` で 6000.3 を要求する。6000.0〜6000.2 のプロジェクトには導入できない）
- `com.unity.pipeline` パッケージ（**1.2.0 以降の 1.x**）が対象プロジェクトに導入済みであること
- `com.unity.test-framework` パッケージ（**1.4.0 以降**）が対象プロジェクトに導入済みであること。`com.unity.pipeline` 1.2 は
  これを依存に含まない。1.4.0 が下限なのは、実行の取り消しに使う API（`TestRunnerApi.CancelTestRun`）が 1.4.0 で入ったため

どちらかが無いか古いプロジェクトでは、本パッケージのコードはコンパイル対象から外れます（プロジェクトのコンパイルは壊しません。
`TestRunnerCli.asmdef` の `versionDefines` と `defineConstraints` による）。古い版の `com.unity.pipeline` を使い続ける場合は、
対応するタグに固定してください（下記）。

どちらも本パッケージの `dependencies` には含めていません。どの版を入れるかは、対象プロジェクト側で選ぶものだからです。

## インストール

Unity Editor の Package Manager → `+` → `Add package from git URL...` に以下を入力します。

```
https://github.com/WarlockReport/unity-cli-test-runner.git?path=/unity
```

特定の版に固定するには、末尾に `#<タグ>` を付けます（例: `...?path=/unity#v1.2.0`）。版の前 2 桁は対応する
`com.unity.pipeline` の版を表します。Claude Code プラグインも同じタグに揃えてください。対応表と手順はリポジトリ直下の
`README.md` を参照してください。

## 追加されるコマンド

すべて `wr.testrunner` グループに登録されます（`unity cmd wr.testrunner <コマンド> ...` で呼ぶ。
`unity cmd wr.testrunner` でグループのコマンド一覧を表示できます）。

| コマンド | 用途 |
| --- | --- |
| `run_tests_batch_editmode` / `run_tests_batch_playmode` | 完全名(FullName)のカンマ区切りの一覧（`--full-names`）を、1 回の実行でまとめて流す |
| `run_tests_filtered_editmode` / `run_tests_filtered_playmode` | アセンブリ（`--assembly`）・含めるカテゴリ（`--include-categories`）・除くカテゴリ（`--exclude-categories`）・除く完全名（`--exclude-names`）で絞り込んで流す |
| `batch_test_status` | 上の 4 本で始めた実行の状況と結果を返す |
| `batch_cancel_tests` | 上の 4 本で始めた実行を取り消す（`com.unity.pipeline` 本体の `test cancel` は、この実行には作用しない） |
| `unsaved_state` | 未保存の変更があるシーンと、開いている Prefab Mode を返す。保存も破棄もしない |

### 実行のしかた

起動コマンド 4 本は、EditMode・PlayMode とも起動だけして `result: "running"` を返します。結果は `batch_test_status` をポーリングして
読みます。PlayMode の 2 本には `--async-tests true` が必須です。

- `--request-id <ID>`: 実行を識別する ID。EditMode の 2 本では必ず渡します（無ければ、テストを始めずに断ります）。PlayMode の 2 本は、
  省略すると自動で作ります。応答の `requestId` に入るので、`batch_test_status` の `requestId` と照合してください。
  直近の実行と同じ ID で送り直すと、新しい実行を始めずに受け付け済みの応答を返すので、応答を受け取れなかったときに
  そのまま送り直せます
- `--timeout <秒>`: EditMode の 2 本では、テストの実行を打ち切る秒数にもなります（既定 300）。PlayMode の 2 本は打ち切りません
- 実行の間は、Editor のウィンドウが背面にあっても更新が続くようにします。`com.unity.pipeline` の auto-tick の設定は変えません

起動を断ったときは `success: false` で、`error` に理由が入ります。次の 3 つは `errorCode` で見分けられます。

| `errorCode` | 意味 |
| --- | --- |
| `REQUEST_ID_REQUIRED` | EditMode の起動に `--request-id` が無い。Claude Code プラグインが 1.0.3 以前なら、1.2.0 以降に上げる |
| `UNSAVED_CHANGES` | 未保存の変更があるシーンか、開いている Prefab Mode がある。何も変えずに断る |
| `PREVIOUS_RUN_ACTIVE` | Test Framework の前の実行が終わっていない。前の実行が本パッケージのものなら、取り消したうえで断る。`batch_test_status` の `frameworkActive` が `false` になってから送り直す |

`batch_test_status` の `status` は `running`・`completed`・`error`・`cancelled`・`no_tests`・`malformed`（ステータスファイルを読めない）の
いずれかです。`completed` なら `duration`・`summary`・`results[]` が入ります。`frameworkActive` は、起動元を問わず
Test Framework の実行（取り消した後の後片付けを含む）が残っていれば `true` です。実行中に別のテスト実行が割り込むと、
結果を確定できないので `error` で終わります。

対応するClaude Codeスキル（`claude-plugin/skills/unity-cli-test-runner`）と組み合わせて使うことを想定しています。
単体で `unity cmd` から直接呼び出すこともできます。
