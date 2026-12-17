# 個人追更書庫

此服務供一個人自架。手機上的「發現」對話直接使用 App 設定的找書模型。點推薦書卡選「交給個人書庫找書並追更」才將該作品加入這台伺服器。手機沒有安裝書源也可以使用。原有閱讀器、搜尋和匯入功能不依賴此服務。

## 部署

準備 Docker Compose、可從容器連線的 OpenAI 相容模型和已開啟 JSON 格式的 SearXNG。只使用允許自動讀取和儲存的公開內容。請先確認來源授權和服務條款，robots.txt 不能代替授權。

1. 在 `server` 目錄複製 `.env.example` 為 `.env`。用 `openssl rand -hex 32` 產生 `LIBRARY_TOKEN`，只交給自己的裝置。這個權杖可管理和下載整座書庫。
2. 填好 `MODEL_URL`（API 根網址，程式附加 `/chat/completions`）、`MODEL`、`MODEL_KEY`（本地服務可留空）、`SEARXNG_URL`（程式附加 `/search`）。請在搜尋服務啟用 `search.formats` 的 `json`。若服務在另一個容器，請把它們接到同一個 Docker 網路並填該服務的位址。容器裡的 `localhost` 指容器本身。
3. 執行 `docker compose up -d --build`。預設只監聽主機 `127.0.0.1:8787`。用有受信任憑證的 HTTPS 反向代理轉送到這個埠，保留 `Authorization`，避免記錄權杖。建議限制在私人網路，限制容器對內網的存取，只開放必要的模型及搜尋服務。
4. 在手機上開「發現 → 更多 → 個人追更書庫」，輸入 HTTPS 根網址和書庫權杖。中斷連線或 App 程序結束後需重新輸入。書庫提供重新整理、立即檢查、暫停、繼續和下載。伺服器持續追更，手機要再次下載才會更新本地書。漫畫按話匯入，保留編號和原章名。補話時依圖片內容找回原本讀到的那一話。

## 運作和限制

聊天查目錄時，已連線的手機可用 `POST /catalog`，欄位同 `POST /books`。伺服器搜尋相符的公開 HTTPS 目錄，只回傳 `url` 和從新到舊的 `chapters`（每項含 `title` 與 `url`）。找不到時回傳 `null`。不訂閱、不抓正文、不寫入書庫。從舊版升級請執行 `docker compose up -d --build`。

- 只跑一個實例和一個 Uvicorn worker。每本書預設六小時檢查一次，`INTERVAL_SECONDS` 下限 900 秒。排隊或正在檢查不代表已找到書。伺服器關閉前尚未完成的檢查會在重啟後重新排隊。
- 自動搜尋最多五個不同候選網址，優先試用其他作品驗證成功的網站。限靜態 HTML 目錄與章節，沒有 JavaScript 渲染、登入或互動驗證。書名、已知作者和章名要能對上。第一次或規則失效時模型會看經過清理的頁面片段。正常更新沿用該書已驗證的規則，補抓目錄新增的項目。已儲存的同名舊章不逐章重抓。目錄持續七天都沒有新章時，伺服器會再搜尋一次，尋找有更多章節且可驗證的來源，完結作品也會執行這項檢查。
- 同一本書以類別、書名和作者識別。換站需要原有章名依序出現且抽查的舊章內容一致。每本限 5,000 章，漫畫每話最多 180 張圖片、整本最多 49,999 張，章節檔案合計上限 1 GB。封裝後的 EPUB 須在手機匯入上限 128 MiB 以內。無法驗證的更新會保留原版本供下載。請在閱讀前核對作品與目錄。
- 資料卷 `library` 包含 SQLite、內容快取和最新兩個版本。備份時先執行 `docker compose stop`，備份整個資料卷後執行 `docker compose start`。`docker compose down` 會保留資料卷，帶 `-v` 會刪除。模型和搜尋服務可能計費，請自行設置額度。

## 本機驗證

使用 Python 3.12，在 `server` 目錄的虛擬環境執行 `python -m pip install -r requirements.txt` 和 `python -m unittest -v`。測試使用模擬站點、臨時資料庫和本地 API，不需要模型金鑰。手動啟動時先設定環境變數，執行 `uvicorn app:create_app --factory --port 8787 --no-access-log`。此方式不自動讀取 `.env`。

API 使用 `Authorization: Bearer <LIBRARY_TOKEN>`。`GET /books` 列出狀態。`POST /books` 接受 JSON 欄位 `title`、`author`、`kind`（`novel` 或 `comic`）和 `query`。`POST /find` 接受 `message`，會把這段文字交給書庫模型解析並直接訂閱一本作品。`POST /books/{id}?pause=true` 暫停，改成 `false` 立即排隊。`GET /books/{id}/file` 取得最近一次發布的 EPUB 或 CBZ。
