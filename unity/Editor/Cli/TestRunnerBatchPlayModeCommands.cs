#if TESTRUNNER_CLI_AVAILABLE
using Newtonsoft.Json.Linq;
using Unity.Pipeline.Commands;
using UnityEditor.TestTools.TestRunner.Api;

namespace TestRunnerCli
{
    /// <summary>PlayModeの起動コマンドと、両モード共通の状況取得・キャンセルのコマンド。ロジックは持たず
    /// <see cref="TestRunnerBatchRunner"/>を呼ぶだけ。</summary>
    public static class TestRunnerBatchPlayModeCommands
    {
        [CliCommand("wr.testrunner", "run_tests_batch_playmode", "複数の完全名(FullName)をカンマ区切りで受け取り、1回のExecuteでPlayModeテストをまとめて非同期実行する。完了確認はwr.testrunner batch_test_statusをポーリングし、応答とステータスのrequestIdを照合する。", MainThreadRequired = true, Tags = new[] { "tests" })]
        public static TestExecutionResponse RunTestsBatchPlayMode(
            [CliArg("full-names", "実行する完全名(FullName)のカンマ区切りリスト", Required = true)] string fullNames,
            [CliArg("async-tests", "非同期実行するかどうか。PlayModeはPlay Mode突入でドメインリロードが発生するため、falseのままではエラーになる。", Required = true)] bool asyncTests = false,
            [CliArg("request-id", "実行を識別するID。同じIDで送り直すと、新しい実行を始めずに受け付け済みの応答を返す。省略時は自動で作る")] string requestId = null)
        {
            if (!asyncTests)
            {
                return TestRunnerCliUtility.CreateErrorResponse(
                    "run_tests_batch_playmode",
                    "PlayModeのバッチテストは同期実行できません。Play Mode突入がドメインリロードを伴いHTTPリクエストが失われるため、" +
                    "--async-tests trueを指定し、wr.testrunner batch_test_statusをポーリングしてください。");
            }

            var names = TestRunnerCliUtility.ParseFullNames(fullNames);
            if (names.Length == 0)
            {
                return TestRunnerCliUtility.CreateErrorResponse(
                    "run_tests_batch_playmode",
                    "full-namesが空です。カンマ区切りの完全名を1件以上指定してください。");
            }

            return TestRunnerBatchRunner.Start(
                "run_tests_batch_playmode",
                TestMode.PlayMode,
                new Filter { testMode = TestMode.PlayMode, testNames = names },
                $"full-names: {string.Join(",", names)}",
                requestId,
                null);
        }

        [CliCommand("wr.testrunner", "run_tests_filtered_playmode", "アセンブリ・含めるカテゴリ・除くカテゴリ・除く完全名(FullName)を組み合わせて絞り込み、1回のExecuteでPlayModeテストを非同期実行する。名前・カテゴリ・アセンブリはすべて完全一致で照合する。完了確認はwr.testrunner batch_test_statusをポーリングし、応答とステータスのrequestIdを照合する。", MainThreadRequired = true, Tags = new[] { "tests" })]
        public static TestExecutionResponse RunTestsFilteredPlayMode(
            [CliArg("async-tests", "非同期実行するかどうか。PlayModeはPlay Mode突入でドメインリロードが発生するため、falseのままではエラーになる。", Required = true)] bool asyncTests = false,
            [CliArg("assembly", "基準のアセンブリ名（完全一致、大文字小文字は区別しない）。省略時はPlayModeの全アセンブリ")] string assembly = null,
            [CliArg("include-categories", "含めるカテゴリのカンマ区切りリスト（いずれかに当たれば含める）")] string includeCategories = null,
            [CliArg("exclude-categories", "除くカテゴリのカンマ区切りリスト（いずれかに当たれば除く）")] string excludeCategories = null,
            [CliArg("exclude-names", "除く完全名(FullName)のカンマ区切りリスト。クラスの完全名ならクラス全体、メソッドの完全名ならそのメソッドを除く")] string excludeNames = null,
            [CliArg("request-id", "実行を識別するID。同じIDで送り直すと、新しい実行を始めずに受け付け済みの応答を返す。省略時は自動で作る")] string requestId = null)
        {
            if (!asyncTests)
            {
                return TestRunnerCliUtility.CreateErrorResponse(
                    "run_tests_filtered_playmode",
                    "PlayModeのテストは同期実行できません。Play Mode突入がドメインリロードを伴いHTTPリクエストが失われるため、" +
                    "--async-tests trueを指定し、wr.testrunner batch_test_statusをポーリングしてください。");
            }

            var selection = TestSelection.Parse(assembly, includeCategories, excludeCategories, excludeNames);
            if (selection.IsEmpty)
            {
                return TestRunnerCliUtility.CreateErrorResponse(
                    "run_tests_filtered_playmode",
                    "絞り込み条件が指定されていません。assembly・include-categories・exclude-categories・exclude-names のいずれかを指定してください。");
            }

            return TestRunnerBatchRunner.Start(
                "run_tests_filtered_playmode",
                TestMode.PlayMode,
                selection.ToFilter(TestMode.PlayMode),
                selection.Describe(),
                requestId,
                null);
        }

        [CliCommand("wr.testrunner", "batch_test_status", "自前コマンドで起動したテスト実行（EditMode・PlayMode）の状況と結果を取得する。frameworkActiveは、起動元を問わずTest Frameworkの実行（取り消し後の後片付けを含む）が残っていればtrue", MainThreadRequired = false, Tags = new[] { "tests" })]
        public static JObject BatchTestStatus()
        {
            return TestRunnerBatchStateFiles.GetStatus();
        }

        [CliCommand("wr.testrunner", "batch_cancel_tests", "自前コマンドで起動した実行中のテスト（EditMode・PlayMode）をキャンセルする（パッケージ本体のtest cancelはこの実行には作用しない）。後片付けの終わりはbatch_test_statusのframeworkActiveで確かめる", MainThreadRequired = true, Tags = new[] { "tests" })]
        public static JObject BatchCancelTests()
        {
            return TestRunnerBatchRunner.Cancel();
        }
    }
}
#endif
