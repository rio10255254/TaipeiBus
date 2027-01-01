# 一路 OneRoad · iPhone

以地圖為主的台灣大眾運輸 App：公車、捷運、火車、YouBike、計程車與走路，接成一趟路。SwiftUI 介面，地圖是 MapLibre Native，公車與列車用 Metal 畫進 3D 場景。繁體中文與英文，iOS 17 以上，免帳號。

**整個 App 怎麼搭起來、為什麼這樣分，寫在 [ARCHITECTURE.md](ARCHITECTURE.md)。**

## 做得到什麼

| | |
| --- | --- |
| 選路線 | 輸入目的地或說一句話，比較時間、走路、轉車與車資；現在出發、指定出發、指定抵達 |
| 導航 | 從走路、等車、搭車到下車，每一步只有一件事要做；動態島與鎖定畫面同步 |
| 等車 | 開過來的車畫在同一條線上；同一站有別路也到得了，會列出來 |
| 地圖 | 全台 3D，公車依實際位置、列車依官方訊號或時刻表移動；可以跟車 |
| 叫車 | 帶著起點與目的地進 Uber，或一頁寫好要跟 55688 說的內容 |
| 語音 | 問路、比較、上下車都能用說的 |

## 涵蓋範圍

| | 路線規劃 | 即時 |
| --- | --- | --- |
| 雙北公車 | ✓ | 每輛車的位置與到站時間 |
| 桃園、基隆與本島其他縣市公車、公路客運 | ✓ 依公告時刻 | 到站時間，共用免費額度，用完改回時刻表 |
| 高雄公車 | ✓ 只公布單日班次，寫「每幾分一班」 | 同上 |
| 台北、新北、桃園、台中、高雄捷運與輕軌、貓空纜車 | ✓ | 北捷、機捷 |
| 台鐵、高鐵 | ✓ 未來四週時刻 | 台鐵誤點 |
| 旗津渡輪 | ✓ | |
| YouBike | 雙北、桃園、台中、高雄 | 可借與可還 |
| 計程車 | 車程，19 縣市的跳表估價 | |

離島還沒有。缺的資料與原因寫在 [REGION_DESIGN.md](REGION_DESIGN.md) 與 [RAIL_DESIGN.md](RAIL_DESIGN.md)。

## 即時資料的意義

以下說的是雙北公車。App 在前景每 15 秒查詢公車與到站資料；這不代表每輛公車的 GPS 都每 15 秒更新。定位超過 2 分鐘會顯示延遲、停止動畫。取得失敗保留最後資料的原始時間；到站預估過期或取得失敗時不顯示舊預估。背景暫停查詢和繪圖，返回 App 立即更新。公車來源由臺北市持續更新，不依賴觀看者開啟 App。

官方 `EstimateTime` 只提供路線／站牌預估，**沒有車牌綁定**。站牌的同方向車輛依路線、近期 GPS 及支線停靠站資料篩選。能確認行程進度時，按沿線距離排序並排除已通過車輛；否則標示 GPS 直線距離。訊號不確定的車輛不納入。車牌與路線 ETA 分開呈現，不能把最近車牌直接視為下一班。

GPS 在官方路線軌跡 40 公尺內時匹配軌跡；候選路段同時檢查前一個定位、可行移動距離、朝向與支線站序，減少平行道路、交叉路段與折返誤配。站牌投影使用順序動態規劃，預先快取可確認的去返行程。停車時 9 公尺內的抖動保留站定位置，但更新真正回報時間。超出合理位移的定位先等待第二筆連續回報確認；重新取得位置時直接恢復，不讓公車穿越未知街區。較舊的個別車輛回報不會倒退車輛資訊。

短暫缺少某車時，最多保留至最後定位的 90 秒並顯示訊號暫缺，維持原始時間；明確結束營運的車立即移除。相鄰回報屬於同車、同路線、同方向且間距合理，才沿路線轉彎平滑移動；無匹配時顯示原始 GPS，不推算尚未收到的未來位置。不提供車道級或高架高度定位。前方站牌與沿線距離是 GPS／路線推估，不是該車專屬到站預測。

## 原生地圖與效能

`ios/TaipeiBus/NativeBusLayer.swift` 是 MapLibre Native 的 Metal custom style layer。約 2.55 × 11.8 × 3.5 公尺的公車網格共用地圖相機與 3D depth buffer，遵循地圖透視與建築遮擋。凸顯模式讓選中的車輛略過遮擋，保持原本世界座標。車輛以 instancing 繪製，每幀最多 240 輛可見車；使用三組 GPU instance buffer 避免改寫仍在使用的資料。

灰色車身帶倒角、柔和方向光及邊緣光、窗帶、車頂設備與圓形車輪；貼地陰影由同一 Metal 場景繪製。輪圈依已知道路上的行進距離轉動。新 GPS 接續目前呈現的位置、朝向與車輪相位，保留尚未走完的路口；車身朝向平滑轉彎，停靠時緩停。所有位置仍限制在已收到的路徑，沒有未來位置預測。

跟車相機逐幀平滑追蹤，保留使用者的地圖朝向；選車的輪廓及建築透明度漸變。動畫向系統請求裝置最高更新率，iPhone 17 以 120 Hz 為目標；低耗電、較高溫或減少動態效果時降為 30 Hz。沒有移動或選取過渡時不要求連續重畫，背景暫停。實際 GPU、耗電與流暢度仍需在 iPhone 17 實機測量。

使用 [Apple Liquid Glass API](https://developer.apple.com/documentation/swiftui/applying-liquid-glass-to-custom-views) 與 [CADisplayLink 更新率控制](https://developer.apple.com/documentation/quartzcore/cadisplaylink/preferredframeraterange)，系統決定實際更新率。

## 建置

在 Mac 開啟 `ios/TaipeiBus.xcodeproj`，選 TaipeiBus 與 iPhone 模擬器即可編譯；裝到手機需要自己的 Bundle ID 與簽名。沒有 Mac 時用 GitHub Actions：推上拉取請求會跑核心檢查並編譯，要看畫面就手動執行 `iPhone app`。步驟在 [ios/CLOUD_BUILD.md](ios/CLOUD_BUILD.md)。

核心可以單獨測試，Linux 也行：

```sh
swift test --package-path ios/TransitCore
```

伺服器的檢查：

```sh
deno test --config supabase/functions/live/deno.json --allow-all supabase/functions/live/
```

金鑰只放在 GitHub Actions 與 Supabase 的 secrets，不寫進程式碼。

## 資料與授權

- 雙北公車與 YouBike：[臺北市公共運輸處公開資料](https://pto.gov.taipei/News_Content.aspx?n=A1DF07A86105B6BB&s=55E8ADD164E4F579&sms=2479B630A6BD8079)，免金鑰，手機直接讀。
- 其他縣市公車、捷運、高鐵、即時到站：[交通部 TDX](https://tdx.transportdata.tw/)。
- 台鐵時刻與票價：臺灣鐵路公司開放資料。
- 縣市範圍：內政部國土測繪中心。計程車費率：各縣市公告。
- 底圖：OpenStreetMap、OpenMapTiles、OpenFreeMap，不是 Apple 地圖。步行與開車路線、地點搜尋使用 Apple MapKit。
- 第三方授權：`ios/TaipeiBus/Licenses.txt`。完整來源與更新日期列在 App 的「資料來源」。

## 其他資料夾

`src/`、`server/` 是早期在瀏覽器看設計用的互動預覽，不是 App 的一部分。
