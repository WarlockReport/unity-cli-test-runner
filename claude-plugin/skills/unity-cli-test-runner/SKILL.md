---
name: unity-cli-test-runner
description: Unity CLI（`~/.unity/bin/unity cmd`、Pipelineサーバー経由で起動中エディタに接続）が使える状態で、コード修正後にUnityのテスト（EditMode/PlayMode）を絞り込み実行して結果を確認する。ユーザーが「テストを実行して」「直ったか確認して」のように検証を依頼したとき、あるいはTDD系スキル（test-driven-development, verification-before-completion等）が検証ステップを必要とするときは、明示的に指示されていなくても必ずこのスキルを使うこと。コントローラー本体（メインセッション）、または専用の `unity-test-runner` サブエージェントのみが使用し、他の実装サブエージェントへの委任は行わない。
---

# Unity CLI テスト実行

`unity cmd`（Pipelineサーバー経由、`unity status`で見える起動中エディタに接続）を使い、
コード修正後のテスト実行を絞り込み付きで自動化する。

**テストのPass/Fail確認までは不要で、コンパイルエラーの有無だけを確認したい場合**は、このスキルでは
なく `unity-compile-check` スキルを使う（実装サブエージェントからも直接呼び出せる）。

**このスキルはコントローラー本体（メインセッション）、または専用の `unity-test-runner` サブエージェントのみが使う。
他の実装サブエージェントへのディスパッチ文にテスト実行（このスキル経由を含む）を指示しない。**

## 前提

- 対象Unityプロジェクトの `com.unity.pipeline` は **1.0.0 以降**、`unity` CLI は **1.0.0 以降**であること。
  CLI 1.0 は `--json` の出力から `success`/`data`/`target` の外枠（エンベロープ）を外して結果だけを出し、
  Pipeline 1.0 はテスト結果のキーを camelCase にした。スクリプトはこの形だけを読む（古い CLI・古い UPM パッケージでは
  終了コード 3 で版のずれを報告する）。0.10 を使い続ける場合は README の版固定の手順に従う
- 各コマンドには必ず明示的な `--timeout <秒>` を付ける
- エディタの起動確認はワークフローのステップ0（`${CLAUDE_SKILL_DIR}/scripts/check-editor-ready.sh`）で行う
- 本ドキュメントのコマンドに書かれたパスは、スキルの読み込み時にこのスキルのディレクトリの絶対パスへ
  展開されるので、そのまま（対象Unityプロジェクトのカレントディレクトリのままで）実行してよい。もし
  パスの先頭が `$` で始まる変数表記のまま残っている場合は、その部分をこのスキルのベースディレクトリの
  絶対パスで置き換えてから実行する。本文中で `scripts/xxx.sh` とだけ書いている箇所はスクリプトの名前を
  指しており、実行時のパスはステップ0のコマンドと同じディレクトリ配下の `scripts/xxx.sh` である

## ワークフロー

進捗はチェックリストとしてコピーし、完了ごとにチェックすること。1回のスキル/エージェント呼び出しは
**テスト対象のリスト**を受け取り、ステップ0・1は呼び出し内で1回だけ行う。

```
- [ ] 0. エディタ起動確認
- [ ] 1. コンパイル状態の確定
- [ ] 2. 全テスト対象の解決
- [ ] 3. 対象を実行グループへ分類
- [ ] 4. 未保存シーンの確認
- [ ] 5. 実行（グループごと）
- [ ] 6. 結果確認・報告（全グループ集約）
```

### 0. エディタ起動確認

対象リストの解決・実行に進む前に、必ず `scripts/check-editor-ready.sh` を実行する。

```bash
${CLAUDE_SKILL_DIR}/scripts/check-editor-ready.sh
```

内部では `unity cmd editor status`（このスキルの他スクリプトが依拠するのと同じ自動検出機構）を使う。
引数なしで呼び出せば、`unity cmd` 自身の自動検出により、呼び出し時のカレントディレクトリに関わらず
接続中のエディタを解決できる。

| 終了コード | 意味 | 対応 |
| --- | --- | --- |
| 0 | 起動中エディタが見つかり status が ready | 次のステップ（コンパイル状態の確定）へ進む |
| 1 | 起動中エディタは見つかったが status が ready 以外、**またはメインスレッドがモーダルダイアログで塞がれている**（unity CLI がダイアログを報告した場合を含む）、または前のコマンドがまだ終わっていないため `editor status` を始められなかった（標準エラーに「前のコマンドがまだ終わっていない」と出る） | 標準エラー出力の内容をそのまま報告する。ダイアログブロックと判定された場合は、エディタの再起動ではなく**開いているダイアログを閉じてもらう**よう依頼する（下記「ダイアログブロックの判別」参照）。前のコマンド待ちなら、ダイアログが出ていないかを確かめてもらい、出ていなければ前のコマンドが終わるまで待つ |
| 2 | 起動中エディタが見つからない、リトライ予算（15秒）を使い切ってもなお `unity cmd editor status` が失敗/タイムアウト、または `editor status` がダイアログ以外の理由で失敗した（標準エラーに詳細が出る） | Unityエディタが起動していないか未接続。ユーザーに手動起動を依頼する（ドメインリロード中の一時的な切断も、ダイアログブロックもスクリプト内部で判別済みなので、ここに到達した場合は本当に未起動/未接続の可能性が高い）。ただし標準エラーの応答が接続の失敗ではなく `editor status` 自体の失敗（Pipeline 側のエラー）を示している場合は、起動を依頼せずその内容をそのまま報告する |
| 3 | 応答は得られたが想定した形式でパースできなかった | 標準出力の生JSONを確認して手動判断する |
| 3 | `unity cmd` がコマンドまたは引数を見つけられなかった、または `unity` CLI が 1.0.0 より古い（標準エラーに版のずれの診断が出る） | 再試行しない。プラグイン・UPMパッケージ・`com.unity.pipeline`・`unity` CLI の版の組み合わせが揃っていない。標準エラーの案内（CLI を上げる／版を揃える）をそのままユーザーに伝える |

**ダイアログブロックの判別（実測済み、2026-09-06）**: `editor status` は `MainThreadRequired` なので、
モーダルダイアログでエディタのメインスレッドが塞がれていると「未起動」と区別が付かない形で失敗する。
そのため `check-editor-ready.sh` は、`editor status` がタイムアウトした場合にメインスレッド不要の
`script recompile_status` を1回だけ試し、**そちらが正常応答するなら「Pipelineサーバーは生きていて
メインスレッドだけが塞がれている」= ダイアログブロック**と判定して exit 1 を返す。タイムアウト以外の失敗
（Pipeline 側の例外など）でも `script recompile_status` は応答するので、ダイアログと判定するのはタイムアウトのときだけに限る。
また、前のコマンドが終わっていないため始められなかった失敗（`did not start within ... while waiting for another command to finish`）は、
ダイアログとは断定せず「前のコマンドがまだ終わっていない」と報告する。判別のための `script recompile_status` 自体が
前のコマンド待ちで失敗した場合も同じ案内にする（exit 1）。実機で、テストのコマンドが出した保存確認ダイアログが開いている間は、
`editor status` がタイムアウトし、`script recompile_status` はそのコマンドの後ろで待たされて始められなかった。また、取り消された
テスト実行のコマンドが終わらずに残っている間に前のコマンド待ちの失敗が出て、ダイアログと取り違えた事例も確認した（2026-12-19）。

