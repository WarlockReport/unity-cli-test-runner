#if TESTRUNNER_CLI_AVAILABLE
using Unity.Pipeline.Commands;
using UnityEditor.TestTools.TestRunner.Api;

namespace TestRunnerCli
{
    /// <summary>複数の完全名(FullName)をまとめてEditModeで実行するPipelineコマンド。</summary>
    public static class TestRunnerBatchEditModeCommand
    {
        [CliCommand("wr.testrunner", "run_tests_batch_editmode", "複数の完全名(FullName)をカンマ区切りで受け取り、1回のExecuteでEditModeテストをまとめて非同期実行する。完了確認はwr.testrunner batch_test_statusをポーリングし、応答とステータスのrequestIdを照合する。", MainThreadRequired = true, Tags = new[] { "tests" })]
        public static TestExecutionResponse RunTestsBatchEditMode(
            [CliArg("full-names", "実行する完全名(FullName)のカンマ区切りリスト", Required = true)] string fullNames,
            // Pipeline は double 型の timeout にだけ、CLI の --timeout の残り秒数を渡す
            [CliArg("timeout", "テストの実行を打ち切るまでの秒数(既定300)")] double timeout = 300,
            [CliArg("request-id", "実行を識別するID。同じIDで送り直すと、新しい実行を始めずに受け付け済みの応答を返す。省略すると、テストを始めずに断る")] string requestId = null)
        {
            // ほかの確認や前の実行の取り消しより先に断る
            var rejection = TestRunnerCliUtility.RejectMissingRequestId("run_tests_batch_editmode", requestId);
            if (rejection != null)
            {
                return rejection;
            }

            var names = TestRunnerCliUtility.ParseFullNames(fullNames);
            if (names.Length == 0)
            {
                return TestRunnerCliUtility.CreateErrorResponse(
                    "run_tests_batch_editmode",
                    "full-namesが空です。カンマ区切りの完全名を1件以上指定してください。");
            }

            return TestRunnerBatchRunner.Start(
                "run_tests_batch_editmode",
                TestMode.EditMode,
                new Filter { testMode = TestMode.EditMode, testNames = names },
                $"full-names: {string.Join(",", names)}",
                requestId,
                timeout);
        }
    }
}
#endif
