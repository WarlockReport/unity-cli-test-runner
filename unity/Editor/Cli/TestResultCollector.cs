#if TESTRUNNER_CLI_AVAILABLE
using System;
using System.Collections.Generic;
using UnityEditor.TestTools.TestRunner.Api;
using UnityEngine;

namespace TestRunnerCli
{
    /// <summary>Unity Test Runner APIのコールバックからテスト結果を収集する。
    /// com.unity.pipeline 0.6.0-exp.1 で <c>Unity.Pipeline.Editor.Testing.TestResultCollector</c> が
    /// internal化されたため、本パッケージ側で持つ実装。失敗の通知（<see cref="OnError"/>）と、実行の途中で
    /// 登録したときの結果の組み立て直しは、同パッケージ1.2版の同名型に合わせてある。
    ///
    /// 本体の同名型と違い、同期モード（WaitForCompletionAsync / SetError / TaskCompletionSource）を持たない。
    /// EditMode・PlayModeとも結果はステータスファイル経由で渡し、待ち合わせが要らないためである。
    /// 二重完了ガードも、TaskCompletionSourceの完了状態ではなく<see cref="m_HasCompleted"/>で行う。
    ///
    /// 通知は登録済みの全コールバックに配られ、どの実行のものかは引数から分からない。別の実行が割り込んで
    /// いないかは、<see cref="OnRunFinished"/>・<see cref="OnRunFailed"/>を受け取る側が確かめる。
    ///
    /// ログのprefixはパッケージ本体（[TestResultCollector]）と区別できるよう [TestRunnerCli] にしてある。</summary>
    internal sealed class TestResultCollector : IErrorCallbacks
    {
        /// <summary><see cref="Cancel"/>が立てる。trueになって以降のコールバックは無視される。</summary>
        public bool IsCancelled { get; set; }
        /// <summary>ここまでに収集した個々のテスト結果。</summary>
        public List<TestResult> Results { get; } = new List<TestResult>();
        /// <summary>完了した実行の結果ツリーのルート。<see cref="RunFinished"/>が設定する。</summary>
        public ITestResultAdaptor RootResult { get; private set; }

        /// <summary><see cref="RunFinished"/>が実行の完了を処理したときに呼ばれる。</summary>
        public Action OnRunFinished { get; set; }

        /// <summary>Test Frameworkが実行を失敗させたときに、その理由を渡して呼ばれる。
        /// この場合<see cref="RunFinished"/>は来ない。</summary>
        public Action<string> OnRunFailed { get; set; }

        /// <summary>二重完了ガード。完了（<see cref="RunFinished"/>）か失敗（<see cref="OnError"/>）を処理したら立てる。
        /// <see cref="RunStarted"/>でリセットしないことが重要である。TestRunnerApiに登録されたまま残った
        /// コレクタは後続の実行の通知も受け取るため、リセットすると終わった実行の完了をもう一度報告してしまう。</summary>
        private bool m_HasCompleted;

        /// <summary>実行の途中（ドメインリロードの後）で登録されたコレクタかどうか。</summary>
        private readonly bool m_AttachedMidRun;

        /// <summary>コレクタを作る。</summary>
        /// <param name="attachedMidRun">実行が始まった後に登録するならtrue。</param>
        public TestResultCollector(bool attachedMidRun)
        {
            m_AttachedMidRun = attachedMidRun;
        }

        /// <summary>ICallbacks: 実行が開始された。</summary>
        /// <param name="testsToRun">これから実行されるテスト。</param>
        public void RunStarted(ITestAdaptor testsToRun)
        {
            if (IsCancelled) return;

            Results.Clear();
            Debug.Log($"[TestRunnerCli] Run started: {testsToRun.TestCaseCount} test(s)");
        }

        /// <summary>ICallbacks: 個々のテストが開始された。何もしない。</summary>
        /// <param name="test">これから実行されるテスト。</param>
        public void TestStarted(ITestAdaptor test)
        {
            // テスト開始時に行うことはない
        }

        /// <summary>ICallbacks: 個々の（スイートでない）テストが完了した。</summary>
        /// <param name="result">完了したテストの結果。</param>
        public void TestFinished(ITestResultAdaptor result)
        {
            if (IsCancelled) return;
            if (result.Test.IsSuite) return;

            Results.Add(BuildTestResult(result));
        }

        /// <summary>ICallbacks: 実行全体が完了した。</summary>
        /// <param name="result">実行の結果ツリーのルート。</param>
        public void RunFinished(ITestResultAdaptor result)
        {
            if (IsCancelled)
            {
                Debug.Log("[TestRunnerCli] Ignoring RunFinished from cancelled run");
                return;
            }

            // 古いコレクタが後続の実行のRunFinishedを受け取りうる（m_HasCompletedの説明を参照）。
            // ここで弾かないとOnRunFinishedが二重に発火し、書き終えた結果を別の内容で上書きする。
            if (m_HasCompleted)
            {
                Debug.Log("[TestRunnerCli] Ignoring duplicate RunFinished (already completed)");
                return;
            }

            RootResult = result;
            m_HasCompleted = true;

            // 実行の途中で登録した場合、それより前のTestFinishedは前のドメインのコレクタに配られており、
            // Resultsには後半しか無いことがある（EditModeの途中のリロード）。正となる結果ツリーから
            // 組み立て直す。通常のドメイン内の経路ではResultsは既に埋まっている。
            if (m_AttachedMidRun || Results.Count == 0)
            {
                Results.Clear();
                CollectLeafResults(result);
            }

            var total = result.PassCount + result.FailCount + result.SkipCount + result.InconclusiveCount;
            Debug.Log($"[TestRunnerCli] Run finished: {total} total, {result.PassCount} passed, {result.FailCount} failed");

            OnRunFinished?.Invoke();
        }

        /// <summary>IErrorCallbacks: Test Frameworkが実行を失敗させた（準備の失敗、Play Modeの中断など）。</summary>
        /// <param name="message">失敗の理由。</param>
        public void OnError(string message)
        {
            if (IsCancelled || m_HasCompleted) return;

            m_HasCompleted = true;
            OnRunFailed?.Invoke(message);
        }

        /// <summary>結果の収集をキャンセルする。以降のコールバックは無視される。</summary>
        public void Cancel()
        {
            IsCancelled = true;
        }

        /// <summary>結果ツリーから葉（スイートでない）のテスト結果を再帰的に集める。
        /// 逐次のTestFinishedを受け取れないタイミングで登録された場合（ドメインリロード後の再開）に、
        /// RunFinishedでResultsを組み立て直すために使う。</summary>
        private void CollectLeafResults(ITestResultAdaptor result)
        {
            if (result == null) return;

            if (!result.Test.IsSuite && !result.Test.HasChildren)
            {
                Results.Add(BuildTestResult(result));
                return;
            }

            if (result.Children != null)
            {
                foreach (var child in result.Children)
                {
                    CollectLeafResults(child);
                }
            }
        }

        private static TestResult BuildTestResult(ITestResultAdaptor result)
        {
            return new TestResult
            {
                FullName = result.Test.FullName,
                Status = result.TestStatus.ToString(),
                Duration = result.Duration,
                Message = Truncate(result.Message, 10000),
                StackTrace = Truncate(result.StackTrace, 10000)
            };
        }

        private static string Truncate(string s, int maxLength)
        {
            if (s == null || s.Length <= maxLength) return s;
            return s.Substring(0, maxLength) + "\n... (truncated)";
        }
    }
}
#endif
