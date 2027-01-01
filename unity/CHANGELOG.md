# Changelog

All notable changes to this package are documented in this file.

## [1.2.1] - 2027-01-01

Unity 側パッケージのコードに変更は無く、Claude Code プラグインと版を揃えるための更新。

### 同時に更新した Claude Code プラグイン（1.2.1）の変更

- テストの確認・名前の解決・実行・要約を 1 回で行う `run-tests.sh` を足し、スキルと専用サブエージェントの手順をこれに切り替えた。
  短い名前（`FooTest`・`FooTest.Run`）で指定でき、名前が 1 つでも確定できなければ、テストを流さずに候補を出す。
  既存の個別スクリプトの引数・出力・終了コードは変わらない
- 終了コード 5（まだ実行中。失敗ではない）を足した。長い PlayMode の続きは、流し直さずに `--resume <id>` で待つ
- `run-tests.sh` は、実行中のテストがあると、取り消さずに新しい依頼のほうを断る。取り消すのは `--replace <id>` の id が
  実行中のものと一致したときだけ（最後の確認の直後に始まった実行は防げない）。個別スクリプトは、これまでどおり取り消してから始める
- クラスを指定した依頼では、`[Explicit]` のテストは実行されず `Skipped` になる。以前の手順ではメソッドを並べて渡していたため、
  実行されていた。入れ子のクラスは含まれず、`NOTE` で知らせる
- テスト実行スキルの SKILL.md を短くし、切り分けのときだけ要る説明を `references/` に分けた
- 専用サブエージェント `unity-test-runner` が、利用側の CLAUDE.md・`.claude/rules/`・メモリを読まなくなった（Claude Code 2.1.271 以降）。
  守らせたい決まりは、依頼文に書く

## [1.2.0] - 2026-12-30

Claude Code プラグインも必ず 1.2.0 に揃えること。1.0.3 以前のプラグインと組み合わせると、EditMode のバッチ・絞り込み実行は、
テストを流さず、プラグインの更新を促す文を出して終了コード 2 で止まる（下の非同期化のため）。

### Changed

- **（破壊的変更）EditMode のコマンドを非同期にした**: `run_tests_batch_editmode` / `run_tests_filtered_editmode` は、PlayMode と同じく
  起動だけして `result: "running"` を返す。結果は `batch_test_status` をポーリングして読む。同期のままでは、応答を失ったときに
  結果を取り戻せず、送り直すと二重に実行されるため。この 2 本は `--request-id` が無いと、テストを始めずに断る
  （`errorCode: "REQUEST_ID_REQUIRED"`）。同期を前提にした古いプラグインが、起動の応答を「0 件」の結果と読むのを防ぐため
- **（破壊的変更）`com.unity.pipeline` 1.2.0 以降と `com.unity.test-framework` 1.4.0 以降が必須になった**: どちらかが無いか古い
  プロジェクトでは、本パッケージのコードはコンパイル対象から外れる。`com.unity.pipeline` 1.0.x を使い続ける場合は `#v1.0.3` に固定する。
  1.1.x に対応する版は無いので、1.2 へ上げる
- **未保存の変更があるシーンか、開いている Prefab Mode があると、テストを始めずに断る**（`errorCode: "UNSAVED_CHANGES"`。
  Prefab Mode は未変更でも断る）。Test Framework が保存確認のダイアログで Editor を止めるか、Prefab Mode を閉じて prefab を
  元の内容に戻すため
- **Test Framework の前の実行が終わっていなければ、テストを始めずに断る**（`errorCode: "PREVIOUS_RUN_ACTIVE"`）。前の実行が
  本パッケージのものなら、取り消したうえで断る。後片付けの途中で次を始めると、一時シーンの保存確認ダイアログで Editor が止まることがあるため
- EditMode のコマンドの `timeout` に、`unity cmd` の `--timeout` の値が届くようになった（型を `double` にした。以前は届かず、
  常に既定の 300 秒で打ち切っていた）

### Added

- 起動コマンド 4 本に引数 `--request-id` を足した。直近の実行と同じ ID で送り直しても、二重に実行されず、受け付け済みの応答を返す
- `wr.testrunner unsaved_state`: 未保存の変更があるシーンと、開いている Prefab Mode を返す。保存も破棄もしない
- `batch_test_status` の応答に `frameworkActive`（起動元を問わず、Test Framework の実行が残っているか）を足した。
  実行中の応答にも `requestId`・`mode`・`filterApplied` が入る
