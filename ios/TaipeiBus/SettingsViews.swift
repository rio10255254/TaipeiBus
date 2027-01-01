import SwiftUI
import TransitCore

// Information and settings.

struct AppInformationView: View {
    @Environment(\.liveSettings) private var live
    @ObservedObject var model: TransitAppModel
    @ObservedObject private var diagnostics = JourneyDiagnostics.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            // Short and grouped like iOS Settings: what people change is on top; sources, licences
            // and every privacy explanation sit one level deeper.
            List {
                Section { brandHeader }
                Section {
                    NavigationLink { ProSettingsView(model:model) } label: {
                        SettingsLabel(title: AppText.text("一路 Pro"), symbol: "star.fill", color: Brand.accent)
                    }.accessibilityIdentifier("settings-pro")
                }
                // Only problems surface here; the full data notes live under 資料來源.
                if model.snapshot.vehicleError != nil || model.snapshot.estimates.error != nil || model.metadataNotice != nil {
                    Section {
                        if let error = model.snapshot.vehicleError {
                            Label { Text(live.text(error)) } icon: { Image(systemName: "wifi.exclamationmark").foregroundStyle(.red) }
                        }
                        if let error = model.snapshot.estimates.error {
                            Label { Text(live.text(error)) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow) }
                        }
                        if let notice = model.metadataNotice {
                            Label { Text(live.text(notice)) } icon: { Image(systemName: "info.circle.fill").foregroundStyle(.blue) }
                        }
                    }
                }
                Section {
                    Toggle(isOn: Binding(get: { model.language == .english }, set: { model.setLanguage($0 ? .english : .traditionalChinese) })) {
                        SettingsLabel(title: "English", symbol: "globe", color: .blue)
                    }.accentSwitch().accessibilityIdentifier("app-language-toggle")
                    if AssistantServer.configured {
                        NavigationLink { AssistantSettingsView() } label: {
                            SettingsLabel(title: AppText.text("語音與 AI"), symbol: "waveform", color: .purple)
                        }.accessibilityIdentifier("settings-assistant")
                    }
                    NavigationLink { MapSettingsView(model: model) } label: {
                        SettingsLabel(title: AppText.text("地圖"), symbol: "map.fill", color: .green)
                    }.accessibilityIdentifier("settings-map")
                    NavigationLink { FareSettingsView(model: model) } label: {
                        SettingsLabel(title: AppText.text("車資"), symbol: "ticket.fill", color: .orange)
                    }.accessibilityIdentifier("settings-fares")
                    NavigationLink {
                        List { CommuteHabitSettings(habits: model.commuteHabits) }
                            .navigationTitle(AppText.text("通勤提示")).navigationBarTitleDisplayMode(.inline)
                    } label: {
                        SettingsLabel(title: AppText.text("通勤提示"), symbol: "clock.arrow.2.circlepath", color: .teal)
                    }.accessibilityIdentifier("settings-commute")
                }
                Section {
                    NavigationLink { OfficialNoticesView() } label: {
                        SettingsLabel(title: AppText.text("交通公告"), symbol: "megaphone.fill", color: .red)
                    }.accessibilityIdentifier("official-service-notices")
                }
                Section {
                    NavigationLink { DataSourcesView(model: model) } label: {
                        SettingsLabel(title: AppText.text("資料來源"), symbol: "server.rack", color: .gray)
                    }.accessibilityIdentifier("settings-sources")
                    NavigationLink { PrivacyExplanationView() } label: {
                        SettingsLabel(title: AppText.text("隱私"), symbol: "hand.raised.fill", color: .blue)
                    }.accessibilityIdentifier("settings-privacy")
                    Link(destination: URL(string: "https://rio10255254.github.io/TaipeiBus/privacy.html")!) {
                        SettingsLabel(title: AppText.text("完整隱私政策"), symbol: "doc.text.fill", color: .gray, leaves: true)
                    }.accessibilityIdentifier("app-privacy-policy")
                    Link(destination: URL(string: "https://rio10255254.github.io/TaipeiBus/support.html")!) {
                        SettingsLabel(title: AppText.text("支援與聯絡"), symbol: "questionmark", color: .indigo, leaves: true)
                    }.accessibilityIdentifier("app-support")
                    ShareLink(item:diagnostics.report) {
                        SettingsLabel(title: AppText.text("分享路線規劃紀錄"), symbol: "square.and.arrow.up", color: .cyan)
                    }.accessibilityIdentifier("share-journey-diagnostics")
                } header: { Text(AppText.text("關於")) }
            }
            .smoothChanges(model.language)
            .navigationTitle(AppText.text("資訊與設定")).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button { dismiss() } label: { BarGlyph(symbol: "xmark") }.accessibilityLabel(live.text("完成")) } }
        }
    }

    /// The app's own card at the top, as an app's page opens in iOS Settings.
    private var brandHeader: some View {
        HStack(spacing: 14) {
            Image("BrandMark").resizable().scaledToFit().frame(width: 60, height: 60)
                .clipShape(RoundedRectangle(cornerRadius: 13.5, style: .continuous))
                .overlay { RoundedRectangle(cornerRadius: 13.5, style: .continuous).strokeBorder(Color.primary.opacity(0.08)) }
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(AppText.text("一路")).font(.title2.bold())
                    if model.language != .english { Text("OneRoad").font(.subheadline.weight(.semibold)).foregroundStyle(MapChrome.secondaryText) }
                }
                Text(AppText.text("公車、捷運、火車、YouBike 與計程車，一路接到底。")).font(.footnote).foregroundStyle(.secondary)
                if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                    Text(AppText.text("版本 %@", version)).font(.caption).foregroundStyle(.tertiary).monospacedDigit()
                }
            }
            Spacer(minLength: 0)
        }.padding(.vertical, 6).accessibilityElement(children: .combine).accessibilityIdentifier("settings-brand")
    }
}

