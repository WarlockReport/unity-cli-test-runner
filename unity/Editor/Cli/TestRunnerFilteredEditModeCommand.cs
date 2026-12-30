#if TESTRUNNER_CLI_AVAILABLE
using Unity.Pipeline.Commands;
using UnityEditor.TestTools.TestRunner.Api;

namespace TestRunnerCli
{
    /// <summary>アセンブリ・カテゴリ・除く完全名で絞り込んで EditMode で実行する Pipeline コマンド。</summary>
    public static class TestRunnerFilteredEditModeCommand
    {
        [CliCommand("wr.testrunner", "run_tests_filtered_editmode", "アセンブリ・含めるカテゴリ・除くカテゴリ・除く完全名(FullName)を組み合わせて絞り込み、1回のExecuteでEditModeテストを非同期実行する。名前・カテゴリ・アセンブリはすべて完全一致で照合する。完了確認はwr.testrunner batch_test_statusをポーリングし、応答とステータスのrequestIdを照合する。", MainThreadRequired = true, Tags = new[] { "tests" })]
        public static TestExecutionResponse RunTestsFilteredEditMode(
            [CliArg("assembly", "基準のアセンブリ名（完全一致、大文字小文字は区別しない）。省略時はEditModeの全アセンブリ")] string assembly = null,
            [CliArg("include-categories", "含めるカテゴリのカンマ区切りリスト（いずれかに当たれば含める）")] string includeCategories = null,
            [CliArg("exclude-categories", "除くカテゴリのカンマ区切りリスト（いずれかに当たれば除く）")] string excludeCategories = null,
            [CliArg("exclude-names", "除く完全名(FullName)のカンマ区切りリスト。クラスの完全名ならクラス全体、メソッドの完全名ならそのメソッドを除く")] string excludeNames = null,
            // Pipeline は double 型の timeout にだけ、CLI の --timeout の残り秒数を渡す
            [CliArg("timeout", "テストの実行を打ち切るまでの秒数(既定300)")] double timeout = 300,
            [CliArg("request-id", "実行を識別するID。同じIDで送り直すと、新しい実行を始めずに受け付け済みの応答を返す。省略すると、テストを始めずに断る")] string requestId = null)
        {
            // ほかの確認や前の実行の取り消しより先に断る
            var rejection = TestRunnerCliUtility.RejectMissingRequestId("run_tests_filtered_editmode", requestId);
            if (rejection != null)
            {
                return rejection;
            }

            var selection = TestSelection.Parse(assembly, includeCategories, excludeCategories, excludeNames);
            if (selection.IsEmpty)
            {
                return TestRunnerCliUtility.CreateErrorResponse(
                    "run_tests_filtered_editmode",
                    "絞り込み条件が指定されていません。assembly・include-categories・exclude-categories・exclude-names のいずれかを指定してください。");
            }

            return TestRunnerBatchRunner.Start(
                "run_tests_filtered_editmode",
                TestMode.EditMode,
                selection.ToFilter(TestMode.EditMode),
                selection.Describe(),
                requestId,
                timeout);
        }
    }
}
#endif