`com.unity.pipeline` 0.6 以降には、この状況を 503 busy（`busyReason="blocked_by_dialog"`）で返す
機能が入っているが（0.7.0-exp.1・0.8.0-exp.1 の `BasePipelineServer.cs` でも該当箇所に実質的な変更は無く、
挙動も変わらない見込み）、CHANGELOGが明記する通り「recent enough trunk build」が前提であり、
**Unity 6000.3.14f1 では有効になっていない**（実測: busy応答ではなく単に
`Pipeline command 'editor_status' timed out after 30000ms` でタイムアウトし、
`unity status` も `state:"ready"` としか返さない）。上記の判別はこの版でも効く。
`com.unity.pipeline` 0.9 でもダイアログの追跡は Unity 6000.7 以降でしか働かず、6000.3 では挙動が変わらない
（実測、2026-10-24、Unity 6000.3.25f1 + 0.9.1-exp.1: `editor status` は busy 応答ではなく
`Pipeline command 'editor' timed out after 30000ms`（`unity cmd` の終了コード 6）でタイムアウトし、
`script recompile_status` は応答し続ける）。
`unity` CLI 1.0 + `com.unity.pipeline` 1.0 でも同じで、ダイアログ中の `editor status` は終了コード 14（タイムアウト。理由は標準エラーに
`did not complete within its N s timeout`）で失敗し、`script recompile_status` は応答する（実測、2026-11-13、Unity 6000.3.25f1）。
CLI の changelog にはモーダルダイアログを終了コード 18（`EDITOR_BLOCKED_BY_DIALOG`）で報告するとあるが、Unity 6000.3 では返らなかった。
スクリプトは 18 を受け取ったら上の判別を待たずにダイアログと扱う（より新しい Unity に備えたもの）。

### 1. コンパイル状態の確定

コード修正直後は、Unity側が変更を検知・反映しきっていない状態で `test list`/`test run` を呼ぶと、
テスト対象の解決を誤る（存在しないテストが残る、EditMode/PlayModeの判定が実態と異なる等）おそれがある。
テスト対象の解決に進む前に、必ず `scripts/ensure-compile-clean.sh` を実行してコンパイルを確定させる。

```bash
${CLAUDE_SKILL_DIR}/scripts/ensure-compile-clean.sh
```

このスクリプトは `console clear → editor status でドメインリロード回数（codeLoadCount）の基準値を取得 → script recompile →
回数が基準値より増えて落ち着くまでの完了待ち → script recompile_status の読み直し（判定）＋ console get（詳細取得）` を順に実行し、
以下の終了コードを返す（`unity` CLI と `jq` がPATH上にあることが前提）。コンパイルエラーの
**判定**は `script recompile_status` の `failed`/`compilationFailed` を一次情報とし、`console get` は
**詳細取得専用**である。そのため詳細が取れなくても（`entries` が空でも、`console get`
呼び出し自体が失敗しても）判定は覆らず `exit 1` になる。また `script recompile` が
`status:"failed"` を返した場合は、ポーリングを飛ばして直ちに詳細取得へ進む。`up_to_date`（変更なし）なら、
エディタ側で別のコンパイルが進んでいないことを `editor status` で1回確かめるだけで完了待ちを省く。
第1引数でポーリング予算秒数を上書きできる（既定60秒。この予算は基準値を取る前の待ち〔エディタ側の
コンパイル・リロードがすでに走っている場合だけ〕と完了待ちの両方に個別適用され、さらに完了待ちは
予算超過時に1回だけ自動リカバリ（下記「自動リカバリ」参照）を試みるため、全体の最大所要時間は
指定値の3倍強（既定なら最大180秒＋自動リカバリの直接確認分、最大15秒程度）になりうる）。
複数ファイルにまたがる大きめの修正の直後（レビュー指摘の一括反映など）は
ドメインリロードが長引く傾向があるため、既定を待たずに第1引数で予算を伸ばしてよい（例:
`${CLAUDE_SKILL_DIR}/scripts/ensure-compile-clean.sh 120`）。

| 終了コード | 意味 | 対応 |
| --- | --- | --- |
| 0 | コンパイル確定・ドメインリロードも完了・エラー無し | 次のステップ（テスト対象の解決）へ進む |
| 1 | コンパイルエラーを検出（標準出力に詳細） | テスト対象の解決に進まず、エラー内容をそのまま報告して終了する |
| 2 | ポーリング予算超過（`unity cmd`呼び出し自体の失敗を含む）、または前のコマンドがまだ終わっていないため内部の呼び出しを始められなかった（標準エラーに出る。そのコマンドがダイアログで止まっている可能性もある） | 「ハング・タイムアウト時の対応」に従う（盲目的に再試行しない） |
| 3 | `script recompile_status` から `failed`/`compilationFailed` を取り出せず判定不能（`console get` の応答が想定外なだけなら、判定は済んでいるので exit 3 ではなく exit 1 になる） | 標準出力の生JSONを確認して手動判断する |
| 3 | `unity cmd` がコマンドまたは引数を見つけられなかった、`unity` CLI が 1.0.0 より古い、または `editor status` に `codeLoadCount` が無かった（標準エラーに版のずれの診断が出る） | 再試行しない。標準エラーの案内（CLI を上げる／README の「版番号と対応する com.unity.pipeline」の表で版を揃える）をそのままユーザーに伝える |
| 4 | `unity` CLI がモーダルダイアログ（終了コード 18）を報告した、または内部の`unity cmd`呼び出し（`console clear`/`script recompile`/`editor status`のいずれか）がタイムアウトしたが、メインスレッド不要の `script recompile_status` は正常応答した（モーダルダイアログによるメインスレッドブロックの可能性が高い。**真のハングではない**） | ユーザーにダイアログを閉じてもらうよう依頼する（エディタの再起動は不要）。`.unity`/`.prefab`ファイルをUnity上で開いた状態のまま外部から変更すると、外部変更確認（Reload/Ignore等）のダイアログが表示されこの状態になることが多い（下記「既知の罠」参照） |

**注意（実測済み、既知の罠も参照）**: コンパイル完了直後の1〜2秒間、ドメインリロード（アセンブリの
再読み込み）によりUnity側のPipelineサーバーが一時的にダウンし、`unity cmd` が
`No Unity Editor instances found with reachable Pipeline servers.` などで失敗することがある。この
スクリプトは内部でこれを一時的な切断として扱い、`editor status` の `codeLoadCount`（ドメインリロードの
回数。リロードが終わって ready に戻った時点で1増える）が基準値より増え、`compiling`/`domainReloadInProgress`
が両方falseになるまで `exit 0` にしない。コンパイルエラーのときはリロードが起きず回数が増えないので、
回数据え置きのまま落ち着き、`script recompile_status` がエラーを報告した時点で終端とする（前回のエラーの
結果を拾わないよう、エディタが落ち着いていることを条件にしている）。
これにより「ドメインリロードが終わりきる前にテスト対象の解決へ進んでしまう」誤りと、「一時的な
切断1回だけでハング扱いにしてしまう」誤りの両方を防いでいる。

