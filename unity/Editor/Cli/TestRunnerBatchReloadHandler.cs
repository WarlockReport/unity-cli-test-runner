#if TESTRUNNER_CLI_AVAILABLE
using UnityEditor;

namespace TestRunnerCli
{
    /// <summary>ドメインの読み込みごとに、Test Framework の実行状態の監視を始め、リロードをまたいだバッチ実行の
    /// 結果コレクタを再登録する（リロードでコールバックの登録が失われるため）。
    ///
    /// 再登録に EditorApplication.delayCall を使わないのは、Editor が背面にあり Play Mode でもない間は呼ばれず、
    /// EditMode の実行がリロードをまたぐと完了通知を受け取れないためである。update は背面でも呼ばれる。</summary>
    [InitializeOnLoad]
    public static class TestRunnerBatchReloadHandler
    {
        static TestRunnerBatchReloadHandler()
        {
            TestFrameworkRunState.StartWatching();
            EditorApplication.update += ReattachOnce;
        }

        private static void ReattachOnce()
        {
            EditorApplication.update -= ReattachOnce;
            TestRunnerBatchRunner.ReattachAfterReload();
        }
    }
}
#endif
