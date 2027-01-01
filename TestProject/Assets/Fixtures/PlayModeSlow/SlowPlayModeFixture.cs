using System.Collections;
using NUnit.Framework;
using UnityEngine;
using UnityEngine.TestTools;

namespace SlowFixtures
{
    // e2e/run-all.sh の固定台: 呼び出し元の待ち時間より長くかかる PlayMode テスト（成功 1）。
    // 「まだ実行中」で戻る・実行中の次の起動を断る・続きを待つ、の照合に使う。
    // 他の段階の件数とカテゴリの期待値を変えないよう、別のアセンブリに置き、カテゴリは付けない
    public class SlowPlayModeFixture
    {
        [UnityTest]
        public IEnumerator Pass_AfterFortySeconds()
        {
            // timeScale の影響を受けない実時間で待つ
            yield return new WaitForSecondsRealtime(40);
            Assert.Pass();
        }
    }
}
