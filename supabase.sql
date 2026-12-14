-- ストークス観戦ノート用テーブル（既存のSupabaseプロジェクトに追加）
-- 中身は合言葉でブラウザ側で暗号化したデータだけが入る。行IDは合言葉のハッシュ。
create table if not exists public.storks_watch_log (
  id text primary key,
  data jsonb not null,
  updated_at timestamptz not null default now()
);
alter table public.storks_watch_log enable row level security;
create policy "storks_watch_log select" on public.storks_watch_log for select to anon using (true);
create policy "storks_watch_log insert" on public.storks_watch_log for insert to anon with check (true);
create policy "storks_watch_log update" on public.storks_watch_log for update to anon using (true) with check (true);