/// 語音與 AI: online AI and how the conversation listens, answers and sounds, then how it looks.
private struct AssistantSettingsView: View {
    var body: some View {
        List {
            if VoiceConversation.available { VoiceChatSettings() }
            VoiceStyleSettings()
        }
        .navigationTitle(AppText.text("語音與 AI")).navigationBarTitleDisplayMode(.inline)
    }
}

/// 地圖: the switches; credits are under 資料來源.
private struct MapSettingsView: View {
    @Environment(\.liveSettings) private var live
    @ObservedObject var model: TransitAppModel
    var body: some View {
        List {
            Section {
                Toggle(isOn: $model.highlightVehicle) {
                    SettingsLabel(title: AppText.text("選車時淡化建築"), symbol: "building.2.fill", color: .gray)
                }.accentSwitch()
                if live.display.bikeStations {
                    Toggle(isOn: $model.bikeStationsOn) {
                        SettingsLabel(title: AppText.text("顯示 YouBike 站點"), symbol: "bicycle", color: .mint)
                    }.accentSwitch().accessibilityIdentifier("bike-stations-toggle")
                }
            } footer: {
                if live.display.bikeStations { Text(live.text("放大到街道尺度時顯示 YouBike 2.0 站點，點站點可看可借車輛與可還空位。")).sectionNote() }
            }
            Section {
                Toggle(isOn: $model.nightNavigation) {
                    SettingsLabel(title: AppText.text("夜間導航使用深色"), symbol: "moon.fill", color: .indigo)
                }.accentSwitch().accessibilityIdentifier("night-navigation-toggle")
            } footer: {
                Text(live.text("日落後到日出前導航時，畫面與地圖自動改為深色，減少夜間刺眼。")).sectionNote()
            }
        }
        .navigationTitle(AppText.text("地圖")).navigationBarTitleDisplayMode(.inline)
    }
}

/// 車資: the ticket type and TPASS pass each route option's fare is worked out for.
private struct FareSettingsView: View {
    @ObservedObject var model: TransitAppModel
    var body: some View {
        List {
            Section {
                Picker(AppText.text("票種"), selection: $model.fareClass) {
                    ForEach(FareClass.allCases) { choice in Text(choice.title).tag(choice) }
                }.accessibilityIdentifier("fare-class-picker")
            } footer: {
                Text(AppText.text("路線方案依悠遊卡票種計算車資與捷運公車轉乘優惠。捷運沒有學生票，學生搭捷運付全票；捷運孩童票限臺北市、新北市兒童。")).sectionNote()
            }
            Section {
                Toggle(AppText.text("使用 TPASS 月票"), isOn: $model.tpassOn).accentSwitch().accessibilityIdentifier("tpass-toggle")
            } footer: {
                Text(AppText.text("基北北桃 TPASS 涵蓋臺北捷運、新北捷運與輕軌、機場捷運，以及四市的市區公車，這些路段不另計車資。貓空纜車需另外付費。")).sectionNote()
            }
        }
        .navigationTitle(AppText.text("車資")).navigationBarTitleDisplayMode(.inline)
    }
}

