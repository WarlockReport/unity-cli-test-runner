#if TESTRUNNER_CLI_AVAILABLE
using System;
using System.Globalization;
using Newtonsoft.Json.Linq;
using UnityEditor;
using UnityEditor.TestTools.TestRunner.Api;
using UnityEngine;

namespace TestRunnerCli
{
    /// <summary>バッチ実行の開始・監視・終了。EditMode・PlayMode とも、起動だけして結果はステータスファイルに書く。
    /// 実行中の状態は <see cref="TestRunnerBatchStateFiles"/> がファイルに持ち、ここの静的フィールドは
    /// 今のドメインで登録したものだけを指す（ドメインリロードで失われ、<see cref="ReattachAfterReload"/> が作り直す）。
    /// すべてメインスレッドで呼ぶ。</summary>
    internal static class TestRunnerBatchRunner
    {
        internal const string UnsavedChangesCode = "UNSAVED_CHANGES";
        internal const string PreviousRunActiveCode = "PREVIOUS_RUN_ACTIVE";

        /// <summary>実行が消えたと判断するまでに、消えた状態が続くべき秒数と update の回数。
        /// メインスレッドが長く塞がった直後は 1 回の update で秒数だけが過ぎるため、両方を満たすことを求める。</summary>
        private const double VanishedGraceSeconds = 3;
        private const int VanishedMinUpdates = 5;

        private static BatchTestRequest _activeRequest;
        private static TestResultCollector _activeCollector;

        private static double _vanishedSince;
        private static int _vanishedUpdates;

        /// <summary>テストを非同期で始める。確認の順序は呼び出し元との契約なので変えない。
        /// 応答が届かなかった呼び出し元は、同じ requestId で送り直せば、二重に実行されずに同じ実行を追える。</summary>
        /// <param name="timeoutSeconds">実行を打ち切るまでの秒数。null なら打ち切らない。</param>
        internal static TestExecutionResponse Start(string command, TestMode mode, Filter filter,
            string description, string requestId, double? timeoutSeconds)
        {
            var id = string.IsNullOrWhiteSpace(requestId) ? Guid.NewGuid().ToString("N") : requestId;

            var accepted = TestRunnerBatchStateFiles.FindAccepted(id);
            if (accepted != null)
            {
                return CreateAcceptedResponse(command, accepted, "同じrequest-idの実行を受け付け済みのため、新しい実行は始めていません。");
            }

            // 前の実行を取り消すより先に確かめ、断るときは何も変えない
            var unsavedProblem = TestRunnerUnsavedState.DescribeProblem();
            if (unsavedProblem != null)
            {
                return TestRunnerCliUtility.CreateErrorResponse(command, unsavedProblem, UnsavedChangesCode);
            }

            var previous = TestRunnerBatchStateFiles.ReadRequest();
            var cancelRequested = previous != null
                && CancelRun(previous, CreateMessageStatus("cancelled", previous, "次のテスト実行の要求を受けたため、実行を取り消しました。"));
            if (TestFrameworkRunState.Refresh() || cancelRequested)
            {
                // 後片付けが終わる前に次を始めると、一時シーンの保存確認ダイアログで Editor が止まることがある
                return TestRunnerCliUtility.CreateErrorResponse(
                    command,
                    (cancelRequested
                        ? "前のバッチ実行を取り消しましたが、Test Frameworkの後片付けが終わっていません。"
                        : "Test Frameworkの別の実行が終わっていません。") +
                    "wr.testrunner batch_test_statusのframeworkActiveがfalseになってから送り直してください。",
                    PreviousRunActiveCode);
            }

            var deadlineUtc = ToDeadline(timeoutSeconds);
            var request = new BatchTestRequest
            {
                requestId = id,
                filter = description,
                mode = mode.ToString(),
                deadlineUtc = deadlineUtc,
                timeoutSeconds = deadlineUtc.HasValue ? timeoutSeconds : null
            };
            Launch(request, filter);
            return CreateAcceptedResponse(command, request, $"{request.mode}テストを開始しました。");
        }

        /// <summary>実行中のバッチ実行を取り消す（batch_cancel_tests）。</summary>
        internal static JObject Cancel()
        {
            var request = TestRunnerBatchStateFiles.ReadRequest();
            if (request == null)
            {
                return new JObject { ["status"] = "no_tests", ["message"] = "実行中のバッチテストはありません。" };
            }

            var status = CreateMessageStatus("cancelled", request, "バッチテスト実行をキャンセルしました。");
            CancelRun(request, status);
            return status;
        }

