---
name: mr-review
description: 發 MR 前的 AI code review gate。並行執行 codex / agy / claude 三家 review 取平均分，平均 < 80 時經使用者確認後修正、commit 並複查，最多 3 輪；綜合報告存入 .codereview/<branch>/ 並顯示於終端。可覆寫 base branch、門檻分數、輪數上限與 agent 清單。
---

# MR Review Gate

以 `scripts/ai-review/ai-review.sh` 為底層，對目前 branch 的變更執行多家 AI code review，計算綜合評分（平均分），未達門檻就修正問題並複查，直到通過或達輪數上限，最後輸出固定格式的總結報告。

## 參數（可由使用者輸入覆寫）

從使用者呼叫 skill 的當輪訊息中解讀附加的自然語言指示，未指定時使用預設值。Codex harness 沒有 Claude Code 的 `$ARGUMENTS` 變數；使用者寫在同一則訊息裡的「對 staging」「門檻 85」「只用 agy 和 claude」等內容，就是參數來源。

| 參數 | 預設 | 說明 |
| --- | --- | --- |
| 門檻分數 THRESHOLD | 80 | 平均分 ≥ 門檻即通過 |
| 輪數上限 MAX_ROUNDS | 3 | review → 修正 → 再 review 最多幾輪 |
| Agents | codex, agy, claude | 使用者可指定只用其中幾家 |
| Base | 不傳（script 自動偵測 origin/HEAD → master → main） | 使用者說「對 staging」→ 加 `--base staging` |
| Review 範圍 | branch 模式 | 使用者指定 commit 時改用 `--commit <sha>`；也可用 `--paths` 限縮檔案 |

## Preflight（不通過就停止，不進入 review）

1. `git branch --show-current`：**不可在 master / main 上執行**，否則停止並說明。
2. `git status --porcelain`：working tree 必須乾淨。有未 commit 的變更就停止，請使用者先 commit 或 stash——因為每輪修正會 `git add -A` 自動 commit，髒的 working tree 會把無關變更混進 fix commit。
3. `command -v codex agy claude`：逐一確認 CLI 存在。缺少的 agent 跳過並記下（最終回報要註明），平均分只以實際成功執行的 agent 計算。**全部都缺就停止**。
4. 決定本次的報告資料夾（讓同一條 branch / 同一個 commit 的所有輪次報告集中在一起）：
   - branch 模式：`OUTPUT_DIR=.codereview/<branch-slug>`，branch-slug 是把 branch 名裡的 `/` 換成 `-`（例：`maintain/ai-reviewer-module` → `maintain-ai-reviewer-module`）。
   - `--commit <sha>` 模式：`OUTPUT_DIR=.codereview/commit-<short-sha>`（7 碼）。
   - 之後每次呼叫 script 都帶 `--output-dir "$OUTPUT_DIR"`（script 會自動建立資料夾與內含 `*` 的 `.gitignore`，不會被 commit 進 repo）。

## 每一輪流程（第 N 輪，N 從 1 到 MAX_ROUNDS）

### 1. 並行執行 review

三家 agent 各自獨立執行以下指令，盡可能並行，等全部完成再繼續。在 Codex harness 中可用平行 tool calls 分別啟動指令；若不適合，也可在單一 shell 裡用背景 job 將各 agent 的 stdout/stderr 分別導到暫存檔後 `wait`。環境不支援並行時依序執行也可以。

```sh
scripts/ai-review/ai-review.sh --agent codex  --output-dir "$OUTPUT_DIR" [--base <ref>] [--commit <sha>] [--paths <p>...]
scripts/ai-review/ai-review.sh --agent agy    --output-dir "$OUTPUT_DIR" ...
scripts/ai-review/ai-review.sh --agent claude --output-dir "$OUTPUT_DIR" ...
```

注意：claude adapter 預設 timeout 600 秒，等待時間要抓得夠長，不要提早判定失敗。Codex 的 shell tool 可能會先回傳「仍在執行中」的 session；這不是 timeout，需持續 poll 到 `ai-review.sh` 自己結束或回報 timeout。

### 2. 擷取分數

每次執行的 stdout 會印出報告存檔路徑（在 `$OUTPUT_DIR` 內），**以該路徑讀取報告**，不要用 glob 猜檔名（資料夾裡會累積前幾輪的報告）。

從各報告「## 1) Status」段落擷取 0–100 的分數。分數是自由文字（可能寫成「85/100」「分數：85」「Score: 85」等），自行判讀；同時記下 accept/reject 決定。