- 本パッケージのコマンドで始めた実行の間、Editor のウィンドウが背面にあっても更新が続くようにした。`com.unity.pipeline` の
  auto-tick は 1.1 から既定で無効になり、背面の EditMode の実行が遅くなっていた

### Fixed

- `batch_cancel_tests`・時間切れ・次の起動が、結果の収集をやめるだけでなく、Test Framework の実行そのものを取り消すようにした。
  以前は実行が残り、次の実行と重なって、前の実行の結果を今回の結果として返すことがあった
- 別のテスト実行（`test run`・Test Runner ウィンドウなど）が割り込んだとき、その結果を自分の結果として返さず、`error` で終わるようにした
- Test Framework が開始前に実行を失敗させたときや、保存確認ダイアログのキャンセルなどで実行が通知なしに消えたときに、
  `running` のまま残らず `error` で終わるようにした
- EditMode の実行が途中でドメインリロードをまたいでも、完了を受け取り、リロードの前の結果も含めて返すようにした

### 同時に更新した Claude Code プラグイン（1.2.0）の変更

- **`unity` CLI 1.4.0 以降が必須になった**。`check-editor-ready.sh` が版を確かめ、古ければ終了コード 3 で `unity self-update` を案内する
- テストの起動の応答を失っても、二重に実行しない。結果は実行の id で照合する。前回の結果との比較と、テスト名の手がかりによる
  確認（終了コード 3 の誤検知の原因になっていた）は廃止した
- 起動の前に、残っているテスト実行を取り消し、後片付けが終わるのを待つ。ドメインリロード中の切断で残っているかどうかを読めないときは、
  読めるまで待つ（最大 15 秒）
- `check-dirty-scenes.sh` が、開いている Prefab Mode も終了コード 1 で報告する。実行スクリプト 6 本も、未保存の変更か Prefab Mode で
  断られたら終了コード 1 を返す
- EditMode の実行スクリプトにもポーリング予算の引数を足した（省略時は `timeout` と同じ秒数）。予算は経過時間で測る
- `ensure-compile-clean.sh` が、リロードの起きないコンパイルを予算を使い切らずに完了とみなす。エラーが残ったままの再確認でも、
  エラーの内容を出す。Play Mode の中でコンパイルを断られたときは、Play Mode を終えるよう案内する（終了コード 2）。
  時間切れなどで残ったテスト実行がコンパイルを止めているときは、そのことを標準エラーに出す（取り消しはしない）
- テストが時間切れになった後に流し直すときの、残った実行の取り消し方をスキルの手順に加えた
- リロード中の `EDITOR_CONNECTION_REFUSED`・`EDITOR_NOT_READY`・`EDITOR_CONNECTION_LOST` も一時的な切断として扱う

## [1.0.3] - 2026-12-24

Unity 側パッケージのコードに変更は無く、Claude Code プラグインと版を揃えるための更新。

### 同時に更新した Claude Code プラグイン（1.0.3）の変更

- 結果が大きい（数十 KB 以上の）とき、テストが全件合格し結果に指定した名前が入っていても「手がかりが見当たりません」で
  終了コード 3 になることがあったのを直した（`run-tests-batch-playmode.sh` と、testName 指定の `run-playmode-test.sh`・
  `run-editmode-test.sh`）。照合を `printf … | grep -q` の形で書いていたため、`grep` が一致した行で読むのをやめると
  書き手が SIGPIPE で落ち、`set -o pipefail` により「見つからない」と読まれていた。パイプをやめて文字列を直接渡す形にした
- 大きな複数行の失敗応答を報告するとき、スクリプトが決められた終了コードではなく 141 で終わりうるのを直した。
  応答の分類（一時的失敗・busy・コマンド不在・ダイアログ等）の判定も同じ形に揃えた。結果の JSON と終了コードの意味は変わらない

## [1.0.2] - 2026-12-19

Unity 側パッケージのコードに変更は無く、Claude Code プラグインと版を揃えるための更新。

### 同時に更新した Claude Code プラグイン（1.0.2）の変更

