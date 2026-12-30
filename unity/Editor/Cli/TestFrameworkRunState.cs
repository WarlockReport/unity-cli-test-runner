#if TESTRUNNER_CLI_AVAILABLE
using System;
using System.Reflection;
using UnityEditor;
using UnityEditor.TestTools.TestRunner.Api;
using UnityEngine;

namespace TestRunnerCli
{
    /// <summary>Unity Test Framework が実行中（取り消し後の後片付けを含む）かどうかを読む。
    /// 判定に使う TestRunnerApi.IsRunActive / IsRunning は internal なので、リフレクションで呼ぶ。
    ///
    /// 取り消した実行の後片付けが終わる前に次の実行を始めると、一時シーンの保存確認ダイアログで Editor が
    /// 止まることがあるため、次を始めてよいかをこの値で判断する。</summary>
    internal static class TestFrameworkRunState
    {
        private const string UnavailableWarnedKey = "TestRunnerCli.RunStateUnavailableWarned";

        /// <summary>控えを読み直す間隔（秒）。Editor が前面にあると update は非常に短い間隔で呼ばれるため間引く。</summary>
        private const double WatchIntervalSeconds = 0.1;

        private static readonly Func<bool> _isRunActive = FindApi<Func<bool>>("IsRunActive");
        private static readonly Func<string, bool> _isRunning = FindApi<Func<string, bool>>("IsRunning", typeof(string));

        /// <summary>最後にメインスレッドで読んだ値。ドメインリロードの直後で一度も読んでいない間は true にしておく。
        /// 後片付けの途中のリロードを「もう終わった」と伝えて、早すぎる次の実行を招かないためである。</summary>
        private static volatile bool _lastKnownActive = _isRunActive != null;

        private static double _nextWatchTime;

        /// <summary>最後に控えた値。Unity の API を呼ばないので、どのスレッドからでも読める。</summary>
        internal static bool LastKnownActive => _lastKnownActive;

        /// <summary>控えの更新を始める。ドメインの読み込みごとに 1 回だけ呼ぶ。</summary>
        internal static void StartWatching()
        {
            if (_isRunActive == null)
            {
                // リロードのたびに繰り返さないよう、警告は Editor の起動ごとに 1 回にする
                if (!SessionState.GetBool(UnavailableWarnedKey, false))
                {
                    SessionState.SetBool(UnavailableWarnedKey, true);
                    Debug.LogWarning("[TestRunnerCli] この版の Test Framework では実行中かどうかを読めないため、frameworkActive は常に false になります。");
                }

                return;
            }

            EditorApplication.update += Watch;
        }

        /// <summary>今の状態を読んで控える。読めない版では false。メインスレッド専用。</summary>
        internal static bool Refresh()
        {
            var active = _isRunActive != null && _isRunActive();
            _lastKnownActive = active;
            return active;
        }

        /// <summary>指定した実行がもう無いと言い切れるときだけ true。ID が無い・読めない版では判断できないので false。
        /// メインスレッド専用。</summary>
        internal static bool IsRunGone(string runId)
        {
            return _isRunning != null && !string.IsNullOrEmpty(runId) && !_isRunning(runId);
        }

        private static void Watch()
        {
            if (EditorApplication.timeSinceStartup < _nextWatchTime)
            {
                return;
            }

            _nextWatchTime = EditorApplication.timeSinceStartup + WatchIntervalSeconds;
            Refresh();
        }

        private static T FindApi<T>(string methodName, params Type[] parameterTypes) where T : Delegate
        {
            var method = typeof(TestRunnerApi).GetMethod(
                methodName,
                BindingFlags.Static | BindingFlags.Public | BindingFlags.NonPublic,
                null,
                parameterTypes,
                null);
            return method == null ? null : (T)Delegate.CreateDelegate(typeof(T), method, false);
        }
    }
}
#endif