某家執行失敗（非零退出、timeout、讀不到分數）→ 重試一次；仍失敗就把該家排除在本輪平均之外，並記下原因供最終回報。

### 3. 計分與分流

平均分 = 本輪成功取得分數的各家分數之算術平均（四捨五入到小數一位）。

- 每一輪完成計分後，先寫一份 checkpoint summary 到 `$OUTPUT_DIR/<timestamp>-round-N-summary.md`，並在對話中同步顯示摘要；但若該輪結果直接導向最終回報（通過、或已達輪數上限），對話中的摘要可略過、由最終回報一併呈現，檔案仍要寫。這份檔案是該輪當下狀態，不取代最終回報；即使後續會修正並進下一輪，也要保留這份紀錄。內容至少包含：
  1. 本輪分數表：各家分數、accept/reject、平均分（缺席/失敗的家標 `—` 並註明原因）。
  2. 本輪結果：通過 / 未通過（門檻值）。
  3. 若未通過：擬修正問題清單（blocker / high / medium，去重後排序）。
  4. 本輪報告檔案清單。

- **平均 ≥ THRESHOLD** → 通過，寫完該輪 checkpoint summary 後，直接進入最終回報。
- **平均 < THRESHOLD 且 N < MAX_ROUNDS** → 進入修正（**需使用者確認才能執行**）：
  1. 彙整所有報告「## 2) Existing Problems」中 severity 為 **blocker / high / medium** 的問題，跨報告去重（同一檔案同一問題只算一項），依嚴重度排序。low 項目視情況順手修，不強制。
  2. 以已寫入並顯示的本輪 checkpoint summary 為準（不必重複輸出分數與清單），**明確提問「是否進行修正與下一輪 review？」並停下來等待使用者回覆**。在 Codex harness 中，若沒有可用的 structured ask-user tool，就直接在對話中提出這個問題；使用者同意才繼續。使用者拒絕就停止，直接進入最終回報並標記「未通過（使用者中止於第 N 輪）」。
  3. 逐項修正。若判斷某項是誤報（reviewer 看不到 repo 全貌造成的誤判，例如它以為某 symbol 不存在但實際存在），**不要為了分數硬改**，記入「不採納項目」並附理由。
  4. 只修 review 指出的問題，不做順手重構。commit 前先 `git diff` 自我檢查改動範圍沒有超出。
  5. **若這輪沒有任何檔案變更**（所有項目都判定為誤報）：不要 commit（空 commit 會失敗），也不要進入下一輪——同一份 diff 重評分數不會變，直接停止並在最終回報標記「未通過（分數低於門檻但無可修正項目）」。
  6. 否則 `git add -A && git commit -m "fix: AI review round N"`，記下 commit sha，進入第 N+1 輪。
- **平均 < THRESHOLD 且 N = MAX_ROUNDS** → 寫完該輪 checkpoint summary 後停止，最終回報標記「未通過」。

## 最終回報（固定格式）

回報要做兩件事，缺一不可：

1. **寫成 markdown 檔存進 `$OUTPUT_DIR/<timestamp>-summary.md`**（timestamp 與 script 產出的報告同格式：`YYYYMMDD-HHMMSS`，取結束當下時間），讓同一資料夾能完整呈現這條 branch / commit 的所有輪次報告、每輪 checkpoint summary、綜合結論。
2. **在終端（對話中）同步顯示完整報告內容**——不能只給檔案路徑要使用者自己開。

依序包含：

1. **分數表**：每輪 × 每家分數 + 每輪平均分（缺席/失敗的家標 `—` 並註明原因）。
2. **結果**：通過 / 未通過（門檻值）、共執行幾輪。
3. **Fix commits**：每輪產生的 commit sha 與訊息（沒有就寫無）。
4. **已修正問題**：severity + 位置 + 一句話說明。
5. **不採納項目**：判定為誤報的項目與理由。
6. **殘留問題**：達輪數上限仍未修正的項目（通過時通常為空）。
7. **報告檔案**：本次所有 agent review 報告與 checkpoint / final summary 在 `$OUTPUT_DIR` 內的路徑清單。

## 其他注意事項

- Diff 超過 800KB 時 script 會拒絕執行：提示使用者用 `--paths` 縮小範圍（或 `--max-bytes` 提高上限），不要自行硬闖。
- `.codereview/` 內容不會進 git（script 自動放 `.gitignore`），`git add -A` 不會把報告 commit 進去。
- 若使用者在通過後想清掉 fix commits 重整歷史（squash），提醒可用 `git rebase`，但不要主動執行。
