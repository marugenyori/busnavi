# バスあと何分

江ノ電バスナビと神奈中バスロケの公式の接近情報ページを、自分のiPhoneの中だけで読み、
「あと何分」を1つの画面に並べる個人用アプリ。App Storeでの配布はしない。

- 区間の登録: 乗る停留所と降りる停留所を、名前の1文字目から（ひらがなでも）候補を出して選ぶ。
  目的地（店・施設・住所）から、近くの停留所と直通の便、歩く時間を探すこともできる（Apple の MapKit を使用）。
- 仕組み: 区間ごとに2社の公式ページを見えないところで読み、文字から「あと何分」とバスの位置を取り出す。
  - 神奈中: https://real.kanachu.jp/pc/displayapproachinfo?fNO=乗車停留所番号&tNO=降車停留所番号
  - 江ノ電: https://enoden-bus.bus-navigation.jp/wgsys/wgs/bus.htm?from=停留所名&to=停留所名&locale=ja ...
- 停留所の一覧は、初回に2社の公式ページから集めて端末に保存する（StopDirectory.swift）。
- 更新: 開いている間だけ60秒ごと＋引っぱって更新。
- 数字が出ないときは、右上メニューの「読み取った文字を見る」で中身を確かめ、ApproachParser.swift を直す。
- 2社とも、掲載情報は個人の私的利用の範囲で使うこと（各社サイトの注意事項・利用規程）。
- ビルド: `xcodegen generate` で BusNavi.xcodeproj を作る。GitHub Actions でビルドし、TestFlight に上げる。

## データの出典

停留所の位置・通る系統と路線の道の形は、国土交通省「国土数値情報（バス停留所データ P11、バスルートデータ N07、2022年度）」をもとに加工して作成しています（CC BY 4.0）。
https://nlftp.mlit.go.jp/ksj/
