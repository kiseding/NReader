# 個人追更書庫

此服務供一個人自架。手機上的「發現」對話直接使用 App 設定的找書模型。點推薦書卡選「交給個人書庫找書並追更」才將該作品加入這台伺服器。手機沒有安裝書源也可以使用。原有閱讀器、搜尋和匯入功能不依賴此服務。

## 部署

準備 Docker Compose、可從容器連線的 OpenAI 相容模型和已開啟 JSON 格式的 SearXNG。只使用允許自動讀取和儲存的公開內容。請先確認來源授權和服務條款，robots.txt 不能代替授權。

1. 在 `server` 目錄複製 `.env.example` 為 `.env`。用 `openssl rand -hex 32` 產生 `LIBRARY_TOKEN`，只交給自己的裝置。這個權杖可管理和下載整座書庫。
2. 填好 `MODEL_URL`（API 根網址，程式附加 `/chat/completions`）、`MODEL`、`MODEL_KEY`（本地服務可留空）、`SEARXNG_URL`（程式附加 `/search`）。請在搜尋服務啟用 `search.formats` 的 `json`。若服務在另一個容器，請把它們接到同一個 Docker 網路並填該服務的位址。容器裡的 `localhost` 指容器本身。
3. 執行 `docker compose up -d --build`。預設只監聽主機 `127.0.0.1:8787`。用有受信任憑證的 HTTPS 反向代理轉送到這個埠，保留 `Authorization`，避免記錄權杖。建議限制在私人網路，限制容器對內網的存取，只開放必要的模型及搜尋服務。
4. 在手機上開「發現 → 更多 → 個人追更書庫」，輸入 HTTPS 根網址和書庫權杖。中斷連線或 App 程序結束後需重新輸入。書庫提供重新整理、立即檢查、暫停、繼續和下載。伺服器持續追更，手機要再次下載才會更新本地書。漫畫按話匯入，保留編號和原章名。補話時依圖片內容找回原本讀到的那一話。

## 運作和限制

聊天找免費章節時，手機呼叫 `POST /catalog`，欄位同 `POST /books`，另可傳入 `count`（最近 1 至 20 章，預設 3）、`chapter`（指定章號）或 `minimum_latest`（已知最新章號下限）。伺服器搜尋公開 HTTPS 網站並檢查所需章節，遇到試讀、收費、要求登入、缺章或無法讀取就換站。成功時回傳 `free_checked: true`、目錄 `url` 與從新到舊的 `chapters`（每項含 `title` 與 `url`）。跨站集合以 `collection: true` 取代目錄網址。無結果回傳 `null`。從舊版升級請執行 `docker compose up -d --build`。

漫畫每話附 `pages`，每頁含 `page`、`part`、`url`、`sha256`。查詢時會逐頁下載，在容器內解碼、核對格式並去重。查詢只保存清單，不會自動訂閱。訂閱後才會快取圖檔並封裝 CBZ。`POST /images` 使用同一個 Bearer 權杖，傳入 `title`、`author`、`kind: comic`、`query` 及選填的 `chapter`，依話號正序讀取已存清單。每筆含 `host`、`posts`、`checked`（Unix 秒）、`directory` 和 `pages`。圖片網址可能含限時參數，請妥善保管資料卷。需要更新時重查 `/catalog`，`/images` 不會連外。

找書和追更的模型請求只使用文字，不傳圖、不使用 OCR。漫畫也搜尋微博、貼吧、知乎和一般網頁的公開貼文。論壇須從一樓取得樓主帳號 ID，僅保留相同 ID 的正文，按樓層數字正序和樓內發圖順序排列。缺少一樓、作者資料衝突或無法分離正文時跳過。分段貼文須同站、同發布者、分段齊全。程式依網頁結構排除可辨識的引用和留言，無法從圖中判斷內容或補出未標示的缺頁。只支援可讀取的靜態 HTML，登入牆、動態載入、分頁或圖片防外連都可能影響結果。

- 只跑一個實例和一個 Uvicorn worker。每本書預設六小時檢查一次，`INTERVAL_SECONDS` 下限 900 秒。排隊或正在檢查不代表已找到書。伺服器關閉前尚未完成的檢查會在重啟後重新排隊。
- 每組搜尋詞最多五個候選網址，另會複查已驗證的來源。首次解析目錄或規則失效時，模型會看經過清理的頁面片段。正常更新沿用目錄規則，補抓新增項目並重新檢查漫畫末話。目錄持續七天都沒有新章時，伺服器會重新搜尋。貼文來源會在每次檢查時重新搜尋與核對。
- 同一本書以類別、書名和作者識別。換站需要原有章名依序出現且抽查的舊章內容一致。每本限 5,000 章，漫畫每話最多 180 張圖片、整本最多 49,999 張，章節檔案合計上限 1 GB。封裝後的 EPUB 須在手機匯入上限 128 MiB 以內。無法驗證的更新會保留原版本供下載。請在閱讀前核對作品與目錄。
- 資料卷 `library` 包含 SQLite、內容快取和最新兩個版本。備份時先執行 `docker compose stop`，備份整個資料卷後執行 `docker compose start`。`docker compose down` 會保留資料卷，帶 `-v` 會刪除。模型和搜尋服務可能計費，請自行設置額度。

## 本機驗證

使用 Python 3.12，在 `server` 目錄的虛擬環境執行 `python -m pip install -r requirements.txt` 和 `python -m unittest -v`。測試使用模擬站點、臨時資料庫和本地 API，不需要模型金鑰。手動啟動時先設定環境變數，執行 `uvicorn app:create_app --factory --port 8787 --no-access-log`。此方式不自動讀取 `.env`。

API 使用 `Authorization: Bearer <LIBRARY_TOKEN>`。`GET /books` 列出狀態。`POST /books` 接受 JSON 欄位 `title`、`author`、`kind`（`novel` 或 `comic`）和 `query`。`POST /find` 接受 `message`，會把這段文字交給書庫模型解析並直接訂閱一本作品。`POST /books/{id}?pause=true` 暫停，改成 `false` 立即排隊。`GET /books/{id}/file` 取得最近一次發布的 EPUB 或 CBZ。
