#if TESTRUNNER_CLI_AVAILABLE
using System;
using System.IO;
using Newtonsoft.Json;
using Newtonsoft.Json.Linq;
using UnityEngine;

namespace TestRunnerCli
{
    /// <summary>実行中のバッチ実行の記録。ドメインリロードを越えて持ち回るためファイルに保存する。</summary>
    [Serializable]
    internal sealed class BatchTestRequest
    {
        /// <summary>今回の実行の識別子。</summary>
        public string requestId;
        /// <summary>適用したフィルタの説明。応答の filterApplied になる。</summary>
        public string filter;
        /// <summary>EditMode または PlayMode。</summary>
        public string mode;
        /// <summary>Test Framework 側の実行 ID（TestRunnerApi.Execute の戻り値）。取り消しに使う。</summary>
        public string runId;
        /// <summary>この時刻を過ぎたら実行を打ち切る。期限が無ければ null。</summary>
        public DateTime? deadlineUtc;
        /// <summary>期限の元になった秒数。リロード後でもタイムアウトの文言に出せるように持つ。</summary>
        public double? timeoutSeconds;
    }

    /// <summary>リクエストファイル（実行中の印）とステータスファイル（終わった実行の結果）の読み書き。
    ///
    /// batch_test_status はメインスレッドが塞がっていても答えられるよう別スレッドで動く。ここではメインスレッド専用の
    /// API を呼ばず、2 つのファイルの切り替わりの途中が見えないよう、読み書きを同じロックで囲む。</summary>
    internal static class TestRunnerBatchStateFiles
    {
        private const string RequestFilePath = "Temp/testrunner_cli_batch_request.json";
        private const string StatusFilePath = "Temp/testrunner_cli_batch_status.json";

        private static readonly object _fileLock = new object();

        /// <summary>実行の開始を記録し、前回の結果を消す。</summary>
        internal static void Begin(BatchTestRequest request)
        {
            lock (_fileLock)
            {
                WriteRequest(request);
                File.Delete(StatusFilePath);
            }
        }

        /// <summary>Test Framework 側の実行 ID を書き足す。その間に実行が終わってリクエストファイルが消えていたら、
        /// 終わった実行を「実行中」に戻さないよう何も書かない。</summary>
        internal static void RecordRunId(BatchTestRequest request)
        {
            lock (_fileLock)
            {
                if (ReadRequest()?.requestId == request.requestId)
                {
                    WriteRequest(request);
                }
            }
        }

        /// <summary>実行の終わりを記録する。</summary>
        internal static void Finish(JObject status)
        {
            lock (_fileLock)
            {
                File.WriteAllText(StatusFilePath, status.ToString(Formatting.Indented));
                File.Delete(RequestFilePath);
            }
        }

        /// <summary>まだ終わっていない実行の記録。無ければ（読めない場合も）null。
        /// ステータスファイルがあれば実行は終わっている（リクエストファイルの削除に失敗して残っただけ）と見なす。</summary>
        internal static BatchTestRequest ReadRequest()
        {
            lock (_fileLock)
            {
                if (!File.Exists(RequestFilePath) || File.Exists(StatusFilePath))
                {
                    return null;
                }

                try
                {
                    return JsonConvert.DeserializeObject<BatchTestRequest>(File.ReadAllText(RequestFilePath));
                }
                catch (Exception ex) when (ex is JsonException || ex is IOException)
                {
                    Debug.LogWarning($"[TestRunnerCli] バッチ実行のリクエストファイルを読めませんでした: {ex.Message}");
                    return null;
                }
            }
        }

        /// <summary>同じ requestId の実行をすでに受け付けていれば、その内容を返す。実行中か終わったかは問わない。</summary>
        internal static BatchTestRequest FindAccepted(string requestId)
        {
            lock (_fileLock)
            {
                var request = ReadRequest();
                if (request?.requestId == requestId)
                {
                    return request;
                }

                var status = ReadStatusFile();
                if ((string)status?["requestId"] != requestId)
                {
                    return null;
                }

                return new BatchTestRequest
                {
                    requestId = requestId,
                    filter = (string)status["filterApplied"],
                    mode = (string)status["mode"]
                };
            }
        }