**自動リカバリ**: 上記の想定（一時切断は1〜2秒で解消する）を
超える長さの切断が実運用で観測されている。そのためこのスクリプトは、完了待ちが予算超過した場合、
即 `exit 2` にせず (a) `editor status` を直接
確認し（この確認自体が一時切断に当たって誤判定しないよう、最大15秒は一時切断のみリトライする）、
(b) 回復が裏取りできた場合に限り同じ完了待ちを新しい予算で1回だけやり直す（盲目的な延長では
なく、確認できた場合のみの1回限りのリカバリ）。exit 2 に到達した場合は、この
自動リカバリを試みても解消しなかったことを意味する（＝一時的な切断のリトライでは済まない、真の
ハングの可能性が高い状態）。呼び出し元（コントローラー／`unity-test-runner`サブエージェント）が
exit 2を受け取った時点で追加の直接確認を行う必要はない。

### 2. テスト対象の解決

対象リストに含まれる全ての対象について、このステップをまとめて行う（対象ごとにコンパイル確認から
やり直さない）。`test list --mode EditMode`/`test list --mode PlayMode` は対象リストに必要な
モードのみ、それぞれ1回ずつ呼べばよい。

`test list --mode <Mode> --json` の応答は、1 行に 1 テストのオブジェクトが並ぶ形で、各要素が
`{FullName, Mode, Assembly, Categories, Explicit}` を持つ（キーは PascalCase のまま。unity CLI 1.0 で実地検証済み、2026-11-13。
`jq -c 'select(.FullName == "<対象>")'` で特定の `FullName` を検索でき、配列として扱いたいときは `jq -s` でまとめる）。
`Mode` は各要素に個別に入っており、`--mode EditMode` で呼んでも `--mode PlayMode` で呼んでも
その呼び出しで実際に存在したテストしか返らない点に注意（存在しなければ配列に現れない）。

**呼び出し元（人間の発言・plan文・コントローラーからのディスパッチ文など）が添えた `Mode`
（EditMode/PlayMode）は、実行前に必ず test list の実データで裏取りする参考情報であり、
確定情報として鵜呑みにしてはならない。** plan文はテストクラスが実際にどちらのアセンブリ／
基底クラスに属するかを実行時点まで正確に知り得ないため、古い/誤った前提のままModeを
書いていることがある（これを鵜呑みにしてステップ5へ直行すると、指定Modeでの実行が
失敗し、正しいModeでの再試行が必要になる）。

- ユーザーから完全名（`FullName`）が明示された場合でも、そのまま次へ進まず、
  `unity cmd test list --mode EditMode --timeout 30` と `unity cmd test list --mode PlayMode
  --timeout 30` の出力から当該 `FullName` に完全一致するレコードを探し、実際の `Mode` を確定する
  - 該当レコードが見つからない場合: 誤字や存在しないテスト名の可能性として報告し、実行しない
  - 呼び出し元が添えたModeと実際のModeが食い違う場合: 黙って実際のModeで上書き実行せず、
    その食い違い（指定Mode／実際のMode）をそのまま報告する。plan文等の記載が古い可能性を示す
    シグナルなので、実行を止めてユーザー/コントローラーに確認を仰ぐ
  - 一致した場合（またはそもそもModeが添えられていなかった場合）: 確定したModeでそのまま次へ進む
- クラス名・アセンブリ名・自然言語で渡された場合は `unity cmd test list --mode EditMode --timeout 30` と
  `unity cmd test list --mode PlayMode --timeout 30` の出力（`FullName`/`Mode`/`Assembly`/`Categories`を含むJSON）を
  ローカルでgrepし候補を絞り込む。**`Mode`は各テストのJSONに含まれているので推定しない**（旧MCP版の
  「testMode を推定するしかない」制約はここでは存在しない）
  - **クラス名で絞り込む場合、単純な部分一致（`contains`）でgrepしてはならない。** `FullName` は
    `Namespace.ClassName.MethodName` の形式でドット区切りのため、`ClassName` がクラス境界
    （前後がドット、またはクラス名が文字列の先頭）で一致するかを確認すること（例:
    `jq -r --arg c "ClassName" 'select((.FullName | split(".")) as $p | $p[-2] == $c)'`、
    またはgrepなら `\.ClassName\.` のように前後にドットを含むパターンを使う）。単純な部分一致では、
    対象クラス名が別クラス名の末尾に含まれるだけのケース（例: `FooTest` を検索したつもりが
    `BarFooTest` のメソッドまで一致してしまう）で候補数を誤カウントする
  - **ここで絞り込んだ `FullName` の一覧が、そのまま実行対象になる。** ステップ5では、この一覧を
    完全一致で実行するバッチスクリプトに渡す。クラス名や `FullName` を `--filter-type testName` に
    渡して実行し直してはならない（`testName` は部分一致のため、名前の先頭が同じ別クラスや別メソッドまで
    実行される。「既知の罠」参照）
  - **引数付きのケース（`[TestCase]` 等。`FullName` が `Ns.Class.Method(First,2)` のように末尾に
    `(引数)` を持つもの）は、ケースの `FullName` のままバッチスクリプトに渡さない。** 末尾の `(引数)` を
    外したメソッドの `FullName`（`Ns.Class.Method`）に置き換え、重複を除いてから一覧に入れる。NUnit は
    引数をカンマ区切りで名前に入れるため、そのまま渡すとカンマ区切りの一覧の途中で名前が割れる。
    メソッドの `FullName` を渡すと、そのメソッドの全ケースが実行される（実地検証済み、2026-10-25）。
    特定のケースだけに絞った実行はできない。対象が他のテストと混在していても、アセンブリ全体の実行に
    切り替える必要はない
    （例: `jq -r '.FullName | sub("\\([^()]*\\)$"; "")' | sort -u`）
  - 0件: 誤字や存在しないテスト名の可能性を報告する
  - 1件: そのまま次へ（ステップ5ではその1件の `FullName` をバッチスクリプトに渡す）
  - 1アセンブリの全件に一致: ステップ5で `--filter-type assembly` を使う。ただし `assembly` も部分一致
    のため、`test list` の `Assembly` に、対象のアセンブリ名を部分文字列として含む別のアセンブリ
    （例: `Foo.Tests` に対する `Foo.Tests.Extra`）があれば、`assembly` は使わず、そのアセンブリに属する
    `FullName` の一覧をバッチスクリプトに渡す
  - **単一クラスに閉じた複数件**（1つのクラス名に一致するメソッドが複数、かつ assembly より狭い粒度）:
    対話や確認を挟まず、ステップ5でそのクラスの `FullName` の一覧をバッチスクリプトに渡す1回の呼び出しで
    実行する。これがテスト実行依頼で最も頻出する粒度であり、「クラスを実行して」という指示自体がその
    全メソッド実行の意図とみなせるため、ここで実行をためらわない
  - **「アセンブリ（または Mode 全体）から一部を除いて流す」「カテゴリで絞って流す」依頼**（例: 「`Foo.Tests` を
    `Ns.SlowViewTest` 抜きで」「`Slow` カテゴリ以外を」「`Smoke` カテゴリだけ」）: ステップ5で絞り込み実行スクリプト
    （`run-tests-filtered-editmode.sh` / `run-tests-filtered-playmode.sh`）を使う。残るテストの `FullName` の一覧を
    ここで組み立ててはならない（数百件になりうる一覧をコマンド行に載せない。絞り込みは Unity 側で 1 回の実行として行う）。
    ここで行うのは、除く名前・カテゴリ・アセンブリが属する `Mode` を `test list` で確定することだけでよい
    （名前の綴りの確認はスクリプトが実行前に行い、見つからなければ実行せずに終了コード 1 で止まる）。
    除く名前はクラスかメソッドの `FullName`（名前空間の `FullName` も可）で渡し、引数付きのケースはメソッドの
    `FullName` で渡す（そのメソッドの全ケースが除かれる）。遅いクラスのうち一部だけを流したい場合は、流したい
    クラスを除く名前に入れなければよく、1 回の呼び出しで表せる。1 回の呼び出しで扱う `Mode` は 1 つ
  - **上記以外で対象を一意に絞れない複数件**（複数クラスにまたがる、または曖昧な自然言語で
    どのクラス/テストを指すか確定できない）: 候補一覧をユーザーに提示して指定を仰ぐ。
    自己判断で全件ループ実行はしない

