import 'package:night_reader/core/exception/user_error.dart';
import 'package:flutter/material.dart';
import 'package:night_reader/shared/widgets/text/ui_text.dart';
import 'package:night_reader/shared/theme/app_tokens.dart';
import 'package:night_reader/shared/theme/app_text_styles.dart';
import 'package:night_reader/core/platform/app_permission_service.dart';
import 'package:night_reader/shared/theme/app_chrome.dart';
import 'package:night_reader/shared/theme/context_ext.dart';
import 'package:night_reader/shared/widgets/glass/glass.dart';
import 'package:night_reader/shared/widgets/lists/grouped_list.dart';

/// 隱私說明：App 在本機與網路上處理哪些資料。從「關於 NReader」進來。
class PrivacyNoticePage extends StatelessWidget {
  const PrivacyNoticePage({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      extendBodyBehindAppBar: true,
      appBar: const GlassNavHeader(title: '隱私說明'),
      body: GroupedListView(
        children: _noticeSections(context, const [
          _NoticeSection(
            title: '本地資料',
            body: '書架、書源、章節、正文快取（含正文裡的插圖）、下載的漫畫圖與有聲書音訊、閱讀進度（有聲書是聽到哪一集第幾秒）、書籤、標註、閱讀設定、替換規則、書架分組（名稱、順序與書的分組歸屬）與 TTS 設定會保存在本機資料庫或本機偏好設定中。',
          ),
          _NoticeSection(
            title: 'Cookie 與 WebView',
            body: '需要登入或驗證的書源可能會保存 Cookie。WebView 書源可能會產生 Cookie、localStorage 與網頁快取，可在「關於 NReader」的「清除網頁資料」清除。',
          ),
          _NoticeSection(
            title: '網路請求',
            body: '搜尋、詳情、目錄、正文與正文裡的插圖、漫畫的圖、有聲書的音訊（播放與下載）、封面與書源驗證會向使用者配置的書源或網址發出請求，請求可能包含 User-Agent、Headers 與 Cookie。選了思源宋體或霞鶩文楷當字型時，會從 GitHub 下載一次字型檔，請求不帶任何個人資料。',
          ),
          _NoticeSection(
            title: 'AI 服務',
            body:
                '「AI 服務」中的模型與搜尋設定分開，存入裝置安全儲存區，不隨 NReader 備份或同步。舊版的 AI 金鑰不再讀取，先前產生的備份和同步副本仍可能含有舊金鑰。搜尋頁的星光會把輸入帶到找書對話，按送出才傳送。舊的「過去的找書」可查看與刪除，舊書源有改前版本時可手動還原。\n\n'
                '打開 API 選單只讀取本機設定。點「检测可用模型」、選定 API 打開模型選單或重新整理時，手機使用該服務的網址和金鑰請求模型清單，不傳送對話。會話只保存所選服務識別碼及模型名稱，不保存服務網址或金鑰。修改模型或搜尋服務的網址或金鑰後，綁定該 API 的會話需要重新選擇。選「跟随默认 API」的會話會跟著預設服務變更。切換後再傳送訊息時，新服務會收到上下文範圍內的歷史對話和已有摘要。',
          ),
          _NoticeSection(
            title: 'AI 書架',
            body:
                '點「加入源」時，手機會優先使用同站同類的現有書源。建立新書源時，手機把公開站名、搜尋欄位與入口名稱、網頁標籤和分組、書名、章名、內容長度、圖片張數與排序線索送給模型。手機向原站搜尋並試讀兩部不同作品，通過後啟用「AI 自動生成」書源。書源規則、驗證用書名和作品與章節網址隨書源備份、同步及匯出。使用或校驗這些書源失敗時可能再次呼叫模型修復，可能另計費。停用書源可停止該書源的自動修復。\n\n'
                '加入源時遇到人機驗證，可選擇在 App 內的瀏覽器開啟網站。網站可能在瀏覽器中使用 Cookie。按勾後手機會重試一次公開存取，不會把瀏覽器的 Cookie 複製到公開請求。返回或取消就結束。\n\n'
                '手機在本機識別「換源」和「檢查更新」指令。對模型編排的公開目錄，續讀直接開啟；主動換源或檢查更新時會把這本書的書名、作者、類別及指定章號交給模型重新編排，可能另計費。查詢可能連到原站、備用站與選定的搜尋服務。換源成功會替換該章的快取。\n\n'
                '有兩個以上候選站點時，手機會按站點分派子代理，最多同時核對四站。需要模型協助時，各站分別將作品資訊與該站的公開頁面結構交給已設定的 AI 服務，可能增加請求次數及費用。多個可用站點的目錄隨對話保存在本機。點選站點切換目錄不會重新搜尋。\n\n'
                '沿用手機的書架分組、書源、目錄和閱讀進度，適用原有備份與同步設定。可以點選普通書架的書；輸入 App 識別的「繼續閱讀」指令時，手機只在 AI 分組選書。網路書向原書源檢查更新，本地書直接開啟。這些指令、書架清單和進度不放入找書模型的對話。其他訊息會按下方對話規則傳給模型。開啟跨站搜尋後由模型選取公開章節，也可查詢已啟用書源。小說、漫畫點「加入書架」才加入書架與 AI 分組，直接閱讀或離開閱讀器不會自動入架。只有外部連結的結果不加入。這個類目不需連接個人追更書庫。\n\n'
                '跨站搜尋初始為關閉。選「默认」時，手機只將搜尋關鍵字或作品資訊（可能含作者、類別與章號）交給你設定的 AI 服務或聚合閘道。服務可能再轉交上游搜尋供應商。自動匹配協議時，同一搜尋詞可能向該服務請求兩次並產生費用。失敗或無結果時，App 不會自行轉交獨立搜尋引擎。選 Bing、SearXNG 或 Tavily 時，支援的官方 DeepSeek 和 OpenAI 端點優先使用 API 自帶搜尋，失敗或無結果才轉交所選引擎；聚合閘道直接使用所選引擎。模型可透過工具查看公開網站的主機名、搜尋與頁面標題、章名、導覽標籤、文字長度、段落數、圖片張數、排序方式與圖注中的候選頁碼，選擇章節、正文和圖片順序。搜尋與多輪模型呼叫可能另計費。續讀公開網頁書時，原目錄無法確認更新也可能觸發搜尋。核對章節時，手機直接請求搜尋來源的公開網頁和圖片，不附模型金鑰或登入 Cookie。請求圖片時會附上章節網站的來源（不含路徑和參數）。目錄、原帖、備用網址、圖片直連（可能含限時參數）和圖片指紋保存在手機。圖片在手機上驗證和去重，不傳給模型，不做 OCR。\n\n'
                '網站過濾器在本機批次排除符合規則的網域及子網域，找書時只回傳去重後的候選網域。預設可編輯，AI 可依本次核對到的付費、試讀或登入限制新增站點。網域、原因、來源和最近移除的網域僅存本機，不隨備份或同步上傳，也不把過濾規則傳給模型或搜尋引擎。從連結匯入時，手機直接請求指定的公開 HTTPS 檔案。透過系統分享匯出的 JSON 包含目前規則的網域、原因和來源，分享前請檢查備註。',
          ),
          _NoticeSection(
            title: '發現對話與個人追更書庫',
            body: '找書模型會得知查詢成敗，不會收到正文、圖片、完整網址或書庫權杖。手機會將作品資料、搜尋詞、章號和數量送到已連線的個人書庫，也可能查詢已有書源。書庫會搜尋公開網站與貼文，可能將網頁文字和標籤片段交給書庫模型。找書與追更只用文字模型介面，不傳圖片或使用 OCR。書庫會逐頁下載漫畫圖片做本機驗證和去重。即使不訂閱，書庫也會在資料卷保存作品、話號、來源網站、原帖、逐頁圖片網址（含可能過期的參數）、指紋和檢查時間。查詢不會自動訂閱。複製整話連結會寫入系統剪貼簿。',
          ),
          _NoticeSection(
            title: '對話紀錄與訂閱',
            body: '在「發現」或「AI 書架」送出訊息或點快捷追問時，這次訊息和目前對話中符合上下文長度設定的近期問答（含書卡）會送到你設定的找書模型。上下文預設 128K，選「不限」時可能傳送整段對話。對話保存在本機，開新對話會保留舊對話，可自行刪除。服務商可能依自己的政策保留請求。從書卡選擇追更時，會將書名、作者、類別和搜尋詞送到你填的 HTTPS 書庫。書庫權杖只在連線期間保留於記憶體，不進備份或同步。伺服器會持續查詢公開網站，將搜尋詞交給搜尋服務，必要時將作品資料與網頁片段（可能含正文）交給伺服器設定的模型。訂閱、網址、規則、章節、檔案和檢查結果保存在自架資料卷。暫停追更、清除對話或從手機移除書籍都不會刪除伺服器資料。下載到手機後按本地書的規則處理。',
          ),
          _NoticeSection(
            title: '備份資料',
            body: '備份檔會包含書架、書架分組（名稱、順序與書的分組歸屬）、書源、閱讀進度、書籤、標註、設定、規則、閱讀統計（含收聽時間）與已快取正文等資料，以及書源的登入資料（登入表單填的帳號密碼、登入標頭與 Cookie）與過去的找書。正文裡的插圖、下載的漫畫圖與有聲書音訊、本地書的原檔不在備份裡；還原後，網路書的插圖與漫畫會照書架自動下載重新抓，有聲書的音訊要自己再下載。備份檔目前不加密，請自行保存於可信位置。',
          ),
          _NoticeSection(
            title: '同步',
            body: '設定了同步空間（Google 雲端硬碟或 WebDAV）時，書架上的書（書名、作者、書源網址、自訂的封面與簡介）、書架分組（名稱、順序與書的分組歸屬，本地書除外）、閱讀進度（讀到第幾章第幾個字，有聲書是聽到哪一集第幾秒）、書籤（留在哪一句與那一句的字）、標註（畫到的字、在哪一章、顏色與備忘）、書源、替換規則、閱讀、外觀、書架與搜尋的設定（含搜尋的屏蔽詞）、閱讀統計（每本書讀了多久）與書源的登入資料（登入表單填的內容、登入後的身分資料與網站的 Cookie）會存到使用者自己的同步空間，不經過其他伺服器。「過去的找書」只隨備份還原，不再同步。刪除手機上的紀錄不會移除舊版已上傳的副本。按「同步本地書」時，書架上本地書（TXT、EPUB）的原檔與本地漫畫的每一話（CBZ），與它的書名、作者、檔案大小、章名也會存到同步空間。Google 雲端硬碟只用 NReader 專屬的隱藏資料夾，讀不到雲端硬碟裡的其他檔案；這台手機只記下登入的 Google 帳號（電子郵件），授權由 Google Play 服務保管。同步空間的種類與帳密只存在這台手機的設定裡，備份不帶、還原也不寫；別人分享的備份還原後不會把同步送到對方的伺服器。同步的資料不加密。',
          ),
          _NoticeSection(
            title: '桌面捷徑',
            body: '在 Android 上，長按 NReader 圖示會出現「繼續：書名」，最近看的那本書的書名會交給手機桌面顯示。「離開時」選了蓋住畫面或解鎖時，只寫「繼續閱讀」，不交出書名。NReader 不會把它送到網路上。',
          ),
          _NoticeSection(
            title: '解鎖',
            body: '「離開時」選了「蓋住並解鎖才能打開」或「蓋住，離開 5 分鐘後要解鎖」時，用手機本身的指紋、臉部辨識（iPhone 是 Face ID）或鎖屏密碼解鎖；辨識由手機系統做，NReader 只知道過了沒有，不存、也不送出任何辨識資料。「離開時」這個設定只存在這台手機，不同步、不進備份。',
          ),
          _NoticeSection(
            title: '崩潰日誌與 App 日誌',
            body: '崩潰日誌只記 NReader 出事的時候：沒接住的錯誤與啟動失敗（錯誤訊息與程式位置，可能包含網址或書源解析資訊），以及 NReader 被系統結束時（例如程式崩潰、沒有回應、使用中記憶體不足），下次開啟照系統記下的原因補寫的一份；每份附上出事前最近的動作與錯誤（例如開始、暫停或結束了哪件工作、正在用哪個書源）。App 日誌是這次與上次開啟 NReader 時最近的動作、錯誤與一般日誌（例如書源印出的訊息、通知欄或耳機按了哪個播放鍵）。兩者裡網址的帳號密碼、token 與 Cookie 的值都會先遮掉；只存在手機上，NReader 不會自動上傳，要使用者自己複製或分享出去才會送出。',
          ),
        ]),
      ),
    );
  }
}