        /// <summary>ドメインリロードをまたいだ実行があれば、結果コレクタの登録と期限の監視を再開する。
        /// 実行そのものは Test Framework が自動で再開する（TestJobDataHolder）ため、api.Execute は呼ばない。
        /// 呼ぶと同じ実行が二重に始まる。</summary>
        internal static void ReattachAfterReload()
        {
            // リロード後の最初の update で、これより先に新しい実行が始まっていることがある
            if (_activeRequest != null)
            {
                return;
            }

            var request = TestRunnerBatchStateFiles.ReadRequest();
            if (request == null)
            {
                return;
            }

            try
            {
                Track(request, ScriptableObject.CreateInstance<TestRunnerApi>(), attachedMidRun: true);
            }
            catch (Exception ex)
            {
                // リクエストファイルだけが残ると running のまま終わらなくなるので、エラーとして終わらせる
                Debug.LogError($"[TestRunnerCli] ドメインリロード後のバッチ実行への再接続に失敗しました: {ex.Message}");
                Finish(CreateMessageStatus("error", request, ex.Message));
            }
        }

        private static void Launch(BatchTestRequest request, Filter filter)
        {
            TestRunnerBatchStateFiles.Begin(request);
            try
            {
                var api = ScriptableObject.CreateInstance<TestRunnerApi>();
                Track(request, api, attachedMidRun: false);
                request.runId = api.Execute(new ExecutionSettings(filter));
                TestRunnerBatchStateFiles.RecordRunId(request);
            }
            catch (Exception ex)
            {
                Debug.LogError($"[TestRunnerCli] テスト実行を開始できませんでした: {ex}");
                CancelRun(request, CreateMessageStatus("error", request, $"テスト実行を開始できませんでした: {ex.Message}"));
            }

            // 直後の batch_test_status が、始まったばかりの実行を frameworkActive=false と答えないようにする
            TestFrameworkRunState.Refresh();
        }

        /// <summary>完了・失敗の通知を受け取るコレクタを登録し、監視を始める。終わるまで、背面の Editor も動かし続ける。</summary>
        private static void Track(BatchTestRequest request, TestRunnerApi api, bool attachedMidRun)
        {
            StopTracking();

            var collector = new TestResultCollector(attachedMidRun);
            // 通知は別の実行のものでも届くため、結果として書く前に割り込みが無いことを確かめる。
            // 通知を出した実行は、その時点ではまだ実行中として一覧に残っている
            collector.OnRunFinished = () =>
            {
                if (!EndIfInterrupted(request))
                {
                    Finish(CreateCompletedStatus(request, collector));
                }
            };
            collector.OnRunFailed = message =>
            {
                if (!EndIfInterrupted(request))
                {
                    Finish(CreateMessageStatus("error", request, message));
                }
            };

            _activeRequest = request;
            _activeCollector = collector;
            _vanishedUpdates = 0;
            api.RegisterCallbacks(collector);
            EditorApplication.update += Monitor;
            TestRunnerAutoTick.Begin();
        }

        private static void StopTracking()
        {
            EditorApplication.update -= Monitor;
            _activeRequest = null;

            var collector = _activeCollector;
            _activeCollector = null;
            if (collector == null)
            {
                return;
            }

            // 登録は Test Framework 全体で共有されるため、残すと次の実行の通知まで受け取ってしまう
            collector.Cancel();
            TestRunnerApi.UnregisterTestCallback(collector);
        }

        /// <summary>今の実行を終わらせる。監視を外すより先にファイルへ書くのは、書き込みに失敗しても監視を残し、
        /// 実行が消えたことを検知して改めて終わらせられるようにするためである。
        /// どの終わり方もここを通る。</summary>
        private static void Finish(JObject status)
        {
            // 書き込みに失敗し続けても CPU を使い続けないよう、ファイルより先に止める
            TestRunnerAutoTick.End();
            TestRunnerBatchStateFiles.Finish(status);
            StopTracking();
        }

        /// <summary>実行を取り消し、<paramref name="status"/> で終わらせる。後片付けは Test Framework が数秒かけて行う。</summary>
        /// <returns>Test Framework が取り消しを受け付けたら true。実行がもう無い・すでに取り消し中なら false。</returns>
        private static bool CancelRun(BatchTestRequest request, JObject status)
        {
            var accepted = !string.IsNullOrEmpty(request.runId) && TestRunnerApi.CancelTestRun(request.runId);
            Finish(status);

            // 取り消したのが PlayMode の実行のときだけ抜ける。それ以外の Play Mode はユーザーが自分で入ったものである。
            // 突入の途中（isPlaying はまだ false）で取り消しても、後から Play Mode に入ったままにならないようにする
            if (accepted && request.mode == nameof(TestMode.PlayMode) && EditorApplication.isPlayingOrWillChangePlaymode)
            {
                Debug.Log("[TestRunnerCli] バッチテストキャンセルのためPlay Modeを終了します。");
                EditorApplication.ExitPlaymode();
            }

            return accepted;
        }