### 3. 対象を実行グループへ分類

対象リストの各要素を、以下のルールで実行グループへ分類する。

| 対象の性質 | 実行方法 |
| --- | --- |
| 単一テスト／単一クラス／複数クラスにまたがる個別FullNameの集合 | ステップ2で得た `FullName` の一覧を `scripts/run-tests-batch-editmode.sh`（EditMode）または `scripts/run-tests-batch-playmode.sh`（PlayMode）に渡す |
| 単一アセンブリ全体（名前を部分文字列として含む別アセンブリが無い場合） | `scripts/run-editmode-test.sh <アセンブリ名> assembly`（EditMode）または `scripts/run-playmode-test.sh <アセンブリ名> assembly`（PlayMode） |
| アセンブリ／Mode 全体から、除く名前・カテゴリで絞り込んだ集合 | `scripts/run-tests-filtered-editmode.sh`（EditMode）または `scripts/run-tests-filtered-playmode.sh`（PlayMode）に名前付き引数で渡す |

同一呼び出し内で複数グループが混在してもよい（例: EditModeの単一クラス実行1件 + PlayModeの
複数クラス横断バッチ1件）。ステップ5で各グループを順に実行する。

### 4. 未保存シーンの確認

テストを実行する前に、Mode（EditMode/PlayMode）に関わらず必ず `scripts/check-dirty-scenes.sh` を実行する。

```bash
${CLAUDE_SKILL_DIR}/scripts/check-dirty-scenes.sh
```

内部では `unity cmd scene list_open` で開いているシーンを取り、未保存の変更がある（dirty な）シーンが
あるかを判定する。**dirty なシーンがあっても、保存も破棄もしない**（`editor save_all` を呼ばない）。

| 終了コード | 意味 | 対応 |
| --- | --- | --- |
| 0 | 開いているシーンに dirty なものは無い（標準出力は空）。テストを流してよい | 次のステップ（実行）へ進む |
| 1 | dirty なシーンがある。標準出力に 1 行 1 シーンで path を出す（path が空の Untitled は「(Untitled)」） | **EditMode も PlayMode も、すべてのグループを保留し、テストを 1 件も実行しない。** 最終報告に標準出力の一覧をそのまま貼り、テストを保留したことと、保存も破棄もしていないことを書く（下記「保留したあとの扱い」参照） |
| 2 | エディタにつながらない・タイムアウト・モーダルダイアログ（ダイアログなら標準エラーに「ダイアログ」と出す）、または前のコマンドがまだ終わっていないため scene list_open を始められなかった。標準出力は生の応答 | テストは実行しない。ダイアログならユーザーに閉じてもらう。前のコマンド待ちなら、標準エラーの案内どおりダイアログの有無を確かめてもらう。それ以外は「ハング・タイムアウト時の対応」に従う |
| 3 | 版の組み合わせのずれ（コマンドが見つからない、unity CLI が古い）、または応答の形が想定外（空・JSON でない・レコードが 0 件・isDirty が真偽値でないレコードがある）。標準出力は生の応答 | テストは実行しない。再試行しない。版ずれなら標準エラーの案内をそのまま伝える。形が想定外なら標準出力の生の応答を報告する |

EditMode も対象にするのは、Test Framework が EditMode でも PlayMode でも、テストの前に dirty なシーンの
保存確認ダイアログ（「Scene(s) Have Been Modified」）を出すため（Test Framework 1.6.0 のソースと実機で確認、2026-12-19）。
このダイアログのボタンは、どれを押しても今回守りたいものを損なうか、テストを止める。

| ボタン | 結果 |
| --- | --- |
| Save | シーンが保存される。実行時に計算された値（レイアウトの計算結果等）がシーンや入れ子の prefab の上書き値として混ざることがある（利用プロジェクトで、保存によって大量の差分が混入した事例を確認した） |
| Don't Save | Test Framework が保存済みのシーンをディスクから読み直し、Untitled のシーンも作り直すので、編集中の変更が失われる（破棄） |
| Cancel | テストが取り消される。シーンは dirty のまま残る。実行スクリプトは結果を受け取れず、終了コード 2 で終わる（EditMode のバッチ実行では、タイムアウトまで待って終わることを実機で確認した） |

dirty なシーンはユーザーが編集中の作業である可能性が高く、黙って保存も破棄もしてよいものではない。
そのため、ダイアログが出る前にここで止める。

**保留したあとの扱い**: 保存するか破棄するかをユーザーに確かめる。保存・破棄の操作は、ユーザーが Unity
エディタで行うのを基本とする。ユーザーが保存を明示した場合に限り `unity cmd editor save_all --timeout 30` を
呼んでよいが、その際は「保存すると実行時に計算された値が混ざることがある」と一言添える。シーンが片付いたら、
ステップ0から流し直す（原因を取り除いたあとの実行なので、盲目的な再試行には当たらない）。

**それでも保存確認ダイアログが出た場合**（このステップのあとにシーンが dirty になった等）: ユーザーには
**Cancel** で閉じてもらう（Save と Don't Save は押さない）。Cancel のあと、実行スクリプトは終了コード 2 を返す
（EditMode のバッチ実行ではタイムアウトまで待つ）。前のコマンドが終わるまで、続けて呼んだ `unity cmd` が「前のコマンドがまだ終わっていない」で失敗することがある。

### 5. 実行

ステップ4の `check-dirty-scenes.sh` が終了コード 0 以外を返した場合は、このステップに進まない。
ステップ3の分類と `Mode` によって実行方法が異なる。**いずれの方法でも、標準出力を一時ファイルへ
保存する（`OUT="$(mktemp -t unity-test)"` を用意し `> "$OUT"` でリダイレクトする）。ステップ6では
この `$OUT` をそのまま使い、テストをここで再実行しない。**

