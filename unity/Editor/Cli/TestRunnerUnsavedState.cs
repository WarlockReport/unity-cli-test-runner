#if TESTRUNNER_CLI_AVAILABLE
using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Reflection;
using Newtonsoft.Json.Linq;
using Unity.Pipeline.Commands;
using UnityEditor.SceneManagement;
using UnityEngine.SceneManagement;

namespace TestRunnerCli
{
    /// <summary>テストの実行で失われるか、実行を止めてしまう未保存の作業を調べる。保存も破棄もしない。
    /// Test Framework は実行のたびに、未保存のシーンがあれば保存確認のダイアログを出して Editor を止め、
    /// Prefab Mode を閉じて実行後に prefab のファイルを元の内容に戻す。</summary>
    public static class TestRunnerUnsavedState
    {
        /// <summary>PrefabStage.hasUnsavedChanges は internal。scene.isDirty は Prefab Mode を開いただけでも立つことがある。</summary>
        private static readonly PropertyInfo _hasUnsavedChanges = typeof(PrefabStage).GetProperty(
            "hasUnsavedChanges", BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic);

        [CliCommand("wr.testrunner", "unsaved_state", "未保存の変更があるシーンと、開いているPrefab Modeを返す。保存も破棄もしない", MainThreadRequired = true, Tags = new[] { "tests" })]
        public static JObject UnsavedState()
        {
            var stage = PrefabStageUtility.GetCurrentPrefabStage();
            return new JObject
            {
                ["scenes"] = new JArray(CollectDirtyScenes().Select(scene => new JObject
                {
                    ["path"] = scene.path,
                    ["name"] = scene.name
                })),
                // 開いていないことを「項目が無い」と区別できるよう、null でもキーを出す
                ["prefabStage"] = stage == null
                    ? JValue.CreateNull()
                    : new JObject { ["path"] = stage.assetPath, ["dirty"] = HasUnsavedChanges(stage) }
            };
        }

        /// <summary>テストを始められない理由。問題が無ければ null。</summary>
        internal static string DescribeProblem()
        {
            var problems = new List<string>();

            var dirtyScenes = CollectDirtyScenes();
            if (dirtyScenes.Count > 0)
            {
                problems.Add($"未保存の変更があるシーン（{string.Join(", ", dirtyScenes.Select(DescribeScene))}）");
            }

            var stage = PrefabStageUtility.GetCurrentPrefabStage();
            if (stage != null)
            {
                problems.Add($"開いているPrefab Mode（{stage.assetPath}{(HasUnsavedChanges(stage) ? "、未保存の変更あり" : string.Empty)}）");
            }

            return problems.Count == 0
                ? null
                : $"{string.Join("と、", problems)}があるため、テストを実行していません。" +
                  "このまま実行すると、保存確認のダイアログでEditorが止まるか、Prefab Modeが閉じてprefabが元の内容に戻ります。" +
                  "保存するか破棄するかを決めて、Prefab Modeを閉じてから実行し直してください。";
        }

        private static List<Scene> CollectDirtyScenes()
        {
            var runActive = TestFrameworkRunState.Refresh();
            var scenes = new List<Scene>();
            for (var i = 0; i < SceneManager.sceneCount; i++)
            {
                var scene = SceneManager.GetSceneAt(i);
                if (scene.isDirty && !(runActive && IsTestFrameworkScene(scene)))
                {
                    scenes.Add(scene);
                }
            }

            return scenes;
        }

        /// <summary>Test Framework が実行のために開く一時シーンかどうか（PlayMode は InitTestScene…、EditMode は無題）。
        /// 実行中にこれをユーザーの未保存の作業と数えると、前の実行が残っているだけなのに保存を求めてしまう。
        /// 無題のシーンはユーザーのものと見分けられないが、実行が残っている間は次の実行を始めないので失われない。</summary>
        private static bool IsTestFrameworkScene(Scene scene)
        {
            return string.IsNullOrEmpty(scene.path)
                || Path.GetFileName(scene.path).StartsWith("InitTestScene", StringComparison.Ordinal);
        }

        private static bool HasUnsavedChanges(PrefabStage stage)
        {
            return _hasUnsavedChanges != null ? (bool)_hasUnsavedChanges.GetValue(stage) : stage.scene.isDirty;
        }

        private static string DescribeScene(Scene scene)
        {
            return string.IsNullOrEmpty(scene.path) ? "無題のシーン" : scene.path;
        }
    }
}
#endif