- テストの前に未保存の変更がある（dirty な）シーンが見つかったとき、`editor save_all` で保存するのをやめ、
  EditMode も PlayMode もテストを流さずに、dirty なシーンの一覧を報告するようにした（判定は新しい `check-dirty-scenes.sh`）。
  保存すると実行時に計算された値がシーンや入れ子の prefab の上書き値として混ざることがあり、dirty なシーンは
  ユーザーが編集中の作業である可能性が高いため。保存するか破棄するかはユーザーに確かめる。Test Framework は EditMode でも
  保存確認のダイアログを出すため、PlayMode に限らず確かめる。ダイアログが出てしまったら Cancel で閉じる
- メインスレッド必須コマンドの失敗を、理由を見ずに「モーダルダイアログ」と報告することがあったのを直した。ダイアログと
  判定するのはタイムアウトのときだけにし、前のコマンドが終わらず始められなかった失敗は「前のコマンドがまだ終わっていない」と
  案内する（`check-editor-ready.sh`・`ensure-compile-clean.sh`・`check-dirty-scenes.sh`）

## [1.0.1] - 2026-11-13

### Fixed

- `ensure-compile-clean.sh` 等のスクリプトが、再コンパイル後のドメインリロード中に `unity` CLI が返す
  `PIPELINE_UNREACHABLE`（終了コード 12、「Pipeline server isn't reachable」）で exit 2（ハング扱い）になっていたのを、
  一時的な切断として待つようにした（Unity 側パッケージのコードに変更は無く、Claude Code プラグインと版を揃えるための更新）

## [1.0.0] - 2026-11-13

### Changed

- **`com.unity.pipeline` 1.0.0 以降専用にした**: `TestRunnerCli.asmdef` の `versionDefines` を `1.0.0` に上げた。
  1.0 未満の Pipeline が入っているプロジェクトでは、本パッケージのコードはコンパイル対象から外れる。
  0.10 を使い続ける場合は `#v0.10.0` に固定する（`unity` CLI も 1.0.0-beta.15 以前に戻す）
- **（破壊的変更）`wr.testrunner` コマンドの応答のキーを camelCase にした**: Pipeline 1.0 の `test run` / `test status` に揃えた。
  `Summary` → `summary`（`Total` → `total` 等）、`Results[]` → `results[]`（`FullName` → `fullName`、`Status` → `status`、
  `Duration` → `duration`、`Message` → `message`、`StackTrace` → `stackTrace`）、`Duration` → `duration`、`Mode` → `mode`、
  `FilterApplied` → `filterApplied`、`RequestId` → `requestId`。`batch_test_status` の `results[]` も camelCase になった
- 同期の EditMode コマンド（`run_tests_batch_editmode` / `run_tests_filtered_editmode`）の結果に `status: "completed"` を付けた
  （`test status` の完了状態と同じ形で読めるようにするため）
- 旧版が書いた PascalCase のステータスファイル（`Temp/testrunner_cli_batch_status.json`）が残っていても、
  `batch_test_status` はそれを結果として返さず `status: "malformed"` を返す

### 同時に更新した Claude Code プラグイン（1.0.0）の変更

- `unity` CLI 1.0.0 以降専用にした。CLI 1.0 の `--json` が結果だけを出す（エンベロープが無い）形を読み、
  終了コード（12・13・17・18 等）で失敗の種類を判定する。古い CLI・旧版の UPM パッケージは版のずれ（終了コード 3）として案内する
- `run-editmode-test.sh` も `test run --async-tests` + `test status` のポーリングで結果を読む（CLI 1.0 の同期 `test run` は
  summary の無い結果しか返さないため）。すべてのスクリプトの出力が同じ camelCase の形になった
- 一致するテストが無いとき、`run-editmode-test.sh` / `run-playmode-test.sh` は終了コード 1 を返す
- 結果を持たない終端状態（error / cancelled）は、ポーリング予算を待たずに終了コード 2 を返す
- モーダルダイアログ（unity CLI の終了コード 18）を、`ensure-compile-clean.sh` は終了コード 4、テスト実行スクリプトは終了コード 2 で報告する

## [0.10.0] - 2026-11-08

### Changed

- **`com.unity.pipeline` 0.10.0-exp.1 以降専用にした**: `TestRunnerCli.asmdef` の `versionDefines` を `0.10.0-exp.1` に上げた。
  0.9 以前の Pipeline が入っているプロジェクトでは、本パッケージのコードはコンパイル対象から外れる。
  0.9 を使い続ける場合は `#v0.9.2` に固定する
