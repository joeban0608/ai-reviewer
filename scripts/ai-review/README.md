# AI code review

透過外部 AI agent 對 git diff 做 code review。這會把選定的 git diff 傳給指定的外部 AI 服務；使用前請確認符合團隊資料與安全政策。

此工具完全自包含在 `scripts/ai-review/`，不依賴 `package.json`、`Makefile` 或主專案 `.gitignore`，可以直接 cherry-pick 到任何分支使用。

## 發 MR 前的評分 gate：`/mr-review` skill

如果目標是「發 MR 前確認品質」，可以直接在 Claude Code 裡執行 `/mr-review`（定義在 `.claude/skills/mr-review/`；Codex CLI 使用者有等效版本在 `.codex/skills/mr-review/`，兩份內容需同步維護）。它會以本工具為底層，並行執行 codex / agy / claude 三家 review、取平均分；平均 < 80 時會列出擬修正項目、**經你確認後**才修正並 commit、再複查，最多 3 輪，最後輸出各家分數與修正紀錄的總結（同步存進報告資料夾）。門檻、輪數、agent、base 都可以在指令後用自然語言覆寫，例如：

> /mr-review 對 staging，門檻 85，只用 codex 和 claude

報告會依 branch（或 commit）分資料夾存放在 `.codereview/<branch-slug>/`。

## 給 AI 的 prompt 快速用法

不想記參數的話，可以直接把需求用自然語言丟給 AI 助手（如 Claude Code），請它幫你組指令執行。範例 prompt：

> 幫我用 scripts/ai-review，將目前 branch 與 master 做 review，使用 codex - gpt-5.5 與 claude - sonnet 兩個 agent

> 幫我用 scripts/ai-review review 這個 commit：59809a13c58be1618d2f52b09f7da5cb6e3fe3a3

> 幫我用 scripts/ai-review，review ff1b83b40 到 a02aeff18 之間的所有變更，agent 用 claude

> 幫我用 scripts/ai-review，把我目前 staged 的變更丟給 claude opus review

> 幫我用 scripts/ai-review，只 review modules/routes.js 在這個 branch 上相對 staging 的變更

> 幫我用 scripts/ai-review，對最近 3 個 commit 各跑一次 review，agent 用 claude，最後幫我整理三份評分的比較

寫 prompt 時的對應關係：

- 「目前 branch 與 master」→ branch 模式（`--base master`）；「A 到 B 之間」→ `--base A --head B`
- 「這個 commit」→ `--commit <sha>`；「staged / 還沒 commit 的變更」→ `--staged` / `--worktree`
- 「用 codex / agy / claude」→ `--agent`；「gpt-5.5 / opus / sonnet」→ `--model`
- 想比較多個 agent 的結果，直接在同一句 prompt 裡列出多個 agent 即可，AI 會分別執行並彙整

## 快速開始（手動執行 script）

```sh
# review 目前 branch 對 master 的所有變更（預設模式）
scripts/ai-review/ai-review.sh --agent claude

# review 單一 commit
scripts/ai-review/ai-review.sh --agent claude --commit 59809a13c58be1618d2f52b09f7da5cb6e3fe3a3

# review 還沒 commit、已經 git add 的變更
scripts/ai-review/ai-review.sh --agent claude --staged
```

## Review 範圍（要 review 哪一段 diff）

一次執行只能選一種模式：

| 模式 | 怎麼指定 | Review 的內容 |
| --- | --- | --- |
| branch（預設） | 不帶範圍參數 | 從 base 到 head 之間**所有 commit 的累積 diff**（`git diff base...head`） |
| 單一 commit | `--commit <sha>` | 只有該 commit 本身的變更（含 commit message） |
| staged | `--staged` | 已 `git add` 進 index、還沒 commit 的變更 |
| worktree | `--worktree` | 工作區已修改、還沒 `git add` 的變更 |

### branch 模式的起訖點：`--base` 與 `--head`

- `--base <ref>`：diff 的**起點**（不含）。不給時自動依序嘗試 `origin/HEAD` → `master` → `main` → `origin/master` → `origin/main`。給了但本地找不到時，會再嘗試 `origin/<ref>`。
- `--head <ref>`：diff 的**終點**（含）。不給時預設是 `HEAD`（目前 checkout 的位置）。只有 branch 模式可以用，和 `--commit` / `--staged` / `--worktree` 併用會報錯。