**単一テスト・クラス一括・複数クラス横断の場合（大半の依頼はこれ）**: ステップ2で `test list` から
絞り込んだ `FullName` の一覧をカンマ区切りにしてバッチスクリプトに渡す（1件でもよい）。バッチ
スクリプトは完全一致で実行するため、名前の先頭が同じ別クラス・別メソッドを巻き込まない。

```
OUT="$(mktemp -t unity-test)"
# EditMode（直接 unity cmd wr.testrunner run_tests_batch_editmode を呼ばない — 「禁止事項」参照）
${CLAUDE_SKILL_DIR}/scripts/run-tests-batch-editmode.sh <カンマ区切りFullName> [timeout] > "$OUT"
# PlayMode（直接 unity cmd wr.testrunner run_tests_batch_playmode を呼ばない — 「禁止事項」参照）
${CLAUDE_SKILL_DIR}/scripts/run-tests-batch-playmode.sh <カンマ区切りFullName> [timeout] [ポーリング予算秒数] > "$OUT"
```

EditMode のバッチは同期応答で、結果JSONを標準出力に返す。PlayMode のバッチは非同期実行から
`wr.testrunner batch_test_status` の完了確認までを1コマンドにまとめ、最終結果JSONを返す。結果の形はどちらも同じ
（ステップ6参照）。どちらもテスト起動直後の
ドメインリロードによる一時的なPipeline切断（「既知の罠」参照）を有限予算のリトライで吸収する。

どちらのバッチスクリプトも、括弧を含む名前（引数付きケースの `FullName`）を受け取ると、実行せずに
終了コード 1 で終わる。ステップ2に戻り、メソッドの `FullName` に置き換えて（重複を除いて）渡し直す。

**単一アセンブリ全体の場合**（ステップ2で、名前を部分文字列として含む別アセンブリが無いと確認したとき
のみ）: `--filter-type assembly` で実行する。直接 `unity cmd test run` を呼んではならない（「禁止事項」参照）。

```
OUT="$(mktemp -t unity-test)"
# EditMode
${CLAUDE_SKILL_DIR}/scripts/run-editmode-test.sh <アセンブリ名> assembly [timeout] > "$OUT"
# PlayMode
${CLAUDE_SKILL_DIR}/scripts/run-playmode-test.sh <アセンブリ名> assembly [timeout] [ポーリング予算秒数] > "$OUT"
```

`run-editmode-test.sh` / `run-playmode-test.sh` はどちらも `test run --async-tests` の実行から `test status` の
完了確認・結果の簡易整合性チェックまでを1コマンドにまとめる（詳細は同スクリプトのヘッダコメント参照）。
unity CLI 1.0 の同期 `test run` は summary の無い結果しか返さないため、EditMode も非同期で起動する。
標準出力の最終結果JSON（`test status`由来。形はステップ6参照）をステップ6の結果確認に使う。

| 終了コード | 意味 | 対応 |
| --- | --- | --- |
| 0 | 結果確定（PASS/FAIL は問わない） | ステップ6へ |
| 1 | 指定した filter に一致するテストが無い。実行していない（標準出力は空） | 推測で名前を直して再実行しない。一致しなかったことをそのまま報告し、ステップ2の `test list` で名前を確かめる |
| 2 | ハング・タイムアウト、Unity 側で受理されなかった、結果を持たない終端状態（error / cancelled 等）、またはモーダルダイアログ（標準エラーに「ダイアログ」と出る） | 「ハング・タイムアウト時の対応」に従う。ダイアログならダイアログを閉じてもらう |
| 3 | 版の組み合わせのずれ、または結果が信用できない（前回の結果と同一＝stale の疑い、testName の手がかりが結果に無い、summary を取り出せない） | 再試行しない。版ずれなら標準エラーの案内をそのまま伝える。stale の疑いなら標準出力の JSON を確認して報告する |

**除く名前・カテゴリで絞り込む場合**: アセンブリ・含めるカテゴリ・除くカテゴリ・除く名前を組み合わせて、
1 回の呼び出しで実行する。名前・カテゴリ・アセンブリはすべて完全一致で照合され、名前の先頭が同じ別クラス・
別メソッド・別カテゴリ（`Slow` に対する `SlowView` 等）を巻き込まない。

```
OUT="$(mktemp -t unity-test)"
# EditMode（直接 unity cmd wr.testrunner run_tests_filtered_editmode を呼ばない — 「禁止事項」参照）
${CLAUDE_SKILL_DIR}/scripts/run-tests-filtered-editmode.sh [--assembly <アセンブリ名>] [--exclude <カンマ区切りFullName>] [--include-category <カンマ区切り>] [--exclude-category <カンマ区切り>] [--timeout <秒>] > "$OUT"
# PlayMode（直接 unity cmd wr.testrunner run_tests_filtered_playmode を呼ばない — 「禁止事項」参照）
${CLAUDE_SKILL_DIR}/scripts/run-tests-filtered-playmode.sh [--assembly <アセンブリ名>] [--exclude <カンマ区切りFullName>] [--include-category <カンマ区切り>] [--exclude-category <カンマ区切り>] [--timeout <秒>] [--poll-budget <秒>] > "$OUT"
```

| 引数 | 意味 |
| --- | --- |
| `--assembly` | 基準のアセンブリ（完全一致、大文字小文字は区別しない）。省略時はその Mode の全アセンブリ |
| `--exclude` | 除く `FullName`。クラスならクラス全体、メソッドならそのメソッド（引数付きは全ケース）、名前空間ならその配下 |
| `--include-category` | 含めるカテゴリ。いずれかに当たれば含める（大文字小文字を区別する）。クラスに付けたカテゴリは配下のメソッドにも効く |
| `--exclude-category` | 除くカテゴリ。いずれかに当たれば除く（大文字小文字を区別する） |

`--timeout` の既定は 300 秒（アセンブリ規模の実行に合わせている）。PlayMode の `--poll-budget`（既定90秒）は、
アセンブリ規模なら実行時間に合わせて伸ばす。

例: 「`Foo.Tests` から `Slow` カテゴリと `Ns.BarTest` を除く」は
`--assembly Foo.Tests --exclude-category Slow --exclude Ns.BarTest`。「`Slow` カテゴリのうち `Ns.SlowA` だけ流す」は
`--include-category Slow --exclude Ns.SlowB,Ns.SlowC`。アセンブリの全件を流すだけなら、このスクリプトではなく
上の `assembly` 指定を使う。

| 終了コード | 意味 | 対応 |
| --- | --- | --- |
| 0 | 結果確定（PASS/FAIL は問わない）。0 件だった場合も 0（標準エラーに「0 件でした」と出る） | ステップ6へ。0 件なら、含める条件と除く条件の組み合わせで何も残らなかったことをそのまま報告する |
| 1 | 実行していない。絞り込み条件が無い、除く名前に引数付きケースの `FullName`（括弧を含む名前）がある、または指定した名前（アセンブリ・除く名前・カテゴリ）が `test list` に見つからない（標準エラーに列挙される） | 推測で名前を直して再実行しない。見つからない名前をそのまま報告し、正しい名前を確認する（引数付きケースはメソッドの `FullName` に置き換えてよい） |
| 2 | 使い方の誤り（未知の引数・値の欠落）、ハング・タイムアウト、Unity 側で受理されなかった、結果を持たない終端状態（error / cancelled）、またはモーダルダイアログ | 使い方の誤りなら引数を直す。それ以外は「ハング・タイムアウト時の対応」に従う |
| 3 | 版の組み合わせのずれ（コマンドまたは引数が見つからない、`unity` CLI が古い、UPM パッケージが旧版で応答のキーが PascalCase、PlayMode の起動応答に `requestId` が無い）、`test list` の応答が想定外の形、または PlayMode の結果が別の実行のもの（完了ステータスの `requestId` が起動応答と一致しない） | 再試行しない。版ずれなら README の表で版を揃えるよう伝える。stale の疑いなら標準出力の JSON を確認して報告する |

