# ADR-0036: `com.unity.pipeline` 1.2 以降の 1.x と `unity` CLI 1.4 以降の専用にする

## Status

Accepted (2026-12-30)

## Context

`com.unity.pipeline` 1.1・1.2 と `unity` CLI 1.1〜1.4 で、スクリプトの前提に関わる変更が入った（Pipeline は 1.0.0 と 1.2.0 のソースを
読み比べた。CLI は changelog の記述）。

- 本体の `test run` の起動と `test status` が、実行の `id` を返す
- 本体の `test run` は、未保存の変更か Prefab Mode があると何もせずに失敗する
- auto-tick（背面の Editor の更新を促し続ける機能）が既定で無効になり、本体の `test run` の間だけ自動で有効になる
- `com.unity.test-framework` が依存から外れた。無いプロジェクトでは、テスト系のコマンドが
  `The test commands need the com.unity.test-framework package` で失敗する
- `script recompile_status` に `reloading`・`resolving`・`superseded` の状態と `id` が加わった
- CLI 1.4.0 で、リロード中に再試行すると `--json` の結果が外枠付きで出る不具合が直った

変更前のスクリプトと UPM パッケージ（v1.0.3）で E2E を流し、組み合わせごとの動きを確かめた（2026-12-30、Unity 6000.3.25f1、TestProject）。

| CLI | Pipeline | 結果 |
| --- | --- | --- |
| 1.0.0 | 1.0.0 | 一致 59 / 不一致 0 |
| 1.0.0 | 1.2.0 | 一致 58 / 不一致 1 |
| 1.4.0 | 1.0.0 | 一致 59 / 不一致 0 |
| 1.4.0 | 1.2.0 | 一致 59 / 不一致 0 |

不一致の 1 件は、リロードをまたいだ `editor status --json` が外枠付きで返り、スクリプトが「古い CLI の形式」と読んで終了コード 3 で
止まったもので、CLI 1.4.0 で直った不具合と同じ形だった。

## Decision

1. **Pipeline 1.2.0 以降の 1.x、CLI 1.4.0 以降、Test Framework 1.4.0 以降の専用にする**。
   検証したのは 1.2.x で、1.3 以降の 1.x も入るが未検証。
   [ADR-0024](0024-version-aligned-with-pipeline.md) の規則どおり、版は 3 箇所とも 1.2.0 にする
2. **Test Framework の下限は 1.4.0**。Pipeline 本体の下限は 1.1.33 だが、実行の取り消しに使う `TestRunnerApi.CancelTestRun` が 1.4.0 で
   入ったため（[ADR-0037](0037-idempotent-test-start.md)）
3. **1.1.x に対応するタグは作らない**。1.0.x は `v1.0.3` に固定し、1.1.x は 1.2 へ上げるよう README で案内する
4. **ずれは終了コード 3 で案内する**

   | ずれ | 検知のしかた |
   | --- | --- |
   | CLI が古い | `check-editor-ready.sh` が最初に `unity --version` を読む。版を読み取れないときは止めない（判定できないだけで失敗にしない） |
   | Pipeline か Test Framework が古い・無い | asmdef の `versionDefines` と `defineConstraints` で自前コマンドごと消え、「コマンドが見つからない」になる。本体の `test run` の応答に `operation.id` が無い場合と、上の Test Framework の文言も 3 にする |

5. CLI が 1 日 1 回出す AI エージェント向けの案内文は、応答の解析の邪魔になるので `UNITY_NO_AGENT_HINTS=1` で止める

検討した案:

- **1.0 と 1.2 の両方に対応する（不採用）**: 実行の `id` の有無で、照合のしかたと、応答を失ったときの扱いが分かれる。二重に実行しない
  という約束を 1.0 では守れない
- **CLI 1.4 の `--wait` を使い、自前のポーリングをやめる（見送り）**: 所要時間は変わらなかった（中央値で、テスト 7.4 秒に対し今のスクリプト 7.1 秒、
  コンパイル 3.5 秒に対し 3.1 秒。2026-12-30）。応答を失ったときの扱いを作り直すことになり、得るものが無い

## Consequences

- v1.0.3 のまま CLI だけを 1.4.0 に上げても動くので、CLI は先に上げてよい
- **プラグインと UPM パッケージは同時に上げる必要がある**。新しいプラグインと古い UPM の組み合わせは、終了コード 3 で止まる
- 逆の、v1.0.3 のプラグインと v1.2.0 の UPM の組み合わせは、EditMode のバッチ・絞り込みだけが動かない。非同期にした起動の応答（件数 0）を
  結果と読み、「0 件」を終了コード 0 で返してしまう（対策前に実機で確認、2026-12-30）。配布済みの v1.0.3 は直せないので、UPM の側で断る。
  v1.0.3 は `--request-id` を渡さないので、EditMode の起動に id が無ければ、プラグインの更新を促す文を返してテストを始めない。
  v1.0.3 のスクリプトは、その文を標準エラーに出して終了コード 2 で止まる。引数を必須にする案は、CLI が先に断って理由が伝わらないので採らない
- 同じ組み合わせでも、PlayMode のバッチと本体の `test run` を使う 2 本は正しい結果を返した（実機、2026-12-30）
- `unity/package.json` の依存には、今までどおり Pipeline も Test Framework も入れない。入っていないプロジェクトのコンパイルは壊さない
- 変更後の E2E は、CLI 1.4.0 + Pipeline 1.2.0 で一致 63 件 / 不一致 0 件（2026-12-30）
