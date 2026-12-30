# ADR-0033: dirty なシーンを保存せず、テストを保留する

## Status

Accepted (2026-12-19)。Prefab Mode の扱いと起動時の拒否は [ADR-0038](0038-refuse-tests-on-unsaved-and-prefab-mode.md)

## Context

`unity-cli-test-runner` スキルの手順4は、PlayMode のテストの前に `scene list_open` で開いているシーンを確かめ、
dirty なシーンが 1 つでもあれば、ユーザーに確かめずに `editor save_all` を実行していた。PlayMode に入るとき、
未保存の変更があると Unity が保存確認のモーダルダイアログを出してメインスレッドを塞ぐため、その発生条件を
保存で消しておく、という考え方だった。

利用プロジェクトから、これをやめるよう提案があった。理由は 2 つある。

- 開いたシーンを保存すると、LayoutGroup が実行時に計算した値が、入れ子の prefab の上書き値として混ざる。
  `save_all` によって約 1000 行の差分が混入した
- dirty なシーンが残っているなら、それはユーザーが編集中の作業である可能性が高い。黙って保存してはならない

当初は「PlayMode のグループだけを保留し、EditMode のグループは流す」設計にした。EditMode は Play モードに入らないので、
dirty なシーンの影響を受けないと考えたためである。しかし最終レビューで、この前提が誤っていると分かった。

- Test Framework 1.6.0 の `TaskList.cs` は、EditMode でも PlayMode でも、テストの前に `SaveModifiedSceneTask`
  （`EditorSceneManager.SaveCurrentModifiedScenesIfUserWantsTo`）を通る。続いて `RemoveAdditionalUntitledSceneTask`・
  `ReloadModifiedScenesTask` でシーンを閉じたり読み直したりし、EditMode でも `CreateBootstrapSceneTask` が開いているシーンを差し替える
- 実機（2026-12-19、Unity 6000.3.25f1 + Test Framework 1.6.0 + `com.unity.pipeline` 1.0.0 + `unity` CLI 1.0.0、TestProject）で、
  SampleScene を dirty にして `run-tests-batch-editmode.sh` で EditMode のテストを 1 件流すと、保存確認のダイアログ
  （「Scene(s) Have Been Modified」）が出た。Cancel で閉じるとテストは取り消され、シーンは dirty のまま残った。
  自前の EditMode コマンドは結果を返さず、60 秒のタイムアウトで終わった（終了コード 2）
- ダイアログの Save は値の混入、Don't Save は Test Framework がシーンを読み直すので編集中の変更の破棄になる。
  つまり EditMode を流すと、守りたかったシーンが保存か破棄のどちらかに追い込まれる

`scene list_open --json` の出力は、unity CLI 1.0 で次の形だった（実測、2026-12-19、上と同じ環境）。1 行に 1 シーンの
オブジェクトが並び（`test list` と同じ。配列ではない）、終了コードは dirty の有無に関わらず 0、標準エラーは空。一度も保存して
いない Untitled のシーンは、`path` だけでなく `name` も空になる。

```
{"name":"","path":"","isLoaded":true,"isDirty":false,"isActive":true,"rootCount":2}      … clean な Untitled
{"name":"","path":"","isLoaded":true,"isDirty":true,"isActive":true,"rootCount":3}       … dirty な Untitled
{"name":"SampleScene","path":"Assets/Scenes/SampleScene.unity","isLoaded":true,"isDirty":true,"isActive":false,"rootCount":3}
                                                                                          … 追加で開いた dirty な保存済みシーン
```

## Decision

確認専用のスクリプト `check-dirty-scenes.sh` を追加し、手順4（Mode に関わらず、テストを流す前に必ず行う）はその終了コードで判断する。

- 0（dirty なし）→ そのまま実行へ進む
- 1（dirty あり。標準出力に 1 行 1 シーンで `path`、Untitled は `(Untitled)`）→ **EditMode も PlayMode も、すべてのグループを保留して
  何も実行しない。** 保存も破棄もせず、一覧を最終報告に含める
