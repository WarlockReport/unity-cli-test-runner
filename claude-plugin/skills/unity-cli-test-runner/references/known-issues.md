# 既知の罠

コマンドはスクリプトの名前だけで書いている。実行するときは、SKILL.md のコマンドと同じ `scripts/` の絶対パスを前に付ける。

- `unity cmd status` というコマンドは**存在しない**（実行すると `Command Not Found` になり、`editor status`・
  `package status` など `status` を名前に持つコマンドの候補が返るだけ）。起動中エディタの一覧（port）を見るのは `cmd` を経由しない `unity status`。
  接続済みエディタ個別のコンパイル状況（`compiling`/`domainReloadInProgress`等）を確認したい
  場合は `unity cmd editor status --timeout 30` を使う
- `--filter-type` に指定できる値は `testName` / `assembly` / `category` の3つのみ。`FullName` や
  `class` といった文字列は**存在せずエラーになる**（実地検証済み、2026-12-30:
  `--filter-type expects TestFilterType, but got 'class'. Valid values: TestName, Assembly, Category.`）
- **`--filter-type testName` と `assembly` は、大文字小文字を区別しない部分一致で照合される**
  （`com.unity.pipeline` 0.8.0-exp.1 のソースと実測で確認、2026-10-15。`testName` は各テストの
  `FullName`、`assembly` はアセンブリ名に対して部分文字列を含むかを見る）。そのため、クラスの完全名
  `Ns.FooTests` を渡しても `Ns.FooTestsExtra` のメソッドまで、単一テストの完全名 `Ns.FooTests.Run` を
  渡しても `Ns.FooTests.RunTwice` まで実行される。TestProject での検証中に、`PrefixFixture` を
  指定したところ `PrefixFixtureExtra` まで実行された事例を確認した。単一テスト・クラス一括の実行は、
  `test list` で得た完全一致の `FullName` の一覧を `wr.testrunner run_tests_batch_editmode`/`wr.testrunner run_tests_batch_playmode`
  （`Filter.testNames` 配列に完全一致名を直接詰める専用コマンド。実測で完全一致を確認済み）に
  スクリプト経由で渡して行う
- `--filter-type testName` に**カンマ区切りで複数の完全名を渡すと、どのテストにも一致しない**（部分一致の照合で
  カンマを含む `FullName` が存在しないため。「一致 0 件」として起動が断られる。実地検証済み、2026-12-30）。
  複数の完全名の集合はバッチスクリプトで実行する
- 引数付きのケース（`[TestCase]` 等）の `FullName` は、NUnit が引数をカンマ区切りで名前に入れる
  （`Ns.Class.Method(First,2)`）。バッチ実行の一覧もカンマ区切りなので、ケースの `FullName` を渡すと
  名前の途中で割れ、どのテストにも一致しない断片になる。EditMode ではエラーにならず、そのケースだけが
  実行されないまま他のテストの結果が返る（実地検証済み、2026-10-25）。これを防ぐため、バッチスクリプトは
  括弧を含む名前を受け取ると実行せずに終了コード 1 で終わる。メソッドの `FullName`（`Ns.Class.Method`）を
  渡せば、そのメソッドの全ケースが完全一致で実行される（`individual-scripts.md` のステップ2参照）
- `--filter-type category` は、カテゴリ名の完全一致（大文字小文字を区別しない）で照合され、**含めるカテゴリを
  1 つしか指定できない**（除く指定・複数指定・アセンブリとの組み合わせはできない）（実地検証済み、2026-11-03）。
  カテゴリで絞るときは、含める・除くを複数組み合わせられ、アセンブリとも組み合わせられる絞り込み実行スクリプト
  （`run-tests-filtered-editmode.sh` / `run-tests-filtered-playmode.sh`）を使う
- `test list` の `Categories` は、カテゴリの無いテストでは `["Uncategorized"]`、クラスに付けたカテゴリは
  配下の各メソッドの `Categories` に現れる（実地検証済み、2026-11-03）
- 絞り込み実行スクリプトの照合（実地検証済み、2026-11-03）: カテゴリは**大文字小文字を区別する**完全一致
  （`Slow` で `SlowView` も `slow` も当たらない。`--filter-type category` と区別の有無が異なる点に注意）。
  アセンブリは大文字小文字を区別しない完全一致（`--filter-type assembly` と違い、名前を部分文字列として含む
  別アセンブリを巻き込まない）。除く名前はクラス・メソッド・名前空間の `FullName` の完全一致で、そのノードの
  配下がすべて除かれる。スクリプトは実行前に `test list` で名前の実在を確かめるが、そのとき除く名前は
  「`FullName` と完全一致するか、名前の直後が `.` か `(` で続くテストがある」ものを実在とみなす