/// Where the data comes from, with links and licences.
private struct DataSourcesView: View {
    @Environment(\.liveSettings) private var live
    @ObservedObject var model: TransitAppModel
    var body: some View {
        List {
            Section {
                Text(AppText.text("%@ 條路線 · %@ 個走法", model.metadata.routeCatalog.groups.count, model.metadata.routes.count))
                Text(live.text("臺北市公共運輸處公開資料，含臺北市與新北市公車，每 5 秒檢查定位。個別公車回報時間以車輛資訊為準。"))
                Text(live.text("官方到站預估沒有車牌資訊；請以站牌的路線預估為準。"))
                Text(live.text("回到 App 時立即更新；背景暫停畫面與輪詢。官方車輛資料會持續產生。"))
                Link(AppText.text("公開資料說明"), destination: URL(string: "https://pto.gov.taipei/News_Content.aspx?n=A1DF07A86105B6BB&s=55E8ADD164E4F579&sms=2479B630A6BD8079")!)
                Text(AppText.text("站間車程與車資來自交通部運輸資料流通服務平臺（TDX）；車資依設定的悠遊卡票種計算，已扣捷運與公車 1 小時內轉乘優惠（全票 8 元、學生票 6 元、孩童敬老愛心票 4 元），開啟 TPASS 月票時不計其涵蓋的路段，來源不足時仍標示估計。"))
                Link("TDX", destination: URL(string: "https://tdx.transportdata.tw/")!)
            } header: { SectionHeader(title: AppText.text("公車"), symbol: "bus.fill", color: .blue) }
            Section {
                Text(AppText.text("捷運路線、出口與車程採用官方資料。即時列車資料未啟用時，候車標示為班距估計。"))
                Link(AppText.text("捷運資料說明"),destination:URL(string:"https://www.metro.taipei/cp.aspx?n=BDEB860F2BE3E249")!)
                Text(AppText.text("機場捷運的列車位置與車廂擁擠程度來自桃園捷運公司開放資料，約每分鐘更新，依政府資料開放授權條款使用；連不上時改用公告時刻。"))
                Link(AppText.text("桃園捷運列車即時資訊"), destination: URL(string: "https://data.gov.tw/dataset/179391")!)
            } header: { SectionHeader(title: AppText.text("捷運"), symbol: "tram.fill", color: .red) }
            Section {
                Text(AppText.text("高鐵時刻與票價來自交通部 TDX，台鐵時刻與票價來自臺灣鐵路公司開放資料，每天更新未來四週。顯示的是時刻表時間，台鐵誤點在查得到時另外標示；搭乘前請以車站公告為準。"))
                Text(AppText.text("機場捷運、淡海與安坑輕軌、貓空纜車、高雄捷運、高雄輕軌與臺中捷運的路線、班次與票價來自交通部 TDX；旗津渡輪依高雄市輪船公司公告的航班與票價。"))
                Text(AppText.text("在雙北以外等公車，或搭乘、查看台鐵時，App 會經由自己的伺服器向交通部 TDX 查詢即時到站與誤點。只傳送縣市與站牌名稱，不含位置或身分；查不到時改用時刻表。"))
                Text(AppText.text("雙北以外各縣市公車與公路客運的路線、站牌與班次來自交通部 TDX，內建於 App，沒有車輛位置；沒公布回程時刻的路線以去程班距推估。高雄市公車只公布單日班次，以其間隔估計；沒有公布班次的路線不列入。"))
                Text(AppText.text("雙北以外的公車與客運車資來自 TDX 公布的官方票價；只公布部分站間票價的路線，以確定的最低金額標示「起」。臺中市沒有公布各站票價，以上車時電子票證先扣的全票 15 元標示「起」，市民卡 10 公里免費等優惠未計入。"))
                Link(AppText.text("台鐵開放資料"), destination: URL(string: "https://ods.railway.gov.tw/tra-ods-web/ods")!)
            } header: { SectionHeader(title: AppText.text("火車與其他城市運輸"), symbol: "train.side.front.car", color: .orange) }
            Section {
                Text(AppText.text("YouBike 站點內建於 App，含臺北市、新北市、桃園市、臺中市與高雄市。App 使用期間會預先載入雙北公開的車輛與空位資料，供自行車路線比較，並保留近期報告供再次開啟使用；其他城市在地圖或行程到那裡時才載入。臺北市資料約每分鐘更新，新北市約每 5 分鐘；實際借還以現場為準。"))
                Text(AppText.text("路線規劃會在借車站有車、還車站有空位時才提出 YouBike 方案；沒有即時車位資料就不提出。"))
                Link(AppText.text("YouBike 資料說明"), destination: URL(string: "https://data.taipei/dataset/detail?id=c6bc8aed-557d-41d5-bfb1-8da24f78f2fb")!)
                Link(AppText.text("新北市 YouBike 資料說明"), destination: URL(string: "https://data.ntpc.gov.tw/datasets/010e5b15-3823-4b20-b401-b1cf000550c5")!)
            } header: { SectionHeader(title: "YouBike", symbol: "bicycle", color: .mint) }
            Section {
                Text(AppText.text("計程車車資依各縣市公告的跳表費率估算（2027 年 1 月查核），查不到費率的縣市只顯示時間；縣市範圍來自內政部國土測繪中心。"))
                Link(AppText.text("政府資料開放授權條款"), destination: URL(string: "https://data.gov.tw/license")!)
            } header: { SectionHeader(title: AppText.text("計程車"), symbol: "car.fill", color: .yellow) }
            Section {
                Text(live.text("原生 MapLibre / Metal 地圖，使用 OpenFreeMap 底圖；地形陰影以 AWS Terrain Tiles 預先製作並內建於 App。道路匹配受 GPS 與軌跡精度影響。"))
                Link("OpenFreeMap", destination: URL(string: "https://openfreemap.org")!)
                Link("© OpenStreetMap contributors", destination: URL(string: "https://www.openstreetmap.org/copyright")!)
                Text(AppText.text("地圖先顯示較知名的景點與餐飲，知名程度參考交通部觀光署觀光資訊資料庫（景點、餐飲、旅宿，依政府資料開放授權條款第 1 版使用），以及維基數據與維基百科的閱讀次數（QRank）。語音辨識也用觀光署的地名校正。"))
                Link(AppText.text("政府資料開放授權條款"), destination: URL(string: "https://data.gov.tw/license")!)
                NavigationLink(AppText.text("開源授權")) { LicenseView() }
            } header: { SectionHeader(title: AppText.text("地圖"), symbol: "map.fill", color: .green) }
        }
        .navigationTitle(AppText.text("資料來源")).navigationBarTitleDisplayMode(.inline)
    }
}

