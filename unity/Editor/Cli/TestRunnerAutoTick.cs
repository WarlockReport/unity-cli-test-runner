#if TESTRUNNER_CLI_AVAILABLE
using System;
using System.Diagnostics;
using System.Reflection;
using System.Threading;
using UnityEditor;
using Debug = UnityEngine.Debug;

namespace TestRunnerCli
{
    /// <summary>バッチ実行の間だけ、ウィンドウが背面にある Editor を動かし続ける。
    /// Unity は背面にあると EditorApplication.update を減らすため、何もしないと、フレームを待つテストが前面のときより
    /// 大幅に遅くなる。
    ///
    /// Pipeline の auto-tick には触れない。ユーザーが選んだ設定なので、実行の前後で変えないためである。
    /// 次の更新を促す EditorApplication.SignalTick は internal なので、リフレクションで呼ぶ。
    /// 止め忘れると CPU を使い続けるため、<see cref="Begin"/> したら、どの終わり方でも <see cref="End"/> を呼ぶこと。
    /// どちらもメインスレッド専用で、何度呼んでもよい。</summary>
    internal static class TestRunnerAutoTick
    {
        private const string UnavailableWarnedKey = "TestRunnerCli.SignalTickUnavailableWarned";

        /// <summary>更新を促す間隔（ミリ秒）。間引かないと CPU のコアを 1 つ使い切る。
        /// これは促す間隔で、実際に更新される間隔ではない。実際の更新は OS の都合で遅くなり、macOS の背面では約 10 回/秒だった
        /// （促さないときは約 6〜7 回/秒。2026-12-30 に計測）。</summary>
        private const long IntervalMs = 16;

        private static readonly Action _signalTick = FindSignalTick();
        private static readonly Stopwatch _sinceSignal = new Stopwatch();

        /// <summary>別スレッドで動く <see cref="Wake"/> と、タイマーの破棄が重ならないようにするロック。</summary>
        private static readonly object _wakeLock = new object();

        /// <summary>間引いた更新の代わりに、間隔が明けたところで起こすタイマー。動かしている間だけ null でない。
        /// 書き換えるのはメインスレッドだけ。</summary>
        private static Timer _wakeTimer;

        /// <summary>Editor を動かし続け始める。SignalTick が無い版では警告だけ出し、テストの実行は続けさせる。</summary>
        internal static void Begin()
        {
            if (_signalTick == null)
            {
                WarnUnavailableOnce();
                return;
            }

            if (_wakeTimer != null)
            {
                return;
            }

            _sinceSignal.Restart();
            _wakeTimer = new Timer(_ => Wake(), null, Timeout.Infinite, Timeout.Infinite);
            EditorApplication.update += Pump;

            // ドメインを破棄している間に別スレッドから古いドメインのコードが呼ばれると、Editor が落ちることがある。
            // リロードの後も実行が続いていれば、再接続のときに Begin し直す
            AssemblyReloadEvents.beforeAssemblyReload += End;
        }

        /// <summary>動かし続けるのをやめる。戻った後に SignalTick が呼ばれることはない。</summary>
        internal static void End()
        {
            EditorApplication.update -= Pump;
            AssemblyReloadEvents.beforeAssemblyReload -= End;

            // Dispose は実行中のコールバックを待たないので、ロックで終わりを待つ。
            // SignalTick は印を付けるだけでメインスレッドを待たないため、ここで互いに待ち合うことはない
            lock (_wakeLock)
            {
                _wakeTimer?.Dispose();
                _wakeTimer = null;
            }
        }

        private static void Pump()
        {
            // 同じ回の update で先に呼ばれた処理が End した場合、登録を外した後でもこの回だけは呼ばれる
            if (_wakeTimer == null)
            {
                return;
            }

            var remainingMs = IntervalMs - _sinceSignal.ElapsedMilliseconds;
            if (remainingMs <= 0)
            {
                _sinceSignal.Restart();
                _signalTick();
                return;
            }

            // ここで促さずに戻ると、背面では次の update がしばらく来ない。間隔が明けたらタイマーから促す
            _wakeTimer.Change(remainingMs, Timeout.Infinite);
        }

        /// <summary>タイマーから別スレッドで呼ばれる。スレッドを問わず呼べる SignalTick のほかに、Unity の API を呼ばない。</summary>
        private static void Wake()
        {
            lock (_wakeLock)
            {
                // 発火してからここに来るまでの間に End していたら、何もしない
                if (_wakeTimer != null)
                {
                    _signalTick();
                }
            }
        }

        private static void WarnUnavailableOnce()
        {
            // 実行やリロードのたびに繰り返さないよう、警告は Editor の起動ごとに 1 回にする
            if (SessionState.GetBool(UnavailableWarnedKey, false))
            {
                return;
            }

            SessionState.SetBool(UnavailableWarnedKey, true);
            Debug.LogWarning("[TestRunnerCli] この版の Unity では EditorApplication.SignalTick を呼べないため、Editor が背面にあるとテストの実行が遅くなります。");
        }

        private static Action FindSignalTick()
        {
            var method = typeof(EditorApplication).GetMethod(
                "SignalTick",
                BindingFlags.Static | BindingFlags.Public | BindingFlags.NonPublic,
                null,
                Type.EmptyTypes,
                null);
            return method == null ? null : (Action)Delegate.CreateDelegate(typeof(Action), method, false);
        }
    }
}
#endif
