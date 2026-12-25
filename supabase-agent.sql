-- ストークス観戦ノート：クロエ専用キー（第1段階：閲覧だけ）
--
-- このファイルを直接貼らず、アプリの ⚙ →「クロエの接続」→「準備用のSQLをコピー」で写したものを、
-- medasama-tools の SQL Editor に貼って実行する（__ADMIN_HASH__ が管理用キーの照合値に置き換わる）。
--
-- することの一覧
--   ・今の同期の表 storks_watch_log は、複製を1つ取るだけで、変更しない
--   ・新しい置き場所 storks_private を作る（外部からは直接読めない）
--   ・入口の関数を2つ作る：storks_agent（クロエ用・閲覧だけ）、storks_agent_admin（アプリ用）
--   ・関数は専用の役割 storks_agent_owner で動く。他のツールの表に触る権限は持たない
-- 途中で失敗したら、全部取り消される。もう一度実行しても、写しやキーは消えない。
-- 元に戻す方法は supabase-agent-remove.sql。

begin;

do $$ begin
  if '__ADMIN_HASH__' !~ '^[0-9a-f]{64}$' then
    raise exception '管理用キーの照合値が入っていません。アプリの⚙からコピーしたSQLを貼ってください。';
  end if;
  if not exists (select 1 from pg_roles where rolname = 'storks_agent_owner') then
    create role storks_agent_owner nologin;
  end if;
end $$;
grant storks_agent_owner to current_user;

create schema if not exists storks_private;
revoke all on schema storks_private from public, anon, authenticated;

-- 0) バックアップ：今の同期データ（暗号文のまま）を複製する。初回だけ
create table if not exists storks_private.backup_watch_log as
  select *, now() as backed_up_at from public.storks_watch_log;

-- 1) 置き場所
create table if not exists storks_private.admin (
  only_one boolean primary key default true check (only_one),
  key_hash text not null
);
create table if not exists storks_private.agent_keys (
  id text primary key,
  key_hash text not null unique check (key_hash ~ '^[0-9a-f]{64}$'),
  scopes text[] not null default array['records:read'],
  created_at timestamptz not null default now(),
  expires_at timestamptz,
  revoked_at timestamptz,
  last_used_at timestamptz,
  win_start timestamptz not null default now(),
  win_count int not null default 0,
  constraint stage1_read_only check (scopes <@ array['records:read'])
);
create table if not exists storks_private.records (
  id text primary key,
  game date not null,
  data jsonb not null,
  updated_ms bigint not null
);
create table if not exists storks_private.games (
  game date primary key,
  data jsonb not null
);
create table if not exists storks_private.sync_state (
  only_one boolean primary key default true check (only_one),
  synced_at timestamptz
);
create table if not exists storks_private.audit (
  n bigint generated always as identity primary key,
  at timestamptz not null default now(),
  key_id text,
  action text not null,
  ok boolean not null,
  code text
);
create index if not exists audit_at on storks_private.audit (at);

insert into storks_private.admin (key_hash) values ('__ADMIN_HASH__')
  on conflict (only_one) do update set key_hash = excluded.key_hash;
insert into storks_private.sync_state (synced_at) values (null) on conflict do nothing;

alter table storks_private.backup_watch_log enable row level security;
revoke all on all tables in schema storks_private from public, anon, authenticated;
grant usage on schema storks_private to storks_agent_owner;
grant select on storks_private.admin to storks_agent_owner;
grant select, insert, update, delete on storks_private.agent_keys, storks_private.records,
  storks_private.games, storks_private.sync_state, storks_private.audit to storks_agent_owner;

-- 2) 小さな部品
create or replace function storks_private.num(t text) returns numeric
language sql immutable set search_path = '' as
$$ select case when t ~ '^-?[0-9]{1,9}(\.[0-9]{1,4})?$' then t::numeric end $$;

create or replace function storks_private.header_hash(name text) returns text
language sql stable set search_path = '' as $$
  select case when length(h) between 20 and 200
    then encode(sha256(convert_to(h, 'UTF8')), 'hex') end
  from (select nullif(current_setting('request.headers', true), '')::json ->> name as h) x
