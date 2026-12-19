# ADR-0033: PlayMode 前の dirty なシーンを保存せず、PlayMode のグループを保留する

## Status

Accepted (2026-12-19)

## Context

`unity-cli-test-runner` スキルの手順4は、PlayMode のテストの前に `scene list_open` で開いているシーンを確かめ、
dirty なシーンが 1 つでもあれば、ユーザーに確かめずに `editor save_all` を実行していた。PlayMode に入るとき、
未保存の変更があると Unity が保存確認のモーダルダイアログを出してメインスレッドを塞ぐため、その発生条件を
保存で消しておく、という考え方だった。

利用プロジェクトから、これをやめるよう提案があった。理由は 2 つある。

- 開いたシーンを保存すると、LayoutGroup が実行時に計算した値が、入れ子の prefab の上書き値として混ざる。
  `save_all` によって約 1000 行の差分が混入した
- dirty なシーンが残っているなら、それはユーザーが編集中の作業である可能性が高い。黙って保存してはならない

`scene list_open --json` の出力は、unity CLI 1.0 で次の形だった（実測、2026-12-19、Unity 6000.3.25f1 + `com.unity.pipeline` 1.0.0 +
`unity` CLI 1.0.0、TestProject）。1 行に 1 シーンのオブジェクトが並び（`test list` と同じ。配列ではない）、終了コードは dirty の有無に
関わらず 0、標準エラーは空。一度も保存していない Untitled のシーンは、`path` だけでなく `name` も空になる。

```
{"name":"","path":"","isLoaded":true,"isDirty":false,"isActive":true,"rootCount":2}      … clean な Untitled
{"name":"","path":"","isLoaded":true,"isDirty":true,"isActive":true,"rootCount":3}       … dirty な Untitled
{"name":"SampleScene","path":"Assets/Scenes/SampleScene.unity","isLoaded":true,"isDirty":true,"isActive":false,"rootCount":3}
                                                                                          … 追加で開いた dirty な保存済みシーン
```

## Decision

確認専用のスクリプト `check-dirty-scenes.sh` を追加し、手順4はその終了コードで判断する。

- 0（dirty なし）→ そのまま実行へ進む
- 1（dirty あり。標準出力に 1 行 1 シーンで `path`、Untitled は `(Untitled)`）→ **PlayMode のグループを保留して実行しない。**
  同じ呼び出しに含まれる EditMode のグループは流す。保存も破棄もせず、一覧を最終報告に含める
- 2（つながらない・タイムアウト・ダイアログ）、3（版のずれ・応答の形が想定外）→ PlayMode のグループは流さない

形が想定外の応答（空・JSON でない・レコードが 0 件・`isDirty` が真偽値でない）は、「dirty なし」とみなさず 3 で止める。
読み違えて dirty を見落とすと、未保存のシーンが残ったまま PlayMode を流すことになるため。

保存するか破棄するかは、報告を受けたコントローラーがユーザーに確かめる。操作はユーザーが Unity エディタで行うのを基本とし、
ユーザーが保存を明示したときに限りコントローラーが `editor save_all` を呼んでよい（その際は値の混入の可能性を一言添える）。

検討した案:

- **SKILL.md だけを書き換え、LLM が `scene list_open` を読んで判断する（不採用）**: 変更は最も小さいが、JSON の解析を
  スクリプトに置く分担に反し、Untitled の扱いや一時的な切断のリトライが LLM 任せになる。モックで回帰テストもできない
- **PlayMode の実行スクリプト 3 本にも同じ確認を組み込む（不採用）**: 手順4が飛ばされても止まるが、3 本の終了コード表が変わる。
  手順4が飛ばされても、Unity の保存確認ダイアログが出て実行スクリプトは既存の「ダイアログ」の終了コード 2 で止まるだけで、
  黙った保存は起きない。守りの効果に対して契約の変更が大きい
- **dirty なシーンがあれば EditMode のグループも含めてすべて止める（不採用）**: EditMode は Play モードに入らず、
  dirty なシーンの影響を受けない。止める必要があるのは PlayMode だけで、EditMode の結果まで待たせる理由が無い

## Consequences

- テストの実行がユーザーの編集中のシーンを書き換えることはなくなった。その代わり、dirty なシーンがあると PlayMode の
  テストはユーザーが片付けるまで流れない
- Prefab モードで編集中の未保存の prefab は `scene list_open` に現れないため、検知しない。PlayMode に入るときに
  Unity が確認のダイアログを出した場合は、実行スクリプトの「ダイアログ」の終了コード 2 で止まる
- `scene list_open` の応答の形が変わった場合は、`check-dirty-scenes.sh` が終了コード 3 で止まり、生の応答が残る
- モック CLI に実測の 3 状態とその組み合わせ・形のずれ・ダイアログ・瞬断を返すシナリオを追加し、回帰テストで確かめている。
  E2E（`e2e/run-all.sh`）には、PlayMode の段階の前に dirty なシーンが無いこと（終了コード 0）を確かめる段階を足した