- **（破壊的変更）`wr.testrunner` コマンドの引数名を kebab-case にした**: Pipeline 本体の引数名が 0.10 で kebab-case
  （`--filter-type` 等）になったのに揃えた。`full_names` → `full-names`、`async_tests` → `async-tests`、
  `include_categories` → `include-categories`、`exclude_categories` → `exclude-categories`、`exclude_names` → `exclude-names`。
  `assembly`・`timeout`、コマンド名、応答 JSON は変えていない。引数は宣言どおりの名前でしか受け付けられないため、
  旧名で呼ぶと `has no parameter --full_names. Did you mean --full-names?` のように拒否される
- 引数名を含むメッセージ（`FilterApplied` の表記、入力エラーの案内）も新しい引数名にした

### 同時に更新した Claude Code プラグイン（0.10.0）の変更

- Pipeline 本体の `test run` を `--filter-type` / `--async-tests` で呼ぶ
- コンパイル完了の判定を、0.10 で `editor status` に加わったドメインリロード回数（`codeLoadCount`）で行い、
  待ち時間を縮めた（2 回連続の安定確認と 3 秒間隔のポーリングをやめた）
- 引数名の不一致（`has no parameter --`）を、ハング（終了コード 2）ではなく版の組み合わせのずれ（終了コード 3）として報告する

## [0.9.2] - 2026-11-03

### Added

- **絞り込み実行のコマンドを追加した**: `wr.testrunner run_tests_filtered_editmode` と `wr.testrunner run_tests_filtered_playmode`。
  基準のアセンブリ（`assembly`）・含めるカテゴリ（`include_categories`）・除くカテゴリ（`exclude_categories`）・除く完全名
  （`exclude_names`）を組み合わせて、1 回の実行で絞り込む。名前・カテゴリ・アセンブリはすべて完全一致で照合する
  （カテゴリは大文字小文字を区別し、アセンブリは区別しない）。除く完全名はクラス・メソッド・名前空間のいずれでもよく、
  そのノードの配下がすべて除かれる。PlayMode 版は `async_tests` が必須で、完了確認は従来どおり `wr.testrunner batch_test_status` で行う。
- **PlayMode の実行に `RequestId` を付けた**: `run_tests_filtered_playmode` の起動応答の `RequestId` と、完了ステータス
  （`batch_test_status`）の `requestId` が一致することで、前回の実行結果を読んでいないことを確かめられる。
  `run_tests_batch_playmode` の完了ステータスにも `requestId` が入る（起動応答の形は変えていない）。

### Changed

- `TestExecutionResponse` に `RequestId` を追加した（PlayMode の絞り込み実行の起動応答だけが値を持ち、他は null）。

## [0.9.1] - 2026-10-25

### Changed

- Unity 側のコードに変更は無い。プラグイン側の修正に合わせて版番号を揃えた（引数が 2 つ以上ある `[TestCase]` のテストを、
  他のテストと一緒にバッチ実行で指定できなかった問題への対応。プラグインはケースの FullName ではなくメソッドの FullName を渡す）。

## [0.9.0] - 2026-10-24

### Changed

- **`com.unity.pipeline` 0.9.0-exp.1 以降が必須になった**（0.8.0-exp.1 以前は非対応。0.8 を使うプロジェクトは `#v0.8.0` に固定する）。
  0.9 でコマンドが「グループ + 名前」に再編され、2 引数の `[CliCommand(name, description)]` が 0.9.0 で非推奨
  （Obsolete 警告）になったため、0.9.0 / 0.9.1 の両方で警告の出ない 3 引数形式に書き換えた。
- **コマンドを `wr.testrunner` グループへ移した**。呼び出し名が変わる（引数名と応答 JSON の形は変わらない）:
  `run_tests_batch_editmode` → `wr.testrunner run_tests_batch_editmode`、`run_tests_batch_playmode` →
  `wr.testrunner run_tests_batch_playmode`、`batch_test_status` → `wr.testrunner batch_test_status`、
  `batch_cancel_tests` → `wr.testrunner batch_cancel_tests`。グループ名に `wr` を付けるのは、0.9 ではコマンド名が
  重複すると後から登録された側が拒否され、本体のコマンドが残るため。