$$;

-- 失敗も履歴に残すため、例外ではなく戻り値でエラーを返す
create or replace function storks_private.fail(p_key text, p_action text, p_status int, p_code text, p_message text)
returns jsonb language plpgsql set search_path = '' as $$
begin
  -- 大量の失敗で履歴があふれないよう、1時間に100件まで
  if (select count(*) from (select 1 from storks_private.audit
        where at > now() - interval '1 hour' and not ok limit 100) x) < 100 then
    insert into storks_private.audit (key_id, action, ok, code) values (p_key, p_action, false, p_code);
  end if;
  perform set_config('response.status', p_status::text, true);
  return jsonb_build_object('ok', false, 'error', jsonb_build_object('code', p_code, 'message', p_message));
end $$;

-- 記録1件ごとの、集計に使う形
create or replace function storks_private.rec_rows()
returns table (id text, game date, opponent text, finished boolean, result text, result_source text,
  people numeric, ticket numeric, paid numeric, priced boolean, d jsonb, g jsonb, updated_ms bigint)
language sql stable set search_path = '' as $$
  select r.id, r.game, g.data ->> 'o',
    r.game < (now() at time zone 'Asia/Tokyo')::date or coalesce(g.data ->> 'r' in ('W','L'), false),
    coalesce(case when g.data ->> 'r' in ('W','L') then g.data ->> 'r' end,
             case when r.data ->> 'result' in ('W','L') then r.data ->> 'result' end),
    case when g.data ->> 'r' in ('W','L') then 'schedule'
         when r.data ->> 'result' in ('W','L') then 'record' end,
    coalesce(p.people, 0), t.ticket,
    greatest(0, t.ticket + coalesce(p.fee, 0) - coalesce(p.coupon, 0)),
    coalesce(p.price, 0) <> 0 or coalesce(p.unit, 0) <> 0,
    r.data, g.data, r.updated_ms
  from storks_private.records r
  left join storks_private.games g on g.game = r.game
  cross join lateral (select storks_private.num(r.data ->> 'people') people, storks_private.num(r.data ->> 'price') price,
    storks_private.num(r.data ->> 'unit') unit, storks_private.num(r.data ->> 'fee') fee,
    storks_private.num(r.data ->> 'coupon') coupon) p
  cross join lateral (select coalesce(nullif(p.price, 0), coalesce(p.unit, 0) * coalesce(p.people, 0)) ticket) t
$$;

create or replace function storks_private.rec_json(p_id text) returns jsonb
language sql stable set search_path = '' as $$
  select jsonb_build_object(
    'id', x.id, 'game_date', x.game, 'opponent', x.opponent,
    'status', case when x.finished then 'attended' else 'ticketed' end,
    'section', x.d ->> 'sec', 'seat_category', x.d ->> 'cat', 'row', x.d ->> 'row', 'seats', x.d ->> 'seats',
    'people', x.people, 'ticket_type', x.d ->> 'ttype', 'price_type', x.d ->> 'ptype',
    'unit_price', storks_private.num(x.d ->> 'unit'), 'ticket_total', case when x.priced then x.ticket end,
    'fee', storks_private.num(x.d ->> 'fee'), 'coupon', storks_private.num(x.d ->> 'coupon'),
    'paid_total', case when x.priced then x.paid end, 'price_is_estimate', coalesce(x.d -> 'est' = 'true'::jsonb, false),
    'items', x.d -> 'items', 'purchased_on', nullif(x.d ->> 'bought', ''),
    'result', x.result, 'result_source', x.result_source, 'score', x.g -> 's',
    'updated_at', to_timestamp(x.updated_ms / 1000.0),
    'missing', to_jsonb(array_remove(array[
      case when coalesce(x.d ->> 'sec', '') = '' then 'section' end,
      case when coalesce(x.d ->> 'row', '') = '' then 'row' end,
      case when coalesce(x.d ->> 'seats', '') = '' then 'seats' end,
      case when not x.priced then 'price' end,
      case when coalesce(x.d ->> 'bought', '') = '' then 'purchased_on' end,
      case when x.finished and x.result is null then 'result' end], null)))
  from storks_private.rec_rows() x where x.id = p_id
