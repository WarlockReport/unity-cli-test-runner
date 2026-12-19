# ADR-0034: 失敗の理由を見てダイアログと判別し、前のコマンド待ちをダイアログと取り違えない

## Status

Accepted (2026-12-19)

## Context

`check-editor-ready.sh`・`ensure-compile-clean.sh`・`check-dirty-scenes.sh` は、メインスレッド必須コマンドが失敗したとき、
`_lib.sh` の `is_blocked_by_dialog` でモーダルダイアログかどうかを判別していた。メインスレッド不要の `script recompile_status` を
1 回叩き、応答すればダイアログと判定する（ADR-0013 の非対称性）。この判別は、失敗の理由を見ていなかった。

実機（2026-12-19、Unity 6000.3.25f1 + `com.unity.pipeline` 1.0.0 + `unity` CLI 1.0.0、TestProject）で、取り違えが起きた。
保存確認のダイアログを Cancel で閉じたあと、取り消されたテストのコマンドが終わらずに残っていた。その間に呼んだ
`scene list_open` は次の文言で失敗した。

```
'scene list_open' did not start within its 30 s timeout while waiting for another command to finish; it did not run.
```

`script recompile_status` は応答したので、`check-dirty-scenes.sh` は「モーダルダイアログ」と報告した。ダイアログはすでに閉じていた。
同じ形の判別は、Pipeline 側の例外のような即座の失敗でもダイアログと判定する（`script recompile_status` は応答するため）。
ユーザーは存在しないダイアログを探すことになる。

Unity 6000.3 でダイアログ中のメインスレッド必須コマンドが失敗する形は、終了コード 14 の `did not complete within its N s timeout`
（処理を始めたが時間内に終わらなかった）である（ADR-0030、実測 2026-11-13）。

## Decision

失敗の理由で 3 つに分ける。判定は `_lib.sh` に置き、3 本のスクリプトの全判別箇所で使う。

| 失敗の文言 | 扱い |
| --- | --- |
| `did not complete within`・`timed out after`（`is_main_thread_timeout`）、または busy 応答の `busyReason="blocked_by_dialog"`（`is_busy_blocked_by_dialog`。リトライ予算を使い切って判別に来る） | 従来どおり、`script recompile_status` が応答すればダイアログ |
| `did not start within ... waiting for another command`（`is_queued_behind_other_command`） | ダイアログと断定せず、「前のコマンドがまだ終わっていない（そのコマンドがダイアログで止まっている可能性もある）」と案内する |
| それ以外 | ダイアログとは判定しない。失敗をそのまま報告する |

前のコマンド待ちは、前のコマンドがダイアログで止まっている場合にも、まだ実行中の場合にも起きるので、ダイアログとは断定できない。

判別のためのプローブ（`script recompile_status`）自体が前のコマンド待ちで失敗した場合も、同じ案内にする（`is_blocked_by_dialog` の戻り値 2）。
テストのコマンドが出したダイアログが開いたままだと、そのコマンドの後ろでプローブも待たされ、判別できないためである。

前のコマンド待ちの終了コード:

- `check-editor-ready.sh`: 1（ready 以外。未起動を示す 2 にはしない）
- `ensure-compile-clean.sh`: 2（ハング・タイムアウトとして扱う。ダイアログを示す 4 にはしない）
- `check-dirty-scenes.sh`: 2

`is_blocked_by_dialog` は、タイムアウト以外の失敗でもプローブを打つ。プローブが「コマンドが見つからない」で失敗したら
版のずれとして止める、という既存の役割を残すためである。

`ensure-compile-clean.sh` の自動リカバリの直接確認は、`editor status` の応答を残し、それを使って判別する。以前は、直接確認で
`editor status` が成功したがコンパイル中のままだった場合も、プローブが応答してダイアログ（exit 4）と報告しうる作りだった。

## Consequences

- タイムアウト以外の失敗で、ダイアログと誤って案内しなくなる
- 上の表のどれでもない形でダイアログが現れる環境では、ダイアログと判定されず、ハング（終了コード 2）や失敗として報告される。
  unity CLI の終了コード 18（`EDITOR_BLOCKED_BY_DIALOG`）は、従来どおり判別より先に見ている。busy 応答の `blocked_by_dialog` は、
  `ensure-compile-clean.sh` の `editor status` の読み取りでは先に判定し、それ以外では判別の条件に含めている（どちらも Unity 6000.3 では未実測の経路）
- 前のコマンド待ちの終了コードは 14（タイムアウトと同じ）で、終了コードでは区別できない。判定は文言で行っている
- モック CLI に、前のコマンド待ち（`queued-behind`）・プローブの前のコマンド待ち（`probe-queued`）・Pipeline 側の例外（`pipeline-exception`）・
  busy のダイアログ報告（`busy-dialog`）のシナリオを追加し、回帰テストで確かめている

## 実地検証

2026-12-19、Unity 6000.3.25f1 + `com.unity.pipeline` 1.0.0 + `unity` CLI 1.0.0、TestProject。シーンを dirty にして `run-tests-batch-editmode.sh` で
EditMode のテストを 1 件流し、出た保存確認のダイアログを開いたまま観測した。

- `editor status`（`--timeout 10`）は 2 回とも終了コード 14・`did not complete within`。前のコマンド待ちにはならなかった
- `script recompile_status`・`scene list_open`・`console clear` は、終了コード 14・`did not start within ... waiting for another command`
- 変更前の判別では、`check-editor-ready.sh` はプローブの失敗で「未起動」（終了コード 2）になり、ダイアログが出ているのにエディタの起動を案内する形だった。
  この観測から、プローブの前のコマンド待ちを上の案内に分けた（分けたあとの `check-editor-ready.sh` の挙動はモックで確かめた。実機では未確認）
- `check-dirty-scenes.sh`・`ensure-compile-clean.sh` は、前のコマンド待ちの案内を出して終了コード 2 で終わった
- テストのコマンド自体は、ダイアログが開いている間は終わらず、指定した 300 秒のタイムアウトで終了コード 2 になった
