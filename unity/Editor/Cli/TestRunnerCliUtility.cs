#if TESTRUNNER_CLI_AVAILABLE
using System;
using System.Linq;

namespace TestRunnerCli
{
    /// <summary>起動コマンド共通の、引数の解析と断るときの応答の組み立て。</summary>
    internal static class TestRunnerCliUtility
    {
        internal static string[] ParseFullNames(string fullNames)
        {
            if (string.IsNullOrWhiteSpace(fullNames))
            {
                return Array.Empty<string>();
            }

            return fullNames
                .Split(',')
                .Select(name => name.Trim())
                .Where(name => name.Length > 0)
                .ToArray();
        }

        /// <summary>EditMode の起動に request-id が無ければ、断る応答を返す。あれば null を返す。</summary>
        /// <remarks>
        /// EditMode が同期だった版のプラグインは request-id を渡さず、起動の応答をそのまま結果として読むので、始めてしまうと
        /// 「0 件」の成功に見える。引数を必須にすると CLI が先に断り、プラグインを上げる案内が伝わらないため、ここで確かめる。
        /// </remarks>
        internal static TestExecutionResponse RejectMissingRequestId(string command, string requestId)
        {
            if (!string.IsNullOrWhiteSpace(requestId))
            {
                return null;
            }

            return CreateErrorResponse(
                command,
                "request-idが指定されていません。この版のEditModeのテスト実行は非同期で、--request-id が要ります。" +
                "Claude Code プラグイン wr-unity-cli-tools が 1.0.3 以前なら、1.2.0 以降に上げてください。" +
                "この実行ではテストを1件も流していません。",
                "REQUEST_ID_REQUIRED");
        }

        /// <summary>何も始めずに断る応答を作る。</summary>
        /// <param name="errorCode">呼び出し元が断られた理由を見分けるためのコード。見分ける必要が無ければ null（JSONに出ない）。</param>
        internal static TestExecutionResponse CreateErrorResponse(string command, string message, string errorCode = null)
        {
            return new TestExecutionResponse
            {
                Success = false,
                Command = command,
                Error = message,
                ErrorCode = errorCode,
                ExecutedAt = DateTime.UtcNow
            };
        }
    }
}
#endif