- **Unity 6000.3 が必須になった**（`package.json` の `unity` を 6000.0 から 6000.3 へ）。対象とする Unity を LTS の版に限り、
  検証している 6000.3 だけを対応と表示するため。6000.0〜6000.2 のプロジェクトには導入できなくなる。
- `TestRunnerCli.asmdef` の `versionDefines` に `com.unity.pipeline` 0.9.0-exp.1 以上の条件を付けた。0.9 未満の Pipeline が
  入っているプロジェクトでは本パッケージのコードがコンパイル対象から外れ、プロジェクトのコンパイルを壊さない。

## [0.8.0] - 2026-10-24

### Changed

- **版番号の付け方を変えた（コードの変更はない）**。0.4.0 と同じ内容のまま、版を 0.8.0 に上げた。
  以後、版の前 2 桁（major.minor）は対応する `com.unity.pipeline` の版を、末尾（patch）は本リポジトリ側の
  修正番号を表す。Claude Code プラグイン `wr-unity-cli-tools` も同じ版番号で揃え、リリースごとに共通の
  git タグ `vX.Y.Z` を打つ。本版は `com.unity.pipeline` 0.8.x 向けで、git URL の末尾に `#v0.8.0` を付けると
  この版に固定できる。

## [0.4.0] - 2026-10-04

### Changed

- **`com.unity.pipeline` 0.8.0-exp.1 以降が必須になった**（0.7.0-exp.1 以前は非対応・未検証）。
  0.8 で `CliCommandAttribute`/`CliArgAttribute` が `Unity.Pipeline` アセンブリから
  `Unity.Pipeline.Attributes` アセンブリへ移った（名前空間 `Unity.Pipeline.Commands` は変わらない）ため、
  `TestRunnerCli.asmdef` の `references` に `Unity.Pipeline.Attributes` を追加した。
- **`batch_test_status` の `data.result` がネイティブなJSONオブジェクトになった**（従来はJSON文字列として
  二重エンコードされていた）。0.8 で本体の `recompile_status`/`test_status` などが同じ形に揃えられたのに
  合わせた。ステータスファイルが空・パース不能・書き込み途中の場合は例外にせず
  `{"status":"malformed","raw":"<読んだ文字列>"}` を返す。中身のキー（`status`/`duration`/`summary`/`results`）は変わらない。

## [0.3.0] - 2026-09-21

### Changed

- **`com.unity.pipeline` 0.7.0-exp.1 以降が必須になった**（0.6.0-exp.1 以前は非対応）。
  0.7 で `get_console_logs` が削除され、Claude Code プラグイン側のコンパイルエラー判定が
  `recompile_status` の `failed`/`compilationFailed` を一次情報とする形に変わったため。**本パッケージの C# コードに変更はない** — 0.6 と 0.7 のソースを直接比較し、
  `CliCommandAttribute`/`CliArgAttribute` が `Unity.Pipeline` アセンブリにバイト単位で同一のまま
  残っていること、`CommandExecutionResponse`/`BaseResponse` が public のままであること、
  `TestCommands.cs`/`TestResultCollector.cs`/`PipelineTestRunner.cs` に差分が無いことを確認済み。
  `TestRunnerCli.asmdef` の `references` も変更不要。前提版が変わったことのみを記録するための
  バージョン更新である。

## [0.2.0] - 2026-09-06

### Changed

- **`com.unity.pipeline` 0.6.0-exp.1 以降が必須になった**（0.5.0-exp.1 以前は非対応）。
  0.6 で `Unity.Pipeline.Editor.Testing.TestResultCollector` / `Unity.Pipeline.TestExecutionResponse` /
  `TestSummary` / `TestResult` が `internal` 化されたため、同等の型を本パッケージ側に持つように変更した。
  基底の `Unity.Pipeline.Models.CommandExecutionResponse` は 0.6 でも public のままなので、
  公式ドキュメントが正規の作法として挙げる「`CommandExecutionResponse` を継承した独自モデルを返す」形に沿う。
  コマンド名・引数・レスポンスJSONの形は 0.1.0 から変わっていない。

## [0.1.0] - 2026-08-15

### Added

- 初回リリース。
- `run_tests_batch_editmode` / `run_tests_batch_playmode` / `batch_test_status` / `batch_cancel_tests` の4つのPipelineカスタムコマンド。
