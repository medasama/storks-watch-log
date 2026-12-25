# ストークス観戦ノート（storks-watch-log）

神戸ストークスのホームゲーム（GLION ARENA KOBE）の観戦記録用PWA。PC・スマホ両対応（幅900px以上は座席マップ＋一覧の2列表示）。

## 構成
- `index.html` … アプリ本体（座席データ・日程・目安価格を内蔵した1ファイル）
- `manifest.json` / `sw.js` … PWA（ホーム画面追加・オフライン表示）
- アイコン3点
- `supabase.sql` … 同期用テーブル作成SQL

ビルド不要の静的サイト。記録は端末内（localStorage）に保存し、合言葉を設定するとSupabase経由でPC・スマホ間で同期する。

## 同期の設定（Supabase）
1. 既存のSupabaseプロジェクト（medasama-tools）のSQL Editorで `supabase.sql` を実行
2. `index.html` の `SB_URL` と `SB_KEY`（Publishable key）は medasama-tools の値を記入済み（空にした場合は、アプリの⚙画面で入力）
3. PCとスマホそれぞれでアプリの⚙を開き、同じ合言葉を入れて「保存して同期」

- データは合言葉でブラウザ側で暗号化（AES-GCM）してから保存。行IDは合言葉のハッシュ。
- 記録ごとに更新時刻で統合し、削除はほかの端末にも反映される。
- 合言葉を忘れると復号できないので注意。

## クロエ用にコピー・まとめる
⚙ →「クロエ用にコピー」で、同じ内容をチャットに貼れる文章としてコピーする。

⚙ →「クロエ用にまとめる」で、観戦記録・試合の状態・集計を1つのJSONファイルにする。iPhoneでは共有の画面が開き、PCでは保存される。メモとクーポンの内容も入る。

v37で追加した専用キー方式は取りやめた。v38以降のアプリが、同期したときに専用キーを無効にし、Supabaseに置いた写しを消す。

## デプロイ（GitHub → Vercel）
1. このフォルダの中身をリポジトリ `storks-watch-log` のルートに置いてpush
2. VercelでImport（Framework Preset: Other、Build Command・Output Directoryは空）
3. 発行URLをiPhoneのSafariで開き「ホーム画面に追加」、PCはブラウザで開く

## 更新時の注意
`index.html` を更新したら `sw.js` の `CACHE` の版（v32→v33…）も上げる。