- `run-editmode-test.sh` / `run-playmode-test.sh` の第2引数に `testName` を使わない（部分一致で
  別クラス・別メソッドを巻き込む。「既知の罠」参照）
- `--timeout` の目安: EditMode の単一〜少数テストは `120`、アセンブリ全体の実行は `300` を起点に
  する（`test list` 等の照会系は `30`）。PlayMode のスクリプトの `timeout` 引数も同様の目安、
  ポーリング予算秒数（既定90）は対象規模に応じて調整してよい

いずれの実行スクリプトも、標準エラーに版のずれの診断を出して終了コード 3 で終わった場合は、
プラグイン・UPMパッケージ・`com.unity.pipeline`・`unity` CLI の版の組み合わせが揃っていないことを示す
（コマンドまたは引数が見つからない、CLI が古い、UPM パッケージが古い、のどれかを診断が名指しする）。
再試行せず、診断の案内（README の「版番号と対応する com.unity.pipeline」の表で版を揃える、CLI を上げる等）を
そのままユーザーに伝える。

**複数グループがある場合の失敗時の扱い**: テストのPass/Failは通常の結果として扱い、他のグループの
実行を止めない。`unity cmd` 呼び出し自体のハング・タイムアウトは「ハング・タイムアウト時の対応」に
従いその場で止めて報告し、残りのグループを盲目的に続行しない。

### 6. 結果確認・報告

複数グループを実行した場合、このステップは全グループの実行が完了してから行う。

`run-editmode-test.sh`/`run-tests-batch-editmode.sh`/`run-tests-filtered-editmode.sh`（EditMode）または
`run-playmode-test.sh`/`run-tests-batch-playmode.sh`/`run-tests-filtered-playmode.sh`（PlayMode）の出力を確認する
（絞り込み実行の出力の形は、それぞれ同じ Mode のバッチ実行と同じ）。

- どのスクリプトの出力も同じ camelCase の形: `status`・`duration`・
  `summary.total/passed/failed/skipped/inconclusive`・`results[].fullName/status/duration/message/stackTrace`
  （`com.unity.pipeline` 1.0 の `test status` と同じ形。自前コマンドの出力には `success`・`mode`・`filterApplied`・
  `requestId`・`message` も加わる。実地検証済み、2026-11-13）
- 各スクリプトが完了確認まで済ませてから結果を返すため、追加のポーリングは不要

報告文は自分で組み立てず、`scripts/summarize-test-result.sh` に生成させる。ステップ5で保存した
`$OUT`（複数グループなら各グループの `$OUT`）をそのまま使う。**テストをここで再実行しない。**

1. 要約を生成する

   ```bash
   ${CLAUDE_SKILL_DIR}/scripts/summarize-test-result.sh "$OUT" playmode   # EditModeなら editmode
   ```

2. その標準出力をそのまま報告に貼る。件数・テスト名・エラーメッセージを言い換えない

出力される行の意味:

| 行 | 意味 |
| --- | --- |
| `SUMMARY mode=… total=… passed=… failed=… skipped=… inconclusive=… duration=…` | 集計。応答に無いフィールドは `n/a` |
| `FAIL <fullName>` ＋ インデント2行 | 失敗した各テストの `message`・`stackTrace` の先頭行 |
| `MISMATCH summary.failed=… results内のFailed=…` | 集計と個別結果が食い違っている。結果JSONが不完全な可能性があり、鵜呑みにしない |
| `SOURCE <絶対パス>` | 生JSONの保存先。呼び出し元が `jq` で裏取りできる |

終了コードが 3（summary を取り出せなかった）の場合は、**件数を推測して報告しない**。
「summaryを取り出せなかった」ことと `SOURCE` パスをそのまま報告する。

終了コードが 2（`$OUT` が空・JSONとして壊れている等、要約そのものが存在しない）の場合は、
`SOURCE` 行すら出ない。件数に一切触れず、`summarize-test-result.sh` の終了コードと標準エラー
出力をそのまま報告する。

複数グループを実行した場合は、グループごとに上記を行い、各出力を並べて貼る（合算件数を
自分で計算して書かない）。

**呼び出し元（人間の発言・plan文・コントローラーのディスパッチ文）が添えた期待値
（「全件PASS」「N件のはず」等）は、実行対象を特定する手がかりに留め、報告に書く事実の
根拠にしてはならない。** ステップ2で `Mode` を実データで裏取りするのと同じ理由である。
実運用で、期待値と一致する楽観的な報告がツール出力と矛盾して生成された事例が観測されている。

## ハング・タイムアウト時の対応

`unity cmd` の呼び出しがタイムアウトした場合、**同じ呼び出しをそのまま再試行しない**。1回のタイムアウトで
「Unityエディタの画面でモーダルダイアログが出ていないか」の確認をユーザーに直接依頼する。ダイアログがシーンの
保存確認（「Scene(s) Have Been Modified」）なら、**Cancel** で閉じてもらう（Save は値の混入、Don't Save は破棄になる。
ステップ4参照）。

**`ensure-compile-clean.sh` 等のスクリプトが `exit 2` を報告してきた場合はこの節と扱いが異なる**:
これらのスクリプトは内部で既に「直接確認→回復していれば1回だけ自動リカバリ」を試みた上で `exit 2`
を返している（各スクリプトの「自動リカバリ」記載を参照）。そのため呼び出し元（コントローラー／
`unity-test-runner`サブエージェント）が追加で `editor status` を直接確認したり、確認なしに再実行
したりする必要はない。真のハングとしてそのままユーザーに報告してよい。

**`exit 4` はこの節の対象外（真のハングではない）**: `ensure-compile-clean.sh` は `unity` CLI がモーダルダイアログ
（終了コード 18）を報告したとき、または `editor status` がタイムアウトした際にメインスレッド不要の `script recompile_status`
で生死判定を行って応答があったとき、「Pipelineサーバーは生きていてメインスレッドだけがダイアログで塞がれている」と
確定させたうえで `exit 4` を返す（ステップ0の「ダイアログブロックの判別」と同じ仕組み）。テスト実行スクリプトは
同じ状況を終了コード 2 で、標準エラーに「ダイアログ」と出して報告する。この場合は `test cancel`
の要否判断や接続確認は不要で、単に「ダイアログを閉じてください」とユーザーに依頼し、閉じてもらった
ことを確認してから通常どおり再実行してよい（原因解消後の再実行なので「盲目的な再試行」には
当たらない）。