private struct PrivacyExplanationView: View {
    @Environment(\.liveSettings) private var live
    var body: some View {
        List {
            Section {
                Text(AppText.text("開啟交通公告時會下載公運處公開新聞稿，不傳送位置或行程；重點摘錄在手機上進行，並保留全文與原文連結。"))
                Text(AppText.text("同意使用線上 AI 理解後，行程那一句話和日期會經由本 App 的伺服器傳給 Anthropic 的 Claude 讀懂，Claude 暫時無法使用時改用 Groq 上的開源模型；伺服器不保存句子，只用每支手機的匿名代號記錄每天次數，兩家服務的金鑰都只存在伺服器、不在 App 裡。未同意或沒有網路時，只在手機上理解。確認後的地點關鍵字與路線起終點仍由 Apple 地圖處理。"))
                Text(AppText.text("按麥克風或對 Siri 說出行程時，聲音只用來轉成文字（支援時在手機上辨識），不儲存錄音。最近說過的句子只存在這支手機，可長按移除。"))
                Text(AppText.text("掃描車牌才會請求相機權限；影像在手機辨識，不儲存或上傳。拒絕權限仍可手動選車。"))
                Text(AppText.text("通勤提示預設關閉。開啟後只在手機保存已儲存行程的識別碼與開始時間，最多 42 天；可在設定清除，關閉也會清除。"))
                Text(AppText.text("出發提醒只記在這支手機，時間過了就刪除。"))
            } header: { SectionHeader(title: AppText.text("智慧輔助與相機"), symbol: "sparkles", color: .purple) }
            Section {
                Text(live.text("定位只在使用期間尋找附近站牌，可直接手動搜尋；位置不會傳到公車資料來源。"))
                Button(live.text("開啟系統設定")) {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
                Text(AppText.text("定位為選用，只在使用 App 時尋找附近站牌、規劃行程與定位地圖。也能拒絕定位，手動選擇出發地、站牌或路線。App 不會將定位座標加入公車資料查詢。"))
                Text(AppText.text("地點搜尋與步行路線由 Apple 地圖提供；搜尋文字及路線起終點由 Apple 處理。"))
                Text(AppText.text("點選 Uber 時，上車地點與目的地會交給 Uber；不點選就不會傳送。"))
                Text(AppText.text("查上車與下車的門牌時，兩端的座標由 Apple 處理；App 不會把行程傳給 55688。"))
                Text(AppText.text("地圖供應者會收到目前畫面需要的圖磚請求及網路連線資訊，因此可能得知你正在查看的大致區域。"))
            } header: { SectionHeader(title: AppText.text("你的位置"), symbol: "location.fill", color: .blue) }
            Section {
                Text(AppText.text("搜尋別名、文字、外觀、既有搭車設定與共用車程資料會從 GitHub 下載。這個請求不包含定位或搜尋文字；GitHub 會收到一般網路連線資訊。"))
            } header: { SectionHeader(title: AppText.text("內容更新"), symbol: "arrow.down.circle.fill", color: .teal) }
            Section {
                Text(AppText.text("收藏站牌、最近目的地、最近查看與地圖偏好保存在此裝置。App 沒有帳號、廣告或跨 App 追蹤，也未加入分析 SDK。"))
                Text(AppText.text("常用行程與個人路線偏好也保存在手機。Pro 購買由 Apple 處理；App 只確認訂閱權限，不讀取付款卡片資料。"))
            } header: { SectionHeader(title: AppText.text("保存在手機"), symbol: "iphone", color: .gray) }
            Section {
                Text(AppText.text("公車資料來自臺北市公開資料服務；底圖由 OpenFreeMap 提供。服務商可能依自己的政策處理連線紀錄。"))
                Text(AppText.text("App 使用期間會預先取得臺北市全市即時車位，供自行車路線比較，並在手機保留近期報告。這個請求不包含你的位置、目的地或選取的站點。"))
                Link(AppText.text("OpenFreeMap 隱私政策"), destination: URL(string: "https://openfreemap.org/privacy/")!)
            } header: { SectionHeader(title: AppText.text("網路服務"), symbol: "network", color: .indigo) }
            Section {
                Text(AppText.text("透過 TestFlight 主動回報時，Apple 與開發者可能收到你提交的內容、截圖及診斷資訊。分享前請留意截圖是否包含你的位置。"))
            } header: { SectionHeader(title: AppText.text("測試回饋"), symbol: "ladybug.fill", color: .pink) }
            Section {
                Text(AppText.text("可在 iPhone 系統設定關閉定位。刪除 App 可移除其本機收藏與偏好。"))
                Link(AppText.text("完整隱私政策"), destination: URL(string: "https://rio10255254.github.io/TaipeiBus/privacy.html")!)
                Link(AppText.text("支援與聯絡"), destination: URL(string: "https://rio10255254.github.io/TaipeiBus/support.html")!)
            } header: { SectionHeader(title: AppText.text("管理權限"), symbol: "gearshape.fill", color: .gray) }
        }
        .navigationTitle(AppText.text("隱私權說明")).navigationBarTitleDisplayMode(.inline)
    }
}

private struct LicenseView: View {
    @Environment(\.liveSettings) private var live
    private var licenses: String {
        guard let url = Bundle.main.url(forResource: "Licenses", withExtension: "txt") else { return "授權文件未載入" }
        return (try? String(contentsOf: url, encoding: .utf8)) ?? "授權文件未載入"
    }
    var body: some View {
        ScrollView { Text(licenses).liveFont(.caption).textSelection(.enabled).padding() }
            .navigationTitle(AppText.text("開源授權")).navigationBarTitleDisplayMode(.inline)
    }
}

/// How the voice assistant looks: a glow around the edge over the map, or a full screen.
private struct VoiceStyleSettings: View {
    @AppStorage(VoiceStyle.key) private var style = VoiceStyle.glow.rawValue
    var body: some View {
        Section {
            VoiceStylePicker(selection: $style)
                .listRowInsets(EdgeInsets(top: 8, leading: Metrics.margin, bottom: 12, trailing: Metrics.margin))
                .accessibilityIdentifier("voice-style-picker")
        } header: {
            SectionHeader(title: AppText.text("語音助理樣式"), symbol: "sparkles", color: .purple)
        }
    }
}