        /// <summary>batch_test_status の返り値。どのスレッドからでも呼べる。
        /// 文字列ではなく JSON のまま返すのは、文字列だとコマンド結果の直列化で二重エンコードされ、
        /// クライアントが 2 回パースする必要があるため。</summary>
        internal static JObject GetStatus()
        {
            JObject status;
            lock (_fileLock)
            {
                status = ReadStatusFile() ?? DescribeRunning() ?? new JObject
                {
                    ["status"] = "no_tests",
                    ["message"] = "バッチ実行はまだ開始されていません。"
                };
            }

            status["frameworkActive"] = TestFrameworkRunState.LastKnownActive;
            return status;
        }

        /// <summary>実行を特定する項目を入れたステータスを作る。</summary>
        internal static JObject CreateStatus(string status, BatchTestRequest request)
        {
            return new JObject
            {
                ["status"] = status,
                ["requestId"] = request.requestId,
                ["mode"] = request.mode,
                ["filterApplied"] = request.filter
            };
        }

        /// <summary>ステータスファイルが無ければ null。</summary>
        private static JObject ReadStatusFile()
        {
            if (!File.Exists(StatusFilePath))
            {
                return null;
            }

            try
            {
                return ParseStatus(File.ReadAllText(StatusFilePath));
            }
            catch (IOException ex)
            {
                return Malformed(ex.Message);
            }
        }

        /// <summary>リクエストファイルが無ければ null。</summary>
        private static JObject DescribeRunning()
        {
            if (!File.Exists(RequestFilePath))
            {
                return null;
            }

            // requestId を読めないまま running と答えると、呼び出し元が今回の実行かどうかを見分けられない
            var request = ReadRequest();
            return string.IsNullOrEmpty(request?.requestId)
                ? Malformed("リクエストファイルから requestId を読めませんでした。")
                : CreateStatus("running", request);
        }

        /// <summary>ステータス JSON 文字列を 1 つの完全な JSON 文書として読む。空・パース不能・文書の後ろに余計な文字が
        /// 残っている場合は、例外にせず status="malformed" を返す。壊れたファイルでポーリングごと失敗させないためである。</summary>
        private static JObject ParseStatus(string text)
        {
            if (string.IsNullOrWhiteSpace(text))
            {
                return Malformed(text);
            }

            try
            {
                // DateParseHandling.None: ISO-8601 文字列を Date 型に変換させず、ファイルの値をそのまま通す
                using (var reader = new JsonTextReader(new StringReader(text)) { DateParseHandling = DateParseHandling.None })
                {
                    var document = JToken.ReadFrom(reader);

                    // 短い書き込みが長い旧ファイルを上書きした場合、先頭の文書だけ読めて後ろに残骸が残る。
                    // それを現在のステータスとして返さないよう、文書の後ろが終端であることを確かめる
                    if (reader.Read())
                    {
                        return Malformed(text);
                    }

                    return document is JObject status && IsCurrentFormat(status) ? status : Malformed(text);
                }
            }
            catch (JsonReaderException)
            {
                return Malformed(text);
            }
        }

        /// <summary>今の版の形式かどうか。旧版が書いたステータスファイルが Temp/ に残っていることがあり、
        /// 結果のキーが PascalCase のものや requestId を持たないものは、スクリプトが今回の結果として読めない。</summary>
        private static bool IsCurrentFormat(JObject status)
        {
            if (status["status"]?.Type != JTokenType.String || status["requestId"]?.Type != JTokenType.String)
            {
                return false;
            }

            var hasLegacyResults = status["results"] is JArray results
                && results.Count > 0
                && results[0] is JObject first
                && first.ContainsKey("FullName");
            return !hasLegacyResults;
        }

        private static JObject Malformed(string text)
        {
            return new JObject { ["status"] = "malformed", ["raw"] = text ?? string.Empty };
        }

        private static void WriteRequest(BatchTestRequest request)
        {
            File.WriteAllText(RequestFilePath, JsonConvert.SerializeObject(request));
        }
    }
}
#endif
