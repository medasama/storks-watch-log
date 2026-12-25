# ストークス観戦ノート（storks-watch-log）

神戸ストークスのホームゲーム（GLION ARENA KOBE）の観戦記録用PWA。PC・スマホ両対応（幅900px以上は座席マップ＋一覧の2列表示）。

## 構成
- `index.html` … アプリ本体（座席データ・日程・目安価格を内蔵した1ファイル）
- `manifest.json` / `sw.js` … PWA（ホーム画面追加・オフライン表示）
- アイコン3点
- `supabase.sql` … 同期用テーブル作成SQL
- `supabase-agent.sql` / `supabase-agent-remove.sql` … クロエ専用キーの準備用SQL／取り除くSQL

ビルド不要の静的サイト。記録は端末内（localStorage）に保存し、合言葉を設定するとSupabase経由でPC・スマホ間で同期する。

## 同期の設定（Supabase）
1. 既存のSupabaseプロジェクト（medasama-tools）のSQL Editorで `supabase.sql` を実行
2. `index.html` の `SB_URL` と `SB_KEY`（Publishable key）は medasama-tools の値を記入済み（空にした場合は、アプリの⚙画面で入力）
3. PCとスマホそれぞれでアプリの⚙を開き、同じ合言葉を入れて「保存して同期」

- データは合言葉でブラウザ側で暗号化（AES-GCM）してから保存。行IDは合言葉のハッシュ。
- 記録ごとに更新時刻で統合し、削除はほかの端末にも反映される。
- 合言葉を忘れると復号できないので注意。

## クロエ専用キー（閲覧だけ）
合言葉を渡さずに、AIのクロエが記録を閲覧・集計できるようにする仕組み。使い方は `agent-api.md`。

- アプリが、合言葉の同期を済ませた後に、記録の写しをSupabaseの `storks_private` に送る。**写しは暗号化されず、Supabaseの管理者は読める。** メモとクーポンの内容は送らない。
- 写しは外部から直接読めない。入口は関数 `storks_agent`（専用キー・閲覧だけ）と `storks_agent_admin`（管理用キー）の2つ。
- キーの本体は保存せず、SHA-256の照合値だけを保存する。管理用キーは、暗号化した同期データに入れて端末間で配る。
- 準備：⚙ →「クロエの接続」で、バックアップの保存、SQLのコピーと実行、キーの発行を順に行う。
- やめるとき：同じ画面の「接続をやめて、写しを消す」。仕組みごと取り除くには `supabase-agent-remove.sql` を実行する。

## デプロイ（GitHub → Vercel）
1. このフォルダの中身をリポジトリ `storks-watch-log` のルートに置いてpush
2. VercelでImport（Framework Preset: Other、Build Command・Output Directoryは空）
3. 発行URLをiPhoneのSafariで開き「ホーム画面に追加」、PCはブラウザで開く

## 更新時の注意
`index.html` を更新したら `sw.js` の `CACHE` の版（v32→v33…）も上げる。
