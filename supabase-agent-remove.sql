-- クロエ専用キーの仕組みを取り除く。観戦記録の同期（storks_watch_log）には影響しない。
-- 写し・キー・履歴・バックアップの複製も消える。実行する前に、アプリの記録が正しく見えることを確かめる。
begin;
drop function if exists public.storks_agent(text, jsonb);
drop function if exists public.storks_agent_admin(text, jsonb);
drop schema if exists storks_private cascade;
drop role if exists storks_agent_owner;
notify pgrst, 'reload schema';
commit;