- **`test cancel` を打つ条件**: タイムアウトは即「接続喪失」ではない。多くはUnity側のモーダルダイアログ
  （シーン保存確認・コンパイルエラー・Import等）がメインスレッドをブロックしているだけで、この場合
  `test cancel` ではなくダイアログ解消が必要。順序は次の通り: (1) まずユーザーにダイアログの有無を確認依頼
  する（最優先）→ (2) ダイアログが無いとの回答なら、`test status` 等の軽い照会を1回だけ試す →
  (3) その照会すら応答しない（接続そのものが失われたと疑われる）場合に限り `unity cmd test cancel` を
  **1回だけ**試みる。それ以上粘らない

  **バッチコマンド（`wr.testrunner run_tests_batch_playmode` / `wr.testrunner run_tests_filtered_playmode`）実行中のハングには `test cancel` ではなく
  `wr.testrunner batch_cancel_tests` を使う**。パッケージ本体の`test cancel`はバッチ実行の内部状態を追跡して
  いないため、バッチ実行を止められない。
- **原因解消後の実行は「再試行」ではない**: ユーザーがモーダルを閉じた、コンパイルエラーを直した等、
  タイムアウトの原因が取り除かれたと確認できた後に同じテストを実行し直すのは、禁止対象の「再試行を
  繰り返す」には当たらない。原因が消えたことを確認したうえで通常どおり実行してよい。この再実行では
  `--timeout` を伸ばす必要はなく、元と同じ値でよい（伸ばすのは対象規模が大きい等の別理由がある時だけ）。
  禁止しているのは「原因を潰さないまま `--timeout` を伸ばして叩き直す」盲目的なリトライである

## 既知の罠

- `unity cmd status` というコマンドは**存在しない**（実行すると `Command Not Found` になり、`editor status`・
  `package status` など `status` を名前に持つコマンドの候補が返るだけ）。起動中エディタの一覧（port）を見るのは `cmd` を経由しない `unity status`。
  接続済みエディタ個別のコンパイル状況（`compiling`/`domainReloadInProgress`等）を確認したい
  場合は `unity cmd editor status --timeout 30` を使う
- `--filter-type` に指定できる値は `testName` / `assembly` / `category` の3つのみ。`FullName` や
  `class` といった文字列は**存在せずエラーになる**（`FullName` は実地検証済み: `Invalid filterType 'FullName'`）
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
  カンマを含む `FullName` が存在しないため。0.10 以前は `success:true` のまま 0 件で静かに空振りした。
  1.0 では「一致 0 件」として扱われる）。複数の完全名の集合はバッチスクリプトで実行する
- 引数付きのケース（`[TestCase]` 等）の `FullName` は、NUnit が引数をカンマ区切りで名前に入れる
  （`Ns.Class.Method(First,2)`）。バッチ実行の一覧もカンマ区切りなので、ケースの `FullName` を渡すと
  名前の途中で割れ、どのテストにも一致しない断片になる。EditMode ではエラーにならず、そのケースだけが
  実行されないまま他のテストの結果が返る（実地検証済み、2026-10-25）。これを防ぐため、バッチスクリプトは
  括弧を含む名前を受け取ると実行せずに終了コード 1 で終わる。メソッドの `FullName`（`Ns.Class.Method`）を
  渡せば、そのメソッドの全ケースが完全一致で実行される（ステップ2参照）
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
- コンパイル完了直後・PlayMode突入直後のドメインリロード中（通常1〜2秒）、`unity cmd` が
  `No Unity Editor instances found with reachable Pipeline servers.` で失敗することがある
  （実地検証済み、2026-08-21）。これは**エディタが未起動という意味ではない**——ドメインリロードで
  Pipelineサーバーが一時的に落ちているだけで、リロード完了とともに自動的に復帰する。
  `ensure-compile-clean.sh`/`run-playmode-test.sh`/`run-tests-batch-playmode.sh`/
  `run-editmode-test.sh`/`run-tests-batch-editmode.sh`/`run-tests-filtered-editmode.sh`/
  `run-tests-filtered-playmode.sh`/`check-editor-ready.sh`/`check-dirty-scenes.sh` は内部でこれを
  一時的失敗として扱いポーリング・リトライを続ける（`scripts/_lib.sh` の
  `is_transient_failure`）ため、スキル利用者が意識する必要は通常ない。テスト起動
  呼び出し自体（`test run`/`wr.testrunner run_tests_batch_editmode`/`wr.testrunner run_tests_batch_playmode`）がこの瞬断に
  当たるケースも、上記スクリプト経由であれば `run_unity_cmd_resilient`（有限予算の単発リトライ）
  で自動的に吸収される。ただし、これらのスクリプトを介さず `unity cmd` を直接叩いた
  際にこのメッセージに遭遇した場合は、「未接続」と即断せず数秒待って再試行すること
- `unity` CLI 1.0 では、同じ瞬断が終了コード 6 の `the Editor closed the connection without answering`
  （または `... before the command finished`）と、終了コード 12 の `No Pipeline instance found for project: ...`
  （`EDITOR_NOT_RUNNING`）で現れる（実地検証済み、2026-11-13）。終了コード 12 は、エディタは見つかったがサーバーに届かない
  `PIPELINE_UNREACHABLE`（`Found a running Unity Editor ... but its Pipeline server isn't reachable`）でも現れ、再コンパイル後の
  リロード中に `EDITOR_NOT_RUNNING` に続いて出ることがある（利用プロジェクトでの実測、2026-11-13）。どれも未起動という意味ではなく、上記スクリプトは
  一時的失敗としてリトライする（終了コード 12 でもこれら以外のコードはリトライしない）。CLI 1.0 の changelog にある busy（終了コード 17、`EDITOR_BUSY`）も一時的失敗として扱う（未実測）
- `com.unity.pipeline` 0.9 では、同じ瞬断が別の文言で現れることがある（実地検証済み、2026-10-24）。
  `UNITY_PROJECT_PATH` で接続先を固定していると、再コンパイル中に
  `No Pipeline instance found for project: <パス>. Make sure Unity Editor is running ...` で失敗する
  （「Unity Editor を起動せよ」と読めるが、**未起動という意味ではない**）。`com.unity.pipeline` 自体の版を差し替えた直後は
  `Network error: An error occurred while sending the request.` で接続そのものが失敗する。また 0.9 では、
  実行待ちのコマンドが上限を超えると HTTP 429（`Too Many Queued Commands`）が返る。上記スクリプトはどれも一時的失敗として
  リトライする。`unity cmd` を直接叩いてこれらに遭遇した場合も、「未起動」と即断せず数秒待って再試行すること
- `com.unity.pipeline` 0.6.0-exp.1 以降は、同種の「今は実行できない」状態をサーバーが HTTP 503 と
  構造化エンベロープ（`error="Server Busy"` / `status="busy"` / `retryable=true` / `busyReason`）で
  返すことがある。`busyReason` は `"settling"`（エディタ起動直後の
  インポート・コンパイル中）と `"blocked_by_dialog"`（モーダルダイアログがメインスレッドを塞いでいる）。
  上記スクリプトは `is_transient_failure` でこれも一時的失敗として扱いリトライする。
  ただし **`blocked_by_dialog` の検出は「recent enough trunk build」が前提で、
  Unity 6000.3.14f1 では有効になっていない**（実測、2026-09-06）。この版でダイアログが開いていると、
  busy応答ではなくメインスレッド必須コマンドが単にタイムアウトする
  （`Pipeline command 'X' timed out after Nms`）一方、メインスレッド不要のコマンドは正常応答する。
  この非対称性がダイアログブロックの実用的な判別方法であり、`check-editor-ready.sh` に実装済み
  （ステップ0の「ダイアログブロックの判別」参照）。
  なお `busyReason="settling"`（起動直後）の方は版に関わらず有効なので、busy検出自体は無駄ではない