$$;

-- 試合1件ごとの状態。アプリの試合タブと同じ決まり
create or replace function storks_private.game_rows()
returns table (game date, opponent text, status text, needs_price_check boolean, body jsonb)
language sql stable set search_path = '' as $$
  select g.game, g.data ->> 'o', s.status, c.need,
    jsonb_build_object('game_date', g.game, 'tipoff', g.data ->> 't', 'opponent', g.data ->> 'o', 'status', s.status,
      'result', g.data ->> 'r', 'score', g.data -> 's',
      'light_presale_on', g.data ->> 'fc', 'general_sale_on', g.data ->> 'gen',
      'price_type', coalesce(g.data ->> 'ptype', g.data ->> 'est'), 'price_type_confirmed', g.data ->> 'ptype' is not null,
      'needs_price_check', c.need,
      'record_ids', coalesce((select jsonb_agg(r.id order by r.id) from storks_private.records r where r.game = g.game), '[]'))
  from storks_private.games g
  cross join (select now() at time zone 'Asia/Tokyo' as n) t
  cross join lateral (select exists (select 1 from storks_private.records r where r.game = g.game) has,
    coalesce((g.data ->> 'fc')::date + time '12:00' <= t.n, false) onsale) f
  cross join lateral (select case
      when g.game < t.n::date then case when f.has then 'attended' else 'not_attended' end
      when f.has or g.data -> 'bought' = 'true'::jsonb then 'ticketed'
      when g.data -> 'plan' = 'true'::jsonb then case when f.onsale then 'want_on_sale' else 'want_before_sale' end
      else 'undecided' end status) s
  cross join lateral (select g.game >= t.n::date and f.onsale and g.data ->> 'ptype' is null need) c
$$;

create or replace function storks_private.summary() returns jsonb
language sql stable set search_path = '' as $$
  with r as (select * from storks_private.rec_rows()),
  f as (select * from r where finished),
  pg as (select game, max(result) result, sum(ticket) filter (where priced) ticket, sum(paid) filter (where priced) paid
         from f group by game),
  wl as (select count(*) games, count(*) filter (where result = 'W') w, count(*) filter (where result = 'L') l,
         sum(ticket) ticket, sum(paid) paid, count(paid) priced_games from pg),
  pf as (select sum(people) people, sum(people) filter (where priced) ppl_priced,
         count(*) filter (where not priced) unpriced, count(*) filter (where d -> 'est' = 'true'::jsonb) est from f),
  cat as (select coalesce(d ->> 'cat', '不明') c, count(*) n, sum(people) people,
          round(sum(paid) filter (where priced) / nullif(sum(people) filter (where priced), 0)) avg_t from f group by 1),
  a as (select count(distinct game) games, coalesce(sum(people), 0) people, coalesce(sum(paid), 0) paid,
        round(sum(paid) filter (where priced) / nullif(sum(people) filter (where priced), 0)) avg_t,
        count(distinct game) filter (where d ->> 'result' = 'W') w, count(distinct game) filter (where d ->> 'result' = 'L') l from r)
  select jsonb_build_object(
    'official', jsonb_build_object(
      'basis', '終わった試合だけを数えた値。勝敗は日程データの結果を使い、なければ記録に手入力した結果を使う。集計を答えるときはこちらを使う。',
      'games_attended', wl.games, 'wins', wl.w, 'losses', wl.l, 'result_unknown', wl.games - wl.w - wl.l,
      'win_rate', round(wl.w::numeric / nullif(wl.w + wl.l, 0), 3),
      'tickets', coalesce(pf.people, 0), 'ticket_total', coalesce(wl.ticket, 0), 'paid_total', coalesce(wl.paid, 0),
      'avg_paid_per_game', round(wl.paid / nullif(wl.priced_games, 0)),
      'avg_paid_per_ticket', round(wl.paid / nullif(pf.ppl_priced, 0)),
      'records_without_price', pf.unpriced, 'records_with_estimated_price', pf.est,
      'by_seat_category', coalesce((select jsonb_agg(jsonb_build_object('seat_category', c, 'records', n, 'tickets', people,
        'avg_paid_per_ticket', avg_t) order by n desc, c) from cat), '[]')),
    'app_display', jsonb_build_object(
      'basis', 'アプリの集計タブと同じ計算。これからの試合の記録も数え、勝敗は記録に手入力した結果だけを使うため、officialと違うことがある。',
      'games', a.games, 'tickets', a.people, 'paid_total', a.paid, 'avg_paid_per_ticket', a.avg_t, 'wins', a.w, 'losses', a.l),
    'upcoming_records', (select count(*) from r where not finished))
  from wl, pf, a