/// 權限：上面是目前的權限狀態（可以直接要求或開系統設定），下面是每一種
/// 權限拿來做什麼。從「關於 NReader」進來。
class PermissionsPage extends StatefulWidget {
  const PermissionsPage({super.key, this.service});

  /// 允許測試用可控制的權限查詢，正式頁面使用系統實作。
  final AppPermissionService? service;

  @override
  State<PermissionsPage> createState() => _PermissionsPageState();
}

class _PermissionsPageState extends State<PermissionsPage>
    with WidgetsBindingObserver {
  late final AppPermissionService _permissionService =
      widget.service ?? AppPermissionService();
  late Future<AppPermissionSnapshot> _permissionSnapshot;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _permissionSnapshot = _permissionService.loadSnapshot();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  /// 從系統設定改完權限回來時重新讀取狀態。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _refreshPermissionSnapshot();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      extendBodyBehindAppBar: true,
      appBar: const GlassNavHeader(title: '權限'),
      body: FutureBuilder<AppPermissionSnapshot>(
        future: _permissionSnapshot,
        builder: (context, snapshot) => GroupedListView(
          // 等狀態查完才揭開：查完前不知道各權限的狀態，留白；重查時
          // FutureBuilder 保留上次資料。
          ready: snapshot.hasData || snapshot.hasError,
          children: [
            _buildPermissionSection(snapshot),
            ..._noticeSections(context, const [
              _NoticeSection(
                title: '檔案',
                body: '匯入本地書、匯入/匯出書源、建立備份與從備份檔還原會透過系統檔案選擇器或分享面板讀取、建立檔案。App 只處理使用者選取或分享的檔案，不要求 Android 所有檔案存取權。',
              ),
              _NoticeSection(
                title: '網路',
                body: '網路權限用於搜尋書籍、載入章節、下載封面、同步 Cookie、多台手機同步、WebView 驗證與書源除錯。',
              ),
              _NoticeSection(
                title: '通知與背景任務',
                body: '朗讀的播放控制，與校驗書源、放到背景的搜尋、自動換源的進度會使用通知權限；拒絕時這些照常進行，只是通知欄看不到。在 Android 上，它們跑的時候會開前景服務，離開 NReader、關螢幕也繼續；iPhone 離開 NReader 後由系統決定，被系統收掉的下次打開顯示已暫停。其他背景任務會受到系統省電與背景執行設定限制。',
              ),
              _NoticeSection(
                title: '相簿',
                body: '更換書籍封面時可能會開啟系統圖片選取器。iOS 會顯示相簿權限提示，Android 以系統圖片選取流程為主，不要求整個相簿或儲存空間存取權。',
              ),
              _NoticeSection(
                title: '指紋與 Face ID',
                body: '「離開時」選了會解鎖的選項時，NReader 叫出手機系統的指紋、臉部辨識或鎖屏密碼畫面。Android 不用另外允許；iPhone 第一次解鎖時系統會問能不能用 Face ID，不允許時改用手機密碼解鎖。',
              ),
              _NoticeSection(
                title: 'WebView',
                body: '部分書源會使用 WebView 載入網頁、執行必要腳本或完成驗證。WebView 可能產生 Cookie、localStorage 與 cache。',
              ),
            ]),
          ],
        ),
      ),
    );
  }

  Widget _buildPermissionSection(
    AsyncSnapshot<AppPermissionSnapshot> snapshot,
  ) {
    if (snapshot.hasError) {
      return GroupedSection(
        header: '權限狀態',
        children: [
          GroupedRow(
            title: '權限狀態載入失敗',
            subtitle: userErrorReason(snapshot.error!),
            maxSubtitleLines: 4,
            value: '重試',
            showChevron: false,
            onTap: _refreshPermissionSnapshot,
          ),
        ],
      );
    }

    final items =
        snapshot.data?.items ?? _permissionService.loadingSnapshot().items;
    return GroupedSection(
      header: '權限狀態',
      children: [
        for (final item in items) _permissionRow(item),
        GroupedRow(
          leading: _actionIcon(Icons.settings_outlined),
          title: '開啟系統設定',
          accent: true,
          showChevron: false,
          onTap: _permissionService.openSystemSettings,
        ),
        GroupedRow(
          leading: _actionIcon(Icons.refresh_rounded),
          title: '重新整理',
          accent: true,
          showChevron: false,
          onTap: _refreshPermissionSnapshot,
        ),
      ],
    );
  }

  /// 卡片裡的動作列：和權限列同大小的強調色線條圖示。
  Widget _actionIcon(IconData icon) => SizedBox(
    width: AppGrouped.iconTile,
    child: Icon(icon, color: context.colorScheme.primary, size: 24),
  );

  Widget _permissionRow(AppPermissionItem item) {
    final color = _permissionColor(item.tone);
    return GroupedRow(
      // 與圖示方塊同寬，分隔線才會對齊文字起點。
      leading: SizedBox(
        width: AppGrouped.iconTile,
        child: Icon(_permissionIcon(item.tone), color: color, size: 24),
      ),
      title: item.title,
      showChevron: item.action != null,
      trailing: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 112),
        child: UiText(
          item.status,
          textAlign: TextAlign.end,
          style: AppTextStyles.uiSm.copyWith(
            height: 1.3,
            color: color,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
      onTap: item.action == null ? null : () => _handlePermissionTap(item),
    );
  }

  Future<void> _handlePermissionTap(AppPermissionItem item) async {
    switch (item.action) {
      case AppPermissionAction.openSettings:
        // 回到 App 時由 didChangeAppLifecycleState 重新讀取。
        await _permissionService.openSystemSettings();
      case AppPermissionAction.request:
        await _permissionService.request(item.target!);
        _refreshPermissionSnapshot();
      case null:
        return;
    }
  }

  void _refreshPermissionSnapshot() {
    if (!mounted) return;
    setState(() {
      _permissionSnapshot = _permissionService.loadSnapshot();
    });
  }

  IconData _permissionIcon(AppPermissionStatusTone tone) {
    switch (tone) {
      case AppPermissionStatusTone.ok:
        return Icons.check_circle_outline;
      case AppPermissionStatusTone.attention:
        return Icons.info_outline;
      case AppPermissionStatusTone.blocked:
        return Icons.block;
      case AppPermissionStatusTone.neutral:
        return Icons.radio_button_unchecked;
    }
  }

  Color _permissionColor(AppPermissionStatusTone tone) {
    final scheme = Theme.of(context).colorScheme;
    switch (tone) {
      case AppPermissionStatusTone.ok:
        return context.success;
      case AppPermissionStatusTone.attention:
        return scheme.primary;
      case AppPermissionStatusTone.blocked:
        return scheme.error;
      case AppPermissionStatusTone.neutral:
        return AppChrome.of(context).sectionText;
    }
  }
}

List<Widget> _noticeSections(
  BuildContext context,
  List<_NoticeSection> sections,
) {
  final onSurface = Theme.of(context).colorScheme.onSurface;
  return [
    for (final section in sections)
      GroupedSection(
        header: section.title,
        children: [
          GroupedContent(
            padding: const EdgeInsets.symmetric(
              horizontal: AppGrouped.rowPadding,
              vertical: AppSpacing.lg,
            ),
            child: UiText(
              section.body,
              style: AppTextStyles.bodyBase.copyWith(
                height: 1.55,
                color: onSurface,
              ),
            ),
          ),
        ],
      ),
  ];
}

class _NoticeSection {
  const _NoticeSection({required this.title, required this.body});

  final String title;
  final String body;
}
