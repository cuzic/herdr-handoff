---
name: handoff-loop
description: 開発ゴールに向けて「1 ラウンド作業 → 引継書を書く → /clear → 次のラウンド」を自動で繰り返す（handoff-auto のループ版。herdr-core / hc の Claude Code 向け）。会話を消すので、ユーザーが明示的に呼び出したとき、またはドライバが送った指示がこのスキルを呼ぶよう求めているときだけ使う。
argument-hint: "[ループのゴールや補足（初回のみ）]"
---

# handoff-loop（ラウンドを区切って自動で引き継ぎ続ける）

ユーザーの補足: $ARGUMENTS
（`$ARGUMENTS` がそのまま残っている場合は、呼び出し時に添えられた文を補足とする。なければ無し。）

スクリプト `S` は `${CLAUDE_PLUGIN_ROOT}/scripts/hc-handoff.sh`。この `${CLAUDE_PLUGIN_ROOT}` が実際のパスに置き換わっていない場合は、この SKILL.md があるディレクトリから見て `../../scripts/hc-handoff.sh`。以下では絶対パスにして使う。

止めるかどうかはドライバが /clear の前に機械的に決める（自分で判断しなくてよい）: `~/handoffs/STOP` か `~/handoffs/STOP.<端末>` がある、`round` が `max` を超えた、`waiting_on` が空でない、進捗が 2 ラウンド続けて無い（`progress` の出力、無ければ HEAD が変わらない）、`verify` が通った（ゴール達成）。`wait_until` があれば、/clear の前にそれが通るまで待つ（上限を超えたら止める）。止めたときは端末に `handoff=` ラベルを付け、`HERDR_HANDOFF_NOTIFY` で知らせる。`verify` が失敗したときは、その出力が次のラウンドの指示に添えられる。

## A. 呼ばれたら、まず「区切りとして安全か」を確かめる

次をすべて満たすまで引き継がない。満たしていなければ、満たすところまで作業を終わらせてから、もう一度この手順を始める。

1. 変更はコミット済みで、作業ツリーがきれい（`git status --short` が空）。引継書に `dirty_ok` があれば、そのパスを除いて確かめる（`git status --short -- . ':(exclude)<パス>'`、パスごとに `:(exclude)` を付ける）。push はしない（引継書かメモリで許可されている場合を除く）。
2. テストが通っている（コマンドは引継書・CLAUDE.md の記載どおり）。
3. レビューエージェントの結果が返っていて、指摘に対応済み（返る前に /clear すると通知が失われる）。
4. 動いているバックグラウンドのエージェント・コマンドがない（ユーザーが常駐を頼んだものは除く）。

## B. 引継書を書く

先頭に front matter を置く（最初の 6 項目は必須、残りは任意。欠けていると `start` がエラーになる）。その後の本文は handoff-auto と同じ必須項目に、題材の候補と優先順位、完了・保留にした題材とその理由、前のラウンドの引継書との食い違い、を加える。確認済みの事実と推測は区別する。

```markdown
---
round: 2            # 次のラウンドの番号（初回の呼び出しで書くのは 2）
max: 10             # 最大ラウンド数（初回に決め、毎回そのまま）
goal: ...           # ループのゴール（初回に決め、毎回そのまま）
done_when: ...      # 完了条件（人が読む文）
verify: make test   # 完了条件を確かめるコマンド（exit 0 で完了とみなしループを止める）。無ければ none
waiting_on: none    # ユーザーにしか決められないこと・ログイン待ちなど。あれば書く（ループが止まる）
# 以下は任意（不要なら書かない）
progress: gh pr list --author @me --state all --json number,state,headRefOid  # 進捗の判定（出力が前ラウンドと同じなら進捗なし）。省略時は HEAD
wait_until: gh pr checks --required  # 待てば進む外部作業（CI・他ツールの PR）。exit 0 になるまでドライバが待つ
dirty_ok: .loop/owner-inbox.md       # 他ツールが書き換える追跡ファイル。A-1 の確認から除く（空白区切りで複数）
---
# 引継書: <作業の短い題名>
...
```

- `verify`・`progress`・`wait_until` は作業ディレクトリ（`start` を実行したディレクトリ）で `bash -c` で実行される。成果が別ブランチの PR として出るラインでは、HEAD が変わらないので `progress` を書く。CI など、待てば片付くものは `waiting_on` ではなく `wait_until` に書く。`waiting_on` は人の判断待ちだけにする（オーナーは `hc-handoff.sh resume <端末> "<回答>"` で同じ引継書から再開できる）。完了条件そのものを確かめるコマンドにする（途中の段階で通るテストにしない）。
- 同じ題材が 2 ラウンド続けて失敗したら、その題材を「保留」として記録し、残りの題材に進む。残りが無ければ `waiting_on` に理由を書く。

## C. 次のラウンドへ引き継ぐ

`start` は必ず Claude の起動ディレクトリ（環境情報の Primary working directory）で実行する。シェルで 1 回だけ実行し、front matter の `---`・`# 引継書:` の行・`HANDOFF_EOF` は**行頭から**書く:

```bash
cd <Claude の起動ディレクトリ> || exit 1
"<S の絶対パス>" start auto - <<'HANDOFF_EOF'
---
round: 2
...
---
# 引継書: ...
HANDOFF_EOF
```

出力の 1 行目が引継書のパス、2 行目が `launched` なら成功。`armed (no hc)` なら「`/clear` してから、引継書に従って handoff-loop のラウンドを進めて、と送ってください」とユーザーに伝える。エラーなら原因を直して（front matter の不足など）もう一度実行する。

引継書のパスとラウンド番号を 1 行で伝えて、すぐに応答を終える。その後ツールは呼ばない。