$$;

-- 3) クロエ用の入口（閲覧だけ）
create or replace function public.storks_agent(action text, params jsonb default '{}')
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare
  h text := storks_private.header_hash('x-storks-key');
  act text := case when action in ('ping','list','get','games','summary') then action else 'unknown' end;
  k storks_private.agent_keys; synced timestamptz; res jsonb; v text;
  d_from date; d_to date; lim int := 200;
begin
  select * into k from storks_private.agent_keys where key_hash = h for update;
  if k.id is null then
    return storks_private.fail(null, act, 401, 'invalid_key', '専用キーがないか、正しくありません。'); end if;
  if k.revoked_at is not null then
    return storks_private.fail(k.id, act, 401, 'revoked_key', 'この専用キーは取り消されています。'); end if;
  if k.expires_at <= now() then
    return storks_private.fail(k.id, act, 401, 'expired_key', 'この専用キーは有効期限が切れています。'); end if;

  if k.win_start <= now() - interval '1 minute' then k.win_start := now(); k.win_count := 0; end if;
  update storks_private.agent_keys set win_start = k.win_start, win_count = least(k.win_count + 1, 1000), last_used_at = now()
    where id = k.id;
  if k.win_count >= 60 then
    return storks_private.fail(k.id, act, 429, 'rate_limited', '1分に60回までです。少し待ってからやり直してください。'); end if;

  if action in ('create','update','delete') then
    return storks_private.fail(k.id, action, 403, 'forbidden', 'この専用キーで使えるのは閲覧だけです。'); end if;
  if act = 'unknown' then
    return storks_private.fail(k.id, act, 400, 'unknown_action', '使える操作は ping、list、get、games、summary です。'); end if;
  if not 'records:read' = any (k.scopes) then
    return storks_private.fail(k.id, act, 403, 'forbidden', '閲覧の権限がありません。'); end if;

  params := coalesce(params, '{}');
  if jsonb_typeof(params) <> 'object' then
    return storks_private.fail(k.id, act, 400, 'invalid_input', 'params はオブジェクトで指定してください。'); end if;
  begin
    d_from := (params ->> 'from')::date; d_to := (params ->> 'to')::date;
    lim := least(greatest(coalesce((params ->> 'limit')::int, 200), 1), 500);
    perform (params ->> 'missing_only')::boolean, (params ->> 'needs_price_check')::boolean;
  exception when others then
    return storks_private.fail(k.id, act, 400, 'invalid_input', 'from と to は YYYY-MM-DD、limit は数、missing_only と needs_price_check は true か false で指定してください。');
  end;
  v := params ->> 'status';

  if act = 'ping' then
    res := jsonb_build_object('scopes', k.scopes, 'expires_at', k.expires_at);
  elsif act = 'list' then
    if v is not null and v not in ('attended','ticketed') then
      return storks_private.fail(k.id, act, 400, 'invalid_input', 'status は attended か ticketed です。'); end if;
    select jsonb_build_object('count', count(*), 'records', coalesce(jsonb_agg(j order by g desc, i), '[]')) into res from (
      select x.game g, x.id i, y.j from storks_private.rec_rows() x
        cross join lateral (select storks_private.rec_json(x.id) j) y
      where (d_from is null or x.game >= d_from) and (d_to is null or x.game <= d_to)
        and (params ->> 'opponent' is null or strpos(x.opponent, params ->> 'opponent') > 0)
        and (v is null or y.j ->> 'status' = v)
        and (not coalesce((params ->> 'missing_only')::boolean, false) or y.j -> 'missing' <> '[]'::jsonb)
      order by x.game desc, x.id limit lim) q;
  elsif act = 'get' then
    if coalesce(params ->> 'id', '') = '' then
      return storks_private.fail(k.id, act, 400, 'invalid_input', 'id を指定してください。'); end if;
    res := storks_private.rec_json(params ->> 'id');
    if res is null then
      return storks_private.fail(k.id, act, 404, 'not_found', 'そのIDの記録はありません。'); end if;
    res := jsonb_build_object('record', res);
  elsif act = 'games' then
    if v is not null and v not in ('attended','not_attended','ticketed','want_on_sale','want_before_sale','undecided') then
      return storks_private.fail(k.id, act, 400, 'invalid_input', 'status の値が正しくありません。'); end if;
    select jsonb_build_object('count', count(*), 'games', coalesce(jsonb_agg(body order by game), '[]')) into res from (
      select x.* from storks_private.game_rows() x
      where (d_from is null or x.game >= d_from) and (d_to is null or x.game <= d_to)
        and (params ->> 'opponent' is null or strpos(x.opponent, params ->> 'opponent') > 0)
        and (v is null or x.status = v)
        and (params ->> 'needs_price_check' is null or x.needs_price_check = (params ->> 'needs_price_check')::boolean)
      order by x.game limit lim) q;
  else
    res := storks_private.summary();
  end if;

  select synced_at into synced from storks_private.sync_state;
  return jsonb_build_object('ok', true, 'synced_at', synced,
    'synced_at_jst', to_char(synced at time zone 'Asia/Tokyo', 'YYYY-MM-DD HH24:MI'),
    'note', 'synced_at は写しの最終同期日時。それより後にアプリで変えた内容は、まだ含まれない。メモとクーポンの内容は含まれない。',
    'data', res);