- `unity` CLI 1.0 の `--json` は結果だけを出す（`success`/`command`/`data`/`target` のエンベロープは無い。
  実地検証済み、2026-11-13）。`script recompile_status` / `test status` / `editor status` などはトップレベルに
  `.status` が直接ある。配列を返すコマンド（`test list`）は 1 行 1 オブジェクトで出る。エンベロープの形
  （`{success:false, data:null, errors:[...]}`）で出るのは、接続不能・切断など CLI 側のエラーだけ。
  コマンドが見つからない（終了コード 13）・引数の誤り（終了コード 2）は標準出力が空で、理由は標準エラーに平文で出る
- `unity` CLI 1.0 は、失敗したテストを含む `test status` の完了や、自前コマンドの `success:false` の結果を終了コード 6 で返す。
  一致するテストが 0 件の完了は終了コード 2（`No selected tests found.`）。どれも結果は標準出力に出ているので、
  スクリプトは終了コードではなく中身で判断している。`unity cmd` を手で叩いたときも、終了コードだけで「失敗」と読まないこと
- ステップ2でクラス名を単純な部分一致（`contains`）でgrepすると、対象クラス名が別クラス名の末尾に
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
- **`get_console_logs` は `com.unity.pipeline` 0.7.0-exp.1 以降に存在しない**（ソースから削除済み。
  CHANGELOG にのみ残る）。0.6 向けに書かれた手順をそのまま流用すると `Command Not Found` で
  失敗する。代わりに `console get`（引数: `--tail`（既定100）/ `--level log|warn|error`（**下限**
  severity）/ `--since` / `--since-session`）を使う。`console get` の `entries[]` は `logType` で
  Unity の正確な LogType（Exception/Assert の区別を含む）を持つ
- `console get` は Editor コンソール自身のストアから **backfill** する。キャプチャ開始前に記録された
  コンパイルエラーは sticky エントリとして残り、次のコンパイル完了まで消えないため、`console get`
  の結果には「今回の実行で出たわけではないエラー」が混ざりうる。また cursor まわりに
  `since` / `since-session` / `reset` / `dropped` があり、過去セッションの cursor を渡すと
  空ではなく `reset=true` / `dropped=true` 付きの末尾が返る。件数だけを見て判断しない
- `console get` / `script recompile_status` が返す `compilationFailed` は、Unity のネイティブなコンパイル
  失敗フラグを**2秒以内にサンプリングできた場合にのみ**有効で、古ければ false に倒れる。
  サンプリングはメインスレッドで動くため、ドメインリロード中・ダイアログブロック中は止まる。
  `ensure-compile-clean.sh` がドメインリロード完了の確認**後**に `script recompile_status` を
  読み直しているのはこのためで、この順序を崩すと「エラーがあるのに false」を拾いうる
- `console clear` は sticky なコンパイルエラーを消さない（Unity の `LogEntries.Clear` が
  skip するため）。「コンソールをクリアしたのにエラーが残っている」のは正常な挙動であり、
  クリア後にエラーが見えることを「前回の残骸だから無視してよい」と解釈してはならない。
  なお `console clear` は 0.7 でも `MainThreadRequired` が既定（true）のままなので、
  依然ダイアログでブロックされうる（`exit 4` の経路）

## 禁止事項

- このスキルの実行主体はコントローラー本体、または専用の `unity-test-runner` サブエージェントのみ。
  他の実装サブエージェントへの委任プロンプトにテスト実行を含めない
- 実装サブエージェントは、たとえ渡された指示に「テスト実行はunity-test-runnerサブエージェントへ委譲
  する」とあっても、自分でAgentツールを使い `unity-test-runner` サブエージェントを呼び出しては
  ならない（ネストしたサブエージェント呼び出しでは完了通知が呼び出し元ではなくコントローラーに届き、
  呼び出し元が「結果待ち」のまま応答不能になるハーネス側の既知の制約があるため）。テスト実行が必要に
  なった時点で、その旨を結果として報告してターンを終え、コントローラー本体が `unity-test-runner` を
  ディスパッチするのを待つ
- タイムアウト・ハング時に原因（モーダルダイアログ等）を潰さないまま盲目的に再試行しない
  （1回で見切ってユーザーに確認を依頼する。原因解消を確認した後の実行はこの禁止に当たらない）
- `--filter-type testName` にカンマ区切りの複数値を渡さない
- 単一テスト・クラス一括の実行に `--filter-type testName` を使わない（部分一致で対象外のテストまで
  実行される）。ステップ2で得た `FullName` の一覧をバッチスクリプトに渡す
- EditModeのアセンブリ全体の実行は必ず `scripts/run-editmode-test.sh` 経由で行う。`unity cmd test run
  --mode EditMode` を直接（スクリプトを介さず）呼ばない
- バッチのEditModeテスト実行は必ず `scripts/run-tests-batch-editmode.sh` 経由で行う。`unity cmd
  wr.testrunner run_tests_batch_editmode` を直接（スクリプトを介さず）呼ばない
- PlayModeのアセンブリ全体の実行は必ず `scripts/run-playmode-test.sh` 経由で行う。`unity cmd test run
  --mode PlayMode` を直接（スクリプトを介さず）呼ばない
- バッチのPlayModeテスト実行は必ず `scripts/run-tests-batch-playmode.sh` 経由で行う。`unity cmd
  wr.testrunner run_tests_batch_playmode` を直接（スクリプトを介さず）呼ばない
- 除く名前・カテゴリによる絞り込み実行は必ず `scripts/run-tests-filtered-editmode.sh` /
  `scripts/run-tests-filtered-playmode.sh` 経由で行う。`unity cmd wr.testrunner run_tests_filtered_editmode` /
  `run_tests_filtered_playmode` を直接（スクリプトを介さず）呼ばない（実行前の名前の実在確認と、PlayMode の
  stale 検知が働かないため）
- アセンブリから一部を除いて流すために、`test list` から残りの `FullName` の一覧を組み立ててバッチスクリプトに
  渡さない。絞り込み実行スクリプトに除く名前を渡す
- カテゴリで絞るときに `--filter-type category` を使わない。絞り込み実行スクリプトを使う
- 絞り込み実行スクリプトが終了コード 1（名前が見つからない）を返したときに、名前を推測で直して再実行しない
- テスト結果の報告を自然語で組み立てる（件数・テスト名・エラーメッセージの言い換え、要約、
  整形し直し）。必ず `scripts/summarize-test-result.sh` の出力を逐語で貼る
- ツール出力に存在しない文字列を報告に書く
- 呼び出し元から渡された期待値を報告の根拠にする