        /// <summary>別の実行が割り込んでいたら、今の実行を取り消して error で終わらせる。
        /// Pipeline 本体の test run や Test Runner ウィンドウは、実行中かどうかを確かめずに次を始める。
        /// 通知からはどちらの実行のものか見分けられず、相手の結果を今回の結果として書きかねないため、確定をあきらめる。
        /// 相手の実行には触らない。</summary>
        /// <returns>割り込みがあって終わらせたら true。</returns>
        private static bool EndIfInterrupted(BatchTestRequest request)
        {
            if (!TestFrameworkRunState.HasOtherRun(request.runId))
            {
                return false;
            }

            CancelRun(request, CreateMessageStatus("error", request,
                "別のテスト実行が割り込んだため、結果を確定できません。割り込んだ実行が終わってから、実行し直してください。"));
            return true;
        }

        /// <summary>完了通知だけでは終わらない実行（割り込み・期限切れ・通知の無い終わり方）を見つけて終わらせる。</summary>
        private static void Monitor()
        {
            var request = _activeRequest;
            if (request == null || EndIfInterrupted(request))
            {
                return;
            }

            if (request.deadlineUtc.HasValue && DateTime.UtcNow >= request.deadlineUtc.Value)
            {
                CancelRun(request, CreateMessageStatus("error", request,
                    $"テスト実行が{FormatSeconds(request.timeoutSeconds)}秒でタイムアウトしました。"));
                return;
            }

            if (HasVanished(request))
            {
                Finish(CreateMessageStatus("error", request,
                    "テスト実行が結果を残さずに終わりました（保存確認ダイアログのキャンセル、Test Runnerウィンドウからの取り消しなど）。"));
            }
        }

        /// <summary>Test Framework から実行が消えた状態が続いているかどうか。保存確認ダイアログのキャンセルや、
        /// 他からの取り消しでは、完了もエラーも通知されないまま実行が消える。
        /// 起動の直後は実行 ID が登録済みなので消えたとは見なされない。リロードをまたぐときは数え直しになる。</summary>
        private static bool HasVanished(BatchTestRequest request)
        {
            if (!TestFrameworkRunState.IsRunGone(request.runId) || EditorApplication.isCompiling || EditorApplication.isUpdating)
            {
                _vanishedUpdates = 0;
                return false;
            }

            if (_vanishedUpdates == 0)
            {
                _vanishedSince = EditorApplication.timeSinceStartup;
            }

            _vanishedUpdates++;
            return _vanishedUpdates >= VanishedMinUpdates
                && EditorApplication.timeSinceStartup - _vanishedSince >= VanishedGraceSeconds;
        }

        private static JObject CreateCompletedStatus(BatchTestRequest request, TestResultCollector collector)
        {
            var root = collector.RootResult;
            var status = TestRunnerBatchStateFiles.CreateStatus("completed", request);
            status["duration"] = Math.Round(root.Duration, 2);
            status["summary"] = JObject.FromObject(new TestSummary
            {
                Total = root.PassCount + root.FailCount + root.SkipCount + root.InconclusiveCount,
                Passed = root.PassCount,
                Failed = root.FailCount,
                Skipped = root.SkipCount,
                Inconclusive = root.InconclusiveCount
            });
            status["results"] = JArray.FromObject(collector.Results);
            return status;
        }

        private static JObject CreateMessageStatus(string status, BatchTestRequest request, string message)
        {
            var result = TestRunnerBatchStateFiles.CreateStatus(status, request);
            result["message"] = message;
            return result;
        }

        private static TestExecutionResponse CreateAcceptedResponse(string command, BatchTestRequest request, string message)
        {
            return new TestExecutionResponse
            {
                Success = true,
                Command = command,
                Result = "running",
                Mode = request.mode,
                FilterApplied = request.filter,
                RequestId = request.requestId,
                Message = message + "wr.testrunner batch_test_statusをポーリングしてください。",
                ExecutedAt = DateTime.UtcNow
            };
        }

        /// <summary>期限の時刻。無制限（正の無限大）や日時で表せない長さは、期限なしとして扱う。</summary>
        private static DateTime? ToDeadline(double? timeoutSeconds)
        {
            var now = DateTime.UtcNow;
            return timeoutSeconds.HasValue && timeoutSeconds.Value < (DateTime.MaxValue - now).TotalSeconds
                ? now.AddSeconds(timeoutSeconds.Value)
                : (DateTime?)null;
        }

        /// <summary>秒数を小数第 1 位までに丸める。CLI の --timeout は残り秒数（7 なら 6.999）で届くため。</summary>
        private static string FormatSeconds(double? seconds)
        {
            return Math.Round(seconds ?? 0, 1).ToString("0.#", CultureInfo.InvariantCulture);
        }
    }
}
#endif