end $$;

-- 4) アプリ用の入口（写しの同期、キーの発行・取り消し）
create or replace function public.storks_agent_admin(action text, params jsonb default '{}')
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare h text := storks_private.header_hash('x-storks-admin'); new_id text; exp timestamptz;
begin
  if h is null or not exists (select 1 from storks_private.admin where key_hash = h) then
    return storks_private.fail(null, 'admin', 401, 'invalid_admin_key', '管理用キーが登録されていないか、正しくありません。'); end if;

  if action = 'sync' then
    if jsonb_typeof(params -> 'recs') is distinct from 'array' or jsonb_typeof(params -> 'games') is distinct from 'array'
       or jsonb_typeof(params -> 'tomb') is distinct from 'object' or length(params::text) > 2000000 then
      return storks_private.fail(null, 'sync', 400, 'invalid_input', '同期の内容が正しくありません。'); end if;
    -- 受け取る項目をここで限定する。メモなど、ここにない項目は送られてきても保存しない
    insert into storks_private.records as t (id, game, data, updated_ms)
      select distinct on (r ->> 'id') r ->> 'id', (r ->> 'game')::date,
        (select coalesce(jsonb_object_agg(e.key, e.value), '{}') from jsonb_each(r) e where e.key in
          ('sec','cat','row','seats','people','ttype','ptype','unit','est','price','coupon','fee','bought','result','items')),
        coalesce((r ->> 'updatedAt')::bigint, 0)
      from jsonb_array_elements(params -> 'recs') r
      where coalesce(r ->> 'id', '') <> '' and r ->> 'game' ~ '^\d{4}-\d\d-\d\d$'
      order by r ->> 'id', coalesce((r ->> 'updatedAt')::bigint, 0) desc
      on conflict (id) do update set game = excluded.game, data = excluded.data, updated_ms = excluded.updated_ms
        where excluded.updated_ms >= t.updated_ms;
    delete from storks_private.records t using jsonb_each_text(params -> 'tomb') x
      where x.key = t.id and x.value::bigint >= t.updated_ms;
    -- 古い版のアプリが結果を消さないよう、結果とスコアは空では上書きしない
    insert into storks_private.games as t (game, data)
      select distinct on (g ->> 'd') (g ->> 'd')::date,
        (select jsonb_object_agg(e.key, e.value) from jsonb_each(g) e where e.key in
          ('t','o','fc','gen','r','s','est','ptype','plan','bought'))
      from jsonb_array_elements(params -> 'games') g where g ->> 'd' ~ '^\d{4}-\d\d-\d\d$'
      on conflict (game) do update set data = jsonb_strip_nulls(jsonb_build_object('r', t.data -> 'r', 's', t.data -> 's'))
        || jsonb_strip_nulls(excluded.data);
    update storks_private.sync_state set synced_at = now() where only_one;
    return jsonb_build_object('ok', true, 'records', (select count(*) from storks_private.records));

  elsif action = 'status' then
    return jsonb_build_object('ok', true,
      'synced_at', (select synced_at from storks_private.sync_state),
      'records', (select count(*) from storks_private.records),
      'keys', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'scopes', scopes, 'created_at', created_at, 'expires_at', expires_at,
          'revoked_at', revoked_at, 'last_used_at', last_used_at) order by created_at desc)
        from (select * from storks_private.agent_keys order by created_at desc limit 5) k), '[]'),
      'log', coalesce((select jsonb_agg(jsonb_build_object('at', at, 'key_id', key_id, 'action', a.action, 'ok', a.ok, 'code', code) order by n desc)
        from (select * from storks_private.audit order by n desc limit 20) a), '[]'));

  elsif action = 'issue' then
    if coalesce(params ->> 'key_hash', '') !~ '^[0-9a-f]{64}$' or coalesce(params ->> 'days', '0') !~ '^\d{1,4}$' then
      return storks_private.fail(null, 'issue', 400, 'invalid_input', 'キーの照合値か期限が正しくありません。'); end if;
    if (params ->> 'days')::int > 0 then exp := now() + make_interval(days => (params ->> 'days')::int); end if;
    update storks_private.agent_keys set revoked_at = now() where revoked_at is null;
    new_id := 'k' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 8);
    insert into storks_private.agent_keys (id, key_hash, expires_at) values (new_id, params ->> 'key_hash', exp);
    insert into storks_private.audit (key_id, action, ok) values (new_id, 'issue', true);
    return jsonb_build_object('ok', true, 'id', new_id, 'expires_at', exp);

  elsif action in ('revoke', 'stop') then
    insert into storks_private.audit (key_id, action, ok)
      select id, 'revoke', true from storks_private.agent_keys where revoked_at is null;
    update storks_private.agent_keys set revoked_at = now() where revoked_at is null;
    if action = 'stop' then
      delete from storks_private.records; delete from storks_private.games;
      update storks_private.sync_state set synced_at = null where only_one;
    end if;
    return jsonb_build_object('ok', true);
  end if;
  return storks_private.fail(null, 'admin', 400, 'unknown_action', '使えない操作です。');
end $$;

-- 5) 関数の持ち主と、呼び出せる相手を決める
grant create on schema public, storks_private to storks_agent_owner;
do $$ declare f regprocedure; begin
  for f in select p.oid from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'storks_private' or (n.nspname = 'public' and p.proname in ('storks_agent', 'storks_agent_admin'))
  loop
    execute format('alter function %s owner to storks_agent_owner', f);
    execute format('revoke all on function %s from public, anon, authenticated', f);
  end loop;
end $$;
revoke create on schema public, storks_private from storks_agent_owner;
grant execute on function public.storks_agent(text, jsonb), public.storks_agent_admin(text, jsonb) to anon;

notify pgrst, 'reload schema';
commit;

-- 確認：backup_rows は今の同期データの行数、agent_can_read_sync_table は false になるのが正しい
select (select count(*) from storks_private.backup_watch_log) as backup_rows,
       has_table_privilege('storks_agent_owner', 'public.storks_watch_log', 'select') as agent_can_read_sync_table;
