# ADR-0038: Prefab Mode と未保存の変更があれば、テストの起動を断る

## Status

Accepted (2026-12-30)

## Context

[ADR-0033](0033-hold-tests-on-dirty-scenes.md) で、dirty なシーンがあればテストを流さないことにした。ただし 2 つの穴が残っていた。

- **Prefab Mode を検知しない**。確認に使う `scene list_open` に、Prefab Mode の prefab は現れない
- **確認と起動が別々**で、確認の後に dirty になると、テストが始まって保存確認のダイアログで止まる

`com.unity.pipeline` 1.1 から、本体の `test run` は、未保存の変更か Prefab Mode があると、何もせずに
`Cannot run tests: ... — no tests were run.` で失敗するようになった。Prefab Mode は未変更でも断る。Test Framework が、実行のたびに
Prefab Mode を閉じ、実行後に prefab のファイルを元の内容に戻すためである（ソースで確認）。

自前コマンドにはこの保護が無い。v1.0.3 で Prefab Mode を開いたまま EditMode のテストを流すと、Prefab Mode が閉じた
（2026-12-30、Unity 6000.3.25f1 + Pipeline 1.2.0 + CLI 1.4.0、TestProject）。

## Decision

1. **自前の起動コマンド 4 本は、dirty なシーンか開いている Prefab Mode があれば断る**。`success: false` と
   `errorCode: "UNSAVED_CHANGES"` を返し、理由と対象のパスを `error` に入れる。前の実行を取り消すより先に確かめ、断るときは何も変えない。
   スクリプトは文言ではなく `errorCode` で見分ける
2. **読むだけのコマンド `wr.testrunner unsaved_state` を足す**。`{scenes: [{path, name}], prefabStage: null | {path, dirty}}` を返す。
   `check-dirty-scenes.sh` は、`scene list_open` の代わりにこれを読む
3. **Prefab Mode は、未変更でも保留する**。`check-dirty-scenes.sh` の終了コード 1 の条件に加え、標準出力に
   `<path>（Prefab Mode）` を 1 行で出す。スクリプト名は、利用側の参照を壊さないため変えない
4. **実行スクリプト 6 本は、断られたら終了コード 1 を返す**（1 件も実行していない）。自前コマンドの `UNSAVED_CHANGES` と、
   本体の `Cannot run tests:` の両方を対象にする。ハング（終了コード 2）にはしない
5. 保存も破棄もしない方針は変えない。本体の応答が勧める `test run --save` も使わない

Test Framework の実行が残っている間は、一時シーン（`InitTestScene…` と無題のシーン）を未保存の作業に数えない。数えると、前の実行が
残っているだけなのに保存を求めてしまう。無題のシーンはユーザーのものと見分けられないが、実行が残っている間は次の実行も始めないので、
失われることはない。

検討した案:

- **未変更の Prefab Mode は許す（不採用）**: 閉じられるだけなら害は小さく見えるが、開いている prefab のファイルが実行後に
  元の内容へ戻される。本体の判断にも揃わない
- **実行スクリプトの側で確認を繰り返す（不採用）**: 確認と起動の間の隙間は、狭まるだけで無くならない。起動するコマンドの中で断れば、
  隙間そのものが無い

## Consequences

- 確認の手順を飛ばしても、テストが未保存の作業に触れることはない。ADR-0033 で見送った「実行スクリプトにも確認を組み込む」案の目的を、
  Unity 側で果たす形になった
- Prefab Mode を開いたままにしていると、未変更でもテストは 1 件も流れない。ユーザーに閉じてもらう必要がある
- `unsaved_state` は UPM パッケージ 1.2.0 で入った。古い UPM では、確認の段階で終了コード 3（版のずれ）になる

### 実地検証（2026-12-30、上と同じ環境）

- 手で変更したシーンと未変更の Prefab Mode、手で変更したシーンと手で変更した Prefab Mode（Auto Save はオフ）の 2 通りで、
  `check-dirty-scenes.sh` と実行スクリプト 6 本がすべて終了コード 1 になった。シーンと prefab の dirty・オブジェクト数・
  ファイルの内容は、前後で同じだった
- 何も無ければ 0、未保存の無題のシーンだけなら 1
- 本体の `test run` は、未保存のシーン・未変更の Prefab Mode・変更した Prefab Mode のどれでも断り、状態は変わらなかった