- 2（つながらない・タイムアウト・ダイアログ・前のコマンド待ち）、3（版のずれ・応答の形が想定外）→ テストは流さない

形が想定外の応答（空・JSON でない・レコードが 0 件・`isDirty` が真偽値でない）は、「dirty なし」とみなさず 3 で止める。
読み違えて dirty を見落とすと、未保存のシーンが残ったままテストを流すことになるため。

保存するか破棄するかは、報告を受けたコントローラーがユーザーに確かめる。操作はユーザーが Unity エディタで行うのを基本とし、
ユーザーが保存を明示したときに限りコントローラーが `editor save_all` を呼んでよい（その際は値の混入の可能性を一言添える）。
それでも保存確認のダイアログが出た場合は、ユーザーに Cancel で閉じてもらう（スキルのハング・タイムアウト時の対応にも書いた）。

検討した案:

- **SKILL.md だけを書き換え、LLM が `scene list_open` を読んで判断する（不採用）**: 変更は最も小さいが、JSON の解析を
  スクリプトに置く分担に反し、Untitled の扱いや一時的な切断のリトライが LLM 任せになる。モックで回帰テストもできない
- **テストの実行スクリプトにも同じ確認を組み込む（不採用）**: 手順4が飛ばされても止まるが、実行スクリプトの終了コード表が変わる。
  手順4が飛ばされても、Unity の保存確認ダイアログが出て実行スクリプトは既存の終了コード 2 で止まり、Cancel で閉じれば
  シーンは失われない。守りの効果に対して契約の変更が大きい
- **PlayMode のグループだけを保留し、EditMode のグループは流す（当初採用、上記の理由で撤回）**: EditMode も保存確認ダイアログを出すため、
  守りたいシーンを保存か破棄に追い込む

## Consequences

- テストの実行がユーザーの編集中のシーンを書き換えることはなくなった。その代わり、dirty なシーンがあるとテストは
  ユーザーが片付けるまで 1 件も流れない
- Prefab モードで編集中の未保存の prefab は `scene list_open` に現れないため、検知しない。Test Framework が確認の
  ダイアログを出した場合は、実行スクリプトのタイムアウト（終了コード 2）で止まる
- 保存確認のダイアログを Cancel で閉じたあと、取り消されたテストのコマンドが終わるまで、続けて呼んだ `unity cmd` が
  「前のコマンドの終了待ちで始められなかった」で失敗する。これをダイアログと取り違えない扱いは ADR-0034
- `scene list_open` の応答の形が変わった場合は、`check-dirty-scenes.sh` が終了コード 3 で止まり、生の応答が残る
- モック CLI に実測の 3 状態とその組み合わせ・形のずれ・ダイアログ・瞬断・前のコマンド待ちを返すシナリオを追加し、
  回帰テストで確かめている。E2E（`e2e/run-all.sh`）は、起動確認・コンパイル確定に続く前提の段階として、dirty なシーンが
  無いこと（終了コード 0）を確かめ、dirty なら照合を打ち切る
- 実機で、dirty なシーンが無い状態で 0、SampleScene を dirty にした状態で 1（標準出力 `Assets/Scenes/SampleScene.unity`）を確かめた（2026-12-19）

### 追記 (2026-12-30) — Prefab Mode も保留の対象にし、起動でも断る

dirty なシーンを保存も破棄もせずに保留する方針は変わらない。[ADR-0038](0038-refuse-tests-on-unsaved-and-prefab-mode.md) で次を変えた。

- 確認に使うコマンドを、`scene list_open` から自前の `wr.testrunner unsaved_state` に変えた。応答の形の説明は、上の記述ではなく
  ADR-0038 が現在のもの
- Prefab Mode を検知しないという上の制約は無くなった。開いていれば、未変更でも終了コード 1 で保留する
- 実行スクリプトは、未保存の変更か Prefab Mode で起動を断られると、終了コード 1 を返す。手順4を飛ばしても、
  保存確認のダイアログが出る前に止まる
