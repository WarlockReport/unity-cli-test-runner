# unity-cli-test-runner

[Unity CLI](https://docs.unity.com/en-us/unity-cli/unity-cli) と [Unity Pipeline package](https://docs.unity3d.com/Packages/com.unity.pipeline@1.2/manual/index.html) を使用して、コード修正後に指定したテストを実行するための Claude Code プラグインです。

対象 Unity プロジェクト側に導入する Unity Editor 拡張（UPMパッケージ）と、Claude Code 側のスキル・専用サブエージェントの 2 つで構成されています。

## 前提条件

- `unity` CLI（**1.4.0 以降**）と `jq` が PATH 上にあること。古い CLI ではスクリプトが「unity CLI を 1.4.0 以降に上げる」
  案内を出して終了コード 3 で止まる（`unity self-update` で上げる）
- 対象 Unity プロジェクトが **Unity 6000.3（LTS）** であること。対象とする Unity は LTS の版に限り、現在は 6000.3 だけで検証している
- 対象 Unity プロジェクトに `com.unity.pipeline` パッケージ（**1.2.0 以降の 1.x**）が導入済みであること。
  検証したのは 1.2.x で、1.3 以降の 1.x も入るが未検証
- 対象 Unity プロジェクトに `com.unity.test-framework` パッケージ（**1.4.0 以降**）が導入済みであること。`com.unity.pipeline` 1.2 は
  これを依存に含まないため、入っていなければ別に入れる
- Claude Code が **2.1.271 以降**であること。専用サブエージェントの `omitClaudeMd`（利用側の規約を読み込まない指定）が効く版。
  それより古い版での動きは未確認

1.2.0 より古い版に対応しない理由は [ADR-0036](docs/decisions/0036-pipeline-1.2-only.md) を参照してください。
**古い版の `com.unity.pipeline` を使い続ける場合は、プラグインと Unity 側パッケージの両方を、下の対応表のタグに固定してください。**

## 版番号と対応する `com.unity.pipeline`

Claude Code プラグインと Unity 側パッケージは同じ版番号で揃えており、リリースごとに共通の git タグ `vX.Y.Z` を打っています。
版の前 2 桁（major.minor）は対応する `com.unity.pipeline` の版を、末尾（patch）はこのリポジトリ側の修正番号を表します。
`com.unity.pipeline` には破壊的な変更が入ることがあるため、使っている版に合うタグに両方を固定しておくと、
こちらが新しい版へ対応したあとも動作を維持できます（手順は [版を固定してインストールする](#版を固定してインストールする)）。

| `com.unity.pipeline` | 使うタグ |
| --- | --- |
| 1.2.x（1.3 以降の 1.x は未検証） | `v1.2.1`（`unity` CLI 1.4.0 以降） |
| 1.0.x | `v1.0.3`（`unity` CLI 1.0.0 以降） |
| 0.10.x | `v0.10.0`（`unity` CLI 1.0.0-beta.15 以前。`unity self-update --rollback` で戻せる） |
| 0.9.x | `v0.9.2` |
| 0.8.x | `v0.8.0` |

1.1.x に対応するタグはありません。`com.unity.pipeline` を 1.2 へ上げてください。

1.0.x から上げるときは、`unity` CLI を先に上げてかまいません（`v1.0.3` が、CLI 1.4.0 と `com.unity.pipeline` 1.0.0・1.2.0 の
組み合わせで動くことを E2E で確認済み、2026-12-30）。**プラグインと Unity 側パッケージは、間を空けずに両方を上げてください。**
`v1.0.3` のプラグインに `v1.2.0` 以降の Unity 側パッケージを組み合わせると、EditMode のバッチ・絞り込み実行は、テストを流さず、
プラグインの更新を促す文を出して終了コード 2 で止まります。

プラグインと Unity 側パッケージは、必ず同じタグに揃えてください（両者は `unity cmd` のコマンド名・引数・応答の形で結合しています）。
`v1.2.0` 以降のプラグインのスクリプトは、ほかの版（Unity 側パッケージ・`com.unity.pipeline`・`unity` CLI）が古いと、
版のずれの診断（版の組み合わせを揃える、CLI を上げる、Unity 側パッケージを上げる、のいずれか）を出して終了コード 3 で止まります。

## インストール

### 1. Claude Codeプラグイン

```
/plugin marketplace add WarlockReport/unity-cli-test-runner
/plugin install wr-unity-cli-tools
```

スキル `unity-cli-test-runner`（テスト実行）・`unity-compile-check`（コンパイル確認のみ、テスト実行なし）と、
専用サブエージェント `unity-test-runner` が使えるようになります。

`unity-test-runner` は、始まりの文脈を小さくするため、**利用側の CLAUDE.md・`.claude/rules/`・メモリを読みません**
（`omitClaudeMd` が効く Claude Code 2.1.271 以降）。このサブエージェントに守らせたい決まりは、呼び出すときの依頼文に書いてください。

> **既存導入者向けの注意**: 以前 `unity-cli-test-runner` という名前でこのプラグインを導入していた場合、
> プラグイン名・マーケットプレイス名の変更に伴い自動では追従されません。
> `/plugin uninstall unity-cli-test-runner` （または該当プラグインの削除）と
> 旧マーケットプレイスの削除を行った上で、上記コマンドで入れ直してください。

#### プラグインの更新

このマーケットプレイスの自動更新は既定で無効です。Claude Code はマーケットプレイスを登録した時点の内容を
手元に複製して使い、明示的に更新しない限りその複製は古いままです。そのため、**以前にマーケットプレイスを登録して
いた環境では、新しくインストールした場合でも、登録した時点の古い版が入ります**。
また、マーケットプレイスを更新しないまま `claude plugin update` だけを実行しても、
古い複製と比べて「最新版です」と表示され、更新されません。

インストール・更新の前と、`com.unity.pipeline` の版を上げたときは、**必ずマーケットプレイスの更新を先に**行ってください
（シェルで実行し、その後 Claude Code のセッションで `/reload-plugins` を実行するか、セッションを開き直します）。

```
claude plugin marketplace update wr-unity-cli-tools-dev
claude plugin update wr-unity-cli-tools@wr-unity-cli-tools-dev
```

`/plugin` の **Marketplaces** で `wr-unity-cli-tools-dev` を選び、**Enable auto-update** を選ぶと、以後は自動で更新されます。
導入済みの版は、シェルで `claude plugin details wr-unity-cli-tools` を実行すると確認できます。

> **古い版のまま使い続けた場合の症状**: プラグイン 0.3.x 以前の `ensure-compile-clean.sh` は、
> `com.unity.pipeline` 0.7 で削除された `get_console_logs` を最終段で呼ぶため、コンパイルが成功していても
> 終了コード 2（タイムアウト扱い）で止まります。この症状が出たら、上記の手順でプラグインを更新してください
> （`com.unity.pipeline` 0.8 にはプラグイン 0.5.0 以降が対応しています）。

### 2. Unity側パッケージ

対象Unityプロジェクトの Package Manager → `+` → `Add package from git URL...` に以下を入力します。

```
https://github.com/WarlockReport/unity-cli-test-runner.git?path=/unity
```

詳細は [`unity/README.md`](unity/README.md) を参照。

### 版を固定してインストールする

上の手順はどちらも既定ブランチの最新を入れます。特定の版に固定するには、
[対応表](#版番号と対応する-comunitypipeline) で選んだタグ（以下は `v1.2.1` の例）を両方に付けます。

プラグインは、マーケットプレイスの登録時に `#<タグ>` を付けます。プラグイン本体はマーケットプレイスと同じリポジトリから
取り出されるため、これでプラグインもそのタグの版に固定されます。

```
/plugin marketplace add WarlockReport/unity-cli-test-runner#v1.2.1
/plugin install wr-unity-cli-tools
```

Unity 側パッケージは、git URL の末尾に `#<タグ>` を付けます（`Packages/manifest.json` に直接書いてもかまいません）。

```
https://github.com/WarlockReport/unity-cli-test-runner.git?path=/unity#v1.2.1
```

固定先のタグを変えるときは、マーケットプレイスは同じ名前で 2 つ登録できないため、一度削除してから新しいタグで登録し直します
（削除するとプラグインもアンインストールされるので、登録後に `/plugin install` をやり直します）。

```
claude plugin marketplace remove wr-unity-cli-tools-dev
claude plugin marketplace add WarlockReport/unity-cli-test-runner#<新しいタグ>
claude plugin install wr-unity-cli-tools@wr-unity-cli-tools-dev
```

Unity 側パッケージは、git URL の `#<タグ>` を書き換えます。

## 使うときの注意

- **依頼文は今までのままでかまいません**（「`FooTest` を流して」など）。コンパイルの確認から結果の要約までを、スキルが 1 つのコマンド
  （`run-tests.sh`）で行います
- **報告に「終了コード 5」とあれば、失敗ではなく「まだ実行中」です。** 長い PlayMode のテストで起こります。スキルは続きを自動で
  待ちますが、合計 30 分待っても終わらないか、ダイアログの可能性が続くと、実行中の id（`RUNNING id=…`）を報告して待つのをやめます。
  テストは止めていないので、続きを待つときは、流し直さずに、その id を添えて「続きを待って」と依頼してください。30 分より長く
  かかると分かっているテストは、待つ時間を依頼文に書いてください
- **1 つの Editor で、テストを並行して流さないでください。** 実行中のテストがあると、スキルは取り消さずに、新しい依頼のほうを断ります。
  起動の直前にも確かめますが、その直後に始まった実行は防げません。切り分け用の個別スクリプトは、残っている実行を取り消してから始めます
- **未保存の変更があるシーンか、開いている Prefab Mode があると、テストを 1 件も流しません**（Prefab Mode は未変更でも）。
  保存も破棄もしないので、Unity エディタで片付けてから流し直してください。理由は
  [ADR-0033](docs/decisions/0033-hold-tests-on-dirty-scenes.md)・[ADR-0038](docs/decisions/0038-refuse-tests-on-unsaved-and-prefab-mode.md)
- **PlayMode の結果が返った直後の 1〜2 秒は、`Assets/InitTestScene….unity` が残ります**（Test Framework の一時シーン。自動で消えます）。
  直後にコミットするときは含めないでください
- PlayMode への突入の途中で取り消したり、ほかのテスト実行が割り込んだりすると、開いていたシーンが無題のシーンに変わることが
  あります。割り込みの後に一時シーン `InitTestScene…` が未保存のまま残ったら、破棄してかまいません

### 公式の `unity-pipeline` スキルと併用するとき

`com.unity.pipeline` に付属する公式の Claude Code スキル `unity-pipeline` は、テストを `unity command test run --wait` で直接流すよう
案内しています。両方を入れているプロジェクトでは、**テストの実行とコンパイルの確認は本プラグインのスキルを優先してください**。
直接流すと、未保存の作業の事前確認、残った実行の確認、結果の照合、スクリプトによる報告の生成が働きません。
プロジェクトの `CLAUDE.md` に、どちらを使うかを書いておくことを勧めます。

## 構成

```
.claude-plugin/    マーケットプレイスmanifest
claude-plugin/     Claude Codeプラグイン本体（インストール時にこのディレクトリだけが複製される）
  skills/          unity-cli-test-runner・unity-compile-check スキル本体（SKILL.md・スクリプト・要るときだけ読む references/）
  agents/          テスト実行専用サブエージェント定義
unity/             Unity側UPMパッケージ（Editor拡張）
TestProject/       開発・検証用のUnityプロジェクト（配布物には含まれない）
e2e/               TestProjectに対するE2E照合スクリプト（配布物には含まれない）
```

## 開発者向け: E2E の実行

`TestProject/` を Unity 6000.3.25f1 で開いた状態で、次を実行すると、スキルのスクリプトを起動中の Editor に対して
順に実行し、結果を期待値と照合します。詳細は [`TestProject/README.md`](TestProject/README.md) を参照してください。

    bash e2e/run-all.sh

## 参考資料

- [The Unity Pipeline package and Unity CLI: Installation guide and walkthrough](https://unity.com/resources/unity-pipeline-cli-technical-walkthrough)

## ライセンス

MIT。詳細は [LICENSE](LICENSE) を参照。