- コンパイル完了直後・PlayMode突入直後のドメインリロード中（通常1〜2秒）は、Pipelineサーバーが一時的に落ちて `unity cmd` が
  失敗する。**エディタが未起動という意味ではなく**、リロードの完了とともに復帰する。主な現れ方は次のとおり
  - `No Unity Editor instances found with reachable Pipeline servers.`（実地検証済み、2026-08-21）
  - `EDITOR_NOT_RUNNING`（終了コード 12。`No Pipeline instance found for project: ... Make sure Unity Editor is running`。実地検証済み、2026-11-13）
  - `PIPELINE_UNREACHABLE`（終了コード 12。利用プロジェクトでの実測、2026-11-13）
  - `EDITOR_CONNECTION_REFUSED`（終了コード 12。`Cannot connect to Unity Editor Pipeline server`。利用プロジェクトでの実測、2026-12-30）
  - `EDITOR_NOT_READY`（終了コード 14。`did not accept '<グループ>' within Ns`。実地検証済み、2026-12-30）
  - `the Editor closed the connection ...`（終了コード 6。実地検証済み、2026-11-13）、`EDITOR_CONNECTION_LOST`（実地検証済み、2026-12-30）

  スクリプトはこれらを一時的失敗として有限の予算でリトライするので、ふつうは意識しなくてよい。`unity cmd` を直接叩いて
  遭遇したときは、「未接続」と即断せず数秒待って再試行する。ただし最後の行の 2 つは、コマンドが届いて**実行されたあとで応答だけが
  失われた**可能性がある（busy を示す終了コード 17 `EDITOR_BUSY` も同じ。17 は実機では未確認）。バッチと絞り込みのスクリプトは
  同じ id で送り直すので二重に実行されず、アセンブリ指定のスクリプトは、始まっていないと確かめられたときだけ 1 回送り直す
- アセンブリ指定のスクリプトは、起動の応答を失っている間に別の利用者が `test run` を始めると、その実行を自分のものとして追う
  （応答から見分けられない）。バッチと絞り込みのスクリプトでは起きない
- `unity` CLI の `--json` は結果だけを出す（`success`/`command`/`data`/`target` の外枠は無い。実地検証済み、2026-11-13）。
  配列を返すコマンド（`test list`）は 1 行 1 オブジェクトで出る。`{success:false, data, errors:[...]}` の形で出るのは、接続不能・
  切断など CLI 側のエラーだけ。コマンドが見つからない（終了コード 13）・引数の誤り（終了コード 2）は標準出力が空で、理由は標準エラーに平文で出る
- 失敗したテストを含む `test status` の完了や、自前コマンドの `success:false` の結果は終了コード 6 で返る（実地検証済み、2026-12-30）。
  結果は標準出力に出ているので、`unity cmd` を手で叩いたときも、終了コードだけで「失敗」と読まないこと
- PlayMode の結果が返った直後の 1〜2 秒は、Test Framework の一時シーン `Assets/InitTestScene….unity` が残る
  （実地検証済み、2026-12-30）。直後の `git status` に現れるので、コミットに含めない
- PlayMode への突入の途中での取り消しや、ほかの実行の割り込みがあると、開いていたシーンが無題のシーンに変わることがある
  （実地検証済み、2026-12-30）。PlayMode 同士の割り込みの後は、一時シーン `InitTestScene…` が dirty のまま残る。
  次の実行が未保存の変更として断られ、一覧がこの一時シーンだけなら、破棄してよいことを添えてユーザーに片付けてもらう
- Play Mode の中で EditMode のテストを始めると、自前のコマンド（バッチ・絞り込み）の実行は Test Framework のエラーで `error` に
  なる（実地検証済み、2026-12-30。スクリプトは終了コード 2）。アセンブリ指定の場合は未確認。どちらも、ユーザーに Play Mode を
  終えてもらってから流す
- `individual-scripts.md` のステップ2でクラス名を単純な部分一致（`contains`）でgrepすると、対象クラス名が別クラス名の末尾に
  含まれるだけのケースを誤って候補に含めてしまう（実地確認済み、2026-08-22。別プロジェクトでの
  検証中に、`FooTest`を検索したところ無関係な`BarFooTest`のメソッドまで一致し、候補数を誤カウント
  した事例を確認した）。クラス境界（前後がドット、またはクラス名が文字列の先頭）を
  考慮した一致を使うこと（ステップ2の該当箇所参照）
- コード修正（テストコード自体を含む）で `.unity`（Scene）/`.prefab` ファイルを直接書き換えると、
  それがUnity Editor上で開かれていた場合、Unityが外部からの変更を検知して「Reload/Ignore」等の
  外部変更確認モーダルダイアログを表示する（Prefabモードで編集中のPrefabも同様）。このダイアログは
  メインスレッドを塞ぐため、以降の `editor status` 等メインスレッド必須コマンドがタイムアウトする。
  `ensure-compile-clean.sh`/`check-editor-ready.sh` はこれを「ダイアログブロック」（真のハングとは
  別）として検知し、専用の終了コード（`ensure-compile-clean.sh` は `exit 4`、`check-editor-ready.sh`
  は `exit 1`）で報告するため、原因がシーンかプレハブかを問わずハング扱いにはならない。
  ただし発生自体を防げるわけではないので、テスト対象プロジェクトで `.unity`/`.prefab` を編集する
  作業では、対象がUnity上で開かれていないか（開いていれば閉じるかリロードしてもらうか）を
  事前に意識しておくとダイアログの発生自体を避けられる
- コンソールの内容は `console get`（引数: `--tail`（既定100）/ `--level log|warn|error`（**下限** severity）/ `--since` /
  `--since-session`）で読む。`get_console_logs` というコマンドは存在しない。過去セッションの cursor を渡すと、空ではなく
  `reset=true` / `dropped=true` 付きの末尾が返る。件数だけを見て判断しない
- `console clear` をすると、コンパイルエラーが残ったままでも、続く `console get` は 0 件になる（実地検証済み、2026-12-30）。
  **`console get` の `entries` が空でも「エラー無し」とは限らない。** コンパイルエラーの有無と内容は、
  `script recompile_status` の `failed` と `errors` で見る
- `script recompile_status` の `compilationFailed` は、メインスレッドで2秒以内にサンプリングできた場合にのみ有効で、古ければ
  false に倒れる。逆に、エラーを直した直後はリロードが済むまで true のまま残る。手で読むときは、エディタが落ち着いてから
  `failed` とあわせて見る
