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