`<ref>` 可以是 branch 名（`staging`）、commit SHA、tag 等任何 git 認得的 ref。

```sh
# 目前 branch 對 staging 的所有變更
scripts/ai-review/ai-review.sh --agent claude --base staging

# 指定起訖 commit 的 range：review「A 之後到 B 為止」的累積變更
# （起點 A 本身不含在內、終點 B 含在內；中間所有 commit 會合併成一份 diff 一起評）
scripts/ai-review/ai-review.sh --agent claude \
  --base ff1b83b40454a1ae4fb5041143dc4f62ac71fd26 \
  --head a02aeff184e606c4ea8d90100486da5331c87c22
```

注意：branch 模式看到的是**合併後的淨 diff**，AI 給的是整段 range 的一個總評分，看不到個別 commit 的訊息與意圖。想要每個 commit 各自的分數，請對每個 commit 分別跑 `--commit`。

### 限縮檔案範圍：`--paths`

`--paths <path>` 把 review 限縮到特定檔案或目錄，可重複傳多次，四種模式都能搭配使用：

```sh
scripts/ai-review/ai-review.sh --agent claude --base staging --paths modules/routes.js --paths modules/api/
```

不指定時 review 全部變更，但一律排除 bundle、minified、`node_modules` 與 `public/*.js` 等 generated output。

## Agent 與 model

`--agent` 或 `--command` 必填（擇一），用來選擇 review agent：

- `--agent codex`：Codex CLI adapter；輸出第一行會顯示 Codex CLI 實際使用的 model。
- `--agent agy`：Agy CLI adapter；未指定 `--model` 時預設使用 `Gemini 3.5 Flash (Medium)`。
- `--agent claude`：Claude Code CLI adapter；未指定 `--model` 時預設使用 `sonnet`（可用 `--model opus` 等 alias 或完整 model 名覆寫）。Review 以 `--tools ""` 停用所有工具、`--no-session-persistence` 不留 session 紀錄。
- `--command '<指令>'`（或環境變數 `AI_REVIEW_COMMAND`）：不用內建 adapter，改跑你自己指定的任意指令。script 會把組好的完整 review request（prompt + 變更檔案清單 + diff）從 **stdin** 餵給這個指令，並把它印到 stdout 的內容當作 review 結果。所以指令必須是「從 stdin 讀輸入」的用法，例如：

  ```sh
  scripts/ai-review/ai-review.sh --command "my-agent review --stdin" --model my-agent
  ```

  這裡的 `--stdin` **不是 ai-review.sh 的參數**，而是假想的 `my-agent` 工具自己的參數（告訴它從 stdin 讀輸入）；實際要寫什麼取決於你用的工具怎麼從 stdin 收資料。`--model` 在這裡只是標在輸出 header 上的名字，不會影響行為。

```sh
scripts/ai-review/ai-review.sh --agent claude --model opus --staged
scripts/ai-review/ai-review.sh --agent agy --model "Gemini 3.5 Flash (High)" --commit <sha>
```

## 輸出與其他設定

- Review 結果會印到終端機，同時存成 markdown 檔，預設放在 `.codereview/`；建立時會自動在裡面放一個 `.gitignore`（內容為 `*`），所以不需要改主專案的 `.gitignore`。位置可用 `--output-dir` 或 `AI_REVIEW_OUTPUT_DIR` 改。
- Timeout 預設 120 秒（`--agent claude` 預設 600 秒，大 diff 生成時間較長），可用 `--timeout-seconds` 或 `AI_REVIEW_TIMEOUT_SECONDS` 調整，`0` 表示不限時。Agy capacity retry 時可能需要拉長 timeout。
- Diff 超過 800KB 會拒絕送出（避免爆 context），可用 `--paths` 縮小範圍或用 `--max-bytes` 提高上限。
- Codex/Agy/Claude adapter 預設會把 100KB 以內的 request 直接放進 prompt argument，較大的 request 才 fallback 到 stdin。
- Review prompt 可用 `--prompt` 或 `AI_REVIEW_PROMPT` 換，預設是此目錄下的 `ai-review-prompt.md`。

完整選項與環境變數請看 `scripts/ai-review/ai-review.sh --help`。
