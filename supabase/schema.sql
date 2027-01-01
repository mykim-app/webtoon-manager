-- 웹툰 링크 관리: Supabase SQL Editor에서 한 번 실행합니다.
-- 테이블은 API에 노출되지 않는 private 스키마에 두고, 아래 wt_* 함수로만 접근합니다.
-- PIN은 여기에 적지 않습니다. 설정 방법은 README를 보세요.

create extension if not exists pgcrypto with schema extensions;
create extension if not exists http with schema extensions;
create schema if not exists private;
revoke all on schema private from public, anon, authenticated;

create table if not exists private.wt_config (
  id           int primary key check (id = 1),
  pin_hash     text not null,
  server_num   int not null default 571 check (server_num > 0),
  fail_count   int not null default 0,
  locked_until timestamptz
);

-- 002.blacktoon573.com의 002. 없으면 ''.
alter table private.wt_config add column if not exists server_sub text not null default '' check (server_sub ~ '^[0-9]{0,5}$');

create table if not exists private.wt_works (
  id         bigint generated always as identity primary key,
  title      text not null check (char_length(title) between 1 and 200),
  pattern    text not null check (pattern ~* '^https?://' and char_length(pattern) <= 1000),
  last_read  int not null default 0 check (last_read >= 0),
  updated_at timestamptz not null default now()
);
-- 연재처 마크: null = 아직 확인 안 함, '' = 못 찾음. wt_mark가 채웁니다.
alter table private.wt_works add column if not exists site text;
alter table private.wt_works drop constraint if exists wt_works_site_check;
alter table private.wt_works add constraint wt_works_site_check check (site in ('', 'naver', 'kakao'));

create table if not exists private.wt_sessions (
  token_hash text primary key,
  expires_at timestamptz not null
);

-- 휴대폰 공유 메뉴용 키. 공유 저장(wt_record)과 제목 조회(wt_lookup)만 할 수 있습니다.
create table if not exists private.wt_devices (
  key_hash   text primary key,
  created_at timestamptz not null default now()
);

alter table private.wt_devices  enable row level security;
alter table private.wt_config   enable row level security;
alter table private.wt_works    enable row level security;
alter table private.wt_sessions enable row level security;

-- ---------- 내부 함수 ----------

-- PIN 확인. 5회 틀릴 때마다 15분, 30분, 1시간 ... 최대 24시간 잠급니다.
-- 예외를 던지면 실패 횟수까지 롤백되므로 결과를 값으로 돌려줍니다.
create or replace function private.wt_check_pin(p_pin text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  c private.wt_config;
  n int;
  until_ts timestamptz;
begin
  select * into c from private.wt_config where id = 1 for update;
  if not found then
    return jsonb_build_object('ok', false, 'reason', 'setup');
  end if;
  if c.locked_until > now() then
    return jsonb_build_object('ok', false, 'reason', 'locked', 'until', c.locked_until);
  end if;
  if c.pin_hash = extensions.crypt(p_pin, c.pin_hash) then
    update private.wt_config set fail_count = 0, locked_until = null where id = 1;
    return jsonb_build_object('ok', true);
  end if;

  n := c.fail_count + 1;
  if n % 5 = 0 then
    until_ts := now() + least(interval '15 minutes' * power(2, least(n / 5 - 1, 7)), interval '24 hours');
  end if;
  update private.wt_config set fail_count = n, locked_until = until_ts where id = 1;
  if until_ts is not null then
    return jsonb_build_object('ok', false, 'reason', 'locked', 'until', until_ts);
  end if;
  return jsonb_build_object('ok', false, 'reason', 'wrong', 'left', 5 - n % 5);
end $$;

create or replace function private.wt_token_hash(p_token text) returns text
language sql immutable set search_path = '' as $$
  select encode(extensions.digest(p_token, 'sha256'), 'hex')
$$;

create or replace function private.wt_session_ok(p_token text) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from private.wt_sessions
    where token_hash = private.wt_token_hash(p_token) and expires_at > now()
  )
$$;

create or replace function private.wt_state() returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'ok', true,
    'serverNum', (select server_num from private.wt_config where id = 1),
    'serverSub', (select server_sub from private.wt_config where id = 1),
    'works', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', id, 'title', title, 'pattern', pattern, 'site', site,
        'lastRead', last_read, 'updatedAt', updated_at) order by id)
      from private.wt_works), '[]'::jsonb)
  )
$$;

create or replace function private.wt_no_session() returns jsonb
language sql immutable set search_path = '' as $$
  select '{"ok": false, "reason": "session"}'::jsonb
$$;

-- 공유받은 주소의 번호가 더 새로우면 현재 번호를 바꿉니다. 서버 번호가 같으면 앞 번호가 큰 쪽이 새것입니다.
create or replace function private.wt_raise_server(p_num int, p_sub text) returns void
language sql security definer set search_path = '' as $$
  update private.wt_config set server_num = p_num, server_sub = coalesce(p_sub, '')
    where id = 1 and (p_num > server_num or (p_num = server_num
      and coalesce(nullif(p_sub, '')::int, -1) > coalesce(nullif(server_sub, '')::int, -1)))
$$;

-- 같은 작품인지 비교할 값: 앞 번호, 서버 번호, 마지막 칸(화 번호)을 뺀 주소.
create or replace function private.wt_work_key(p text) returns text
language sql immutable set search_path = '' as $$
  select substring(
    regexp_replace(regexp_replace(p, '[?#].*$', ''),
      '^(https?://[^/:]*[a-z-])([0-9]{3,}|\{N\})(\.[a-z]+)(?=[/:]|$)', '\1{N}\3', 'i')
    from '^https?://(?:www\.|m\.|[0-9]{1,5}\.)?([^/]+/.+/)[^/]*$')
$$;

-- 제목 비교용: 띄어쓰기, 문장부호, 대소문자를 무시합니다.
create or replace function private.wt_title_key(p text) returns text
language sql immutable set search_path = '' as $$
  select coalesce(nullif(regexp_replace(lower(p), '[^[:alnum:]]', '', 'g'), ''), p)
$$;

-- 제목이 같은 작품을 네이버 웹툰, 카카오페이지 순서로 찾습니다. 못 찾으면 '', 검색에 실패하면 null.
-- 카카오는 공식 다음 검색 API를 씁니다. Vault에 kakao_rest_key가 없으면 건너뜁니다.
create or replace function private.wt_find_site(p_title text) returns text
language plpgsql security definer set search_path = '' as $$
declare h extensions.http_response; k text; q text;
begin
  -- 요청이 최대 3번이라 합쳐도 wt_mark의 제한 시간(8초) 안에 끝납니다.
  perform extensions.http_set_curlopt('CURLOPT_TIMEOUT_MS', '2400');
  h := extensions.http_get('https://comic.naver.com/api/search/all?keyword=' || extensions.urlencode(p_title));
  if h.status <> 200 or not h.content::jsonb ? 'searchWebtoonResult' then return null; end if;
  if exists (
    select 1 from jsonb_array_elements(h.content::jsonb->'searchWebtoonResult'->'searchViewList') e
    where private.wt_title_key(e->>'titleName') = private.wt_title_key(p_title)
  ) then return 'naver'; end if;

  select decrypted_secret into k from vault.decrypted_secrets where name = 'kakao_rest_key';
  if k is null then return ''; end if;
  -- 두 검색어의 결과가 서로 달라 차례로 찾습니다. categoryUid=11은 웹소설이라 뺍니다.
  foreach q in array array['site:page.kakao.com/content ', 'site:page.kakao.com '] loop
    h := extensions.http(('GET',
      'https://dapi.kakao.com/v2/search/web?size=50&query=' || extensions.urlencode(q || p_title),
      array[extensions.http_header('Authorization', 'KakaoAK ' || k)], null, null)::extensions.http_request);
    if h.status <> 200 then return null; end if;
    if exists (
      select 1 from jsonb_array_elements(h.content::jsonb->'documents') e
      where e->>'url' ~ '^https?://page[.]kakao[.]com/(content|home)[/?]'
        and e->>'url' !~ 'categoryUid=11(&|$)'
        and private.wt_title_key(regexp_replace(regexp_replace(e->>'title', '<[^>]*>', '', 'g'), ' - 웹툰.*$| [|] 카카오.*$', ''))
          = private.wt_title_key(p_title)
    ) then return 'kakao'; end if;
  end loop;
  return '';
exception when others then return null;
end $$;

-- ---------- 페이지가 호출하는 함수 ----------

-- p_keep: 홈 화면에 설치한 앱이면 180일, 아니면 12시간 동안 로그인을 유지합니다.
drop function if exists public.wt_login(text);
create or replace function public.wt_login(p_pin text, p_keep boolean default false) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  r jsonb := private.wt_check_pin(p_pin);
  t text;
begin
  if not (r->>'ok')::boolean then return r; end if;
  delete from private.wt_sessions where expires_at <= now();
  t := encode(extensions.gen_random_bytes(32), 'hex');
  insert into private.wt_sessions values (private.wt_token_hash(t), now() + case when p_keep then interval '180 days' else interval '12 hours' end);
  return private.wt_state() || jsonb_build_object('token', t);
end $$;

create or replace function public.wt_logout(p_token text) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  delete from private.wt_sessions where token_hash = private.wt_token_hash(p_token);
  return '{"ok": true}'::jsonb;
end $$;

create or replace function public.wt_load(p_token text) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  if not private.wt_session_ok(p_token) then return private.wt_no_session(); end if;
  return private.wt_state();
end $$;

drop function if exists public.wt_set_server(text, int);
create or replace function public.wt_set_server(p_token text, p_num int, p_sub text default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  if not private.wt_session_ok(p_token) then return private.wt_no_session(); end if;
  update private.wt_config set server_num = p_num, server_sub = coalesce(p_sub, server_sub) where id = 1;
  return private.wt_state();
end $$;

drop function if exists public.wt_add_work(text, text, text);
create or replace function public.wt_add_work(p_token text, p_title text, p_pattern text, p_ep int default 0) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  if not private.wt_session_ok(p_token) then return private.wt_no_session(); end if;
  insert into private.wt_works (title, pattern, last_read) values (p_title, p_pattern, p_ep);
  return private.wt_state();
end $$;

-- 비워 둔(null) 제목, 주소, 마크는 그대로 둡니다. 마크가 'auto'면 비워서 wt_mark가 다시 찾게 합니다.
-- 회차가 늘거나 주소가 바뀔 때만 기록한 시각을 바꿉니다. 오타를 고쳐도 목록 순서는 그대로입니다.
drop function if exists public.wt_save_progress(text, bigint, int);
drop function if exists public.wt_save_progress(text, bigint, int, text);
drop function if exists public.wt_save_progress(text, bigint, int, text, text);
create or replace function public.wt_save_progress(p_token text, p_id bigint, p_ep int, p_pattern text default null, p_title text default null, p_site text default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  if not private.wt_session_ok(p_token) then return private.wt_no_session(); end if;
  update private.wt_works set last_read = p_ep, pattern = coalesce(p_pattern, pattern),
      title = coalesce(p_title, title),
      -- 제목을 바꿔도 붙어 있는 마크는 둡니다. 마크를 못 찾았던 작품만 새 제목으로 다시 찾습니다.
      site = case when p_site is not null then nullif(p_site, 'auto')
        when site = '' and private.wt_title_key(p_title) <> private.wt_title_key(title) then null else site end,
      updated_at = case when p_ep > last_read or p_pattern <> pattern then now() else updated_at end
    where id = p_id;
  return private.wt_state();
end $$;

create or replace function public.wt_delete_work(p_token text, p_id bigint) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  if not private.wt_session_ok(p_token) then return private.wt_no_session(); end if;
  delete from private.wt_works where id = p_id;
  return private.wt_state();
end $$;

-- 현재 목록을 파일 내용으로 통째로 바꿉니다. 하나라도 잘못되면 전부 취소됩니다.
drop function if exists public.wt_import(text, int, jsonb);
create or replace function public.wt_import(p_token text, p_num int, p_works jsonb, p_sub text default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  if not private.wt_session_ok(p_token) then return private.wt_no_session(); end if;
  delete from private.wt_works where true;
  -- site와 updatedAt은 예전 백업에는 없습니다.
  insert into private.wt_works (title, pattern, last_read, site, updated_at)
    select w->>'title', w->>'pattern', coalesce((w->>'lastRead')::int, 0), w->>'site',
      coalesce((w->>'updatedAt')::timestamptz, now())
    from jsonb_array_elements(p_works) with ordinality as e(w, n) order by n;
  update private.wt_config set server_num = p_num, server_sub = coalesce(p_sub, server_sub) where id = 1;
  return private.wt_state();
end $$;

create or replace function public.wt_register_device(p_token text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare k text := encode(extensions.gen_random_bytes(32), 'hex');
begin
  if not private.wt_session_ok(p_token) then return private.wt_no_session(); end if;
  insert into private.wt_devices (key_hash) values (private.wt_token_hash(k));
  return jsonb_build_object('ok', true, 'key', k);
end $$;

-- 웹툰 페이지의 <title>을 읽어 줍니다. blacktoon571.com처럼 번호가 붙은 도메인만 읽습니다.
create or replace function public.wt_lookup(p_auth text, p_url text) returns jsonb
language plpgsql security definer set search_path = '' set statement_timeout = '8s' as $$
declare t text;
begin
  if not private.wt_session_ok(p_auth)
    and not exists (select 1 from private.wt_devices where key_hash = private.wt_token_hash(p_auth)) then
    return private.wt_no_session();
  end if;
  if p_url is null or p_url !~* '^https?://[^/?#:@]*[a-z-][0-9]{3,}\.[a-z]+/' then
    return '{"ok": false, "reason": "unsupported"}'::jsonb;
  end if;
  begin
    perform extensions.http_set_curlopt('CURLOPT_TIMEOUT_MS', '5000');
    select substring(r.content from '(?i)<title[^>]*>([^<]*)</title>') into t
      from extensions.http_get(p_url) r where r.status = 200;
  exception when others then t := null;
  end;
  if t is null then return '{"ok": false, "reason": "fetch"}'::jsonb; end if;
  return jsonb_build_object('ok', true, 'title', left(t, 500));
end $$;

-- 작품의 연재처 마크를 확인해 저장합니다. 검색에 실패하면 null로 남아 다음에 다시 확인합니다.
create or replace function public.wt_mark(p_token text, p_id bigint) returns jsonb
language plpgsql security definer set search_path = '' set statement_timeout = '8s' as $$
declare t text; s text;
begin
  if not private.wt_session_ok(p_token) then return private.wt_no_session(); end if;
  select title into t from private.wt_works where id = p_id;
  s := private.wt_find_site(t);
  update private.wt_works set site = s where id = p_id and title = t and site is null;  -- 그사이 직접 고른 마크는 덮지 않습니다.
  return jsonb_build_object('ok', true, 'site', s);
end $$;

-- 공유받은 주소로 등록된 작품을 찾아 마지막으로 본 화를 바꿉니다.
-- 회차를 모르면 새 주소일 때만 이전 회차에 1을 더합니다.
-- 등록되지 않은 작품은 제목(p_title)을 알 때 새로 등록합니다.
drop function if exists public.wt_record(text, text, int, int);
drop function if exists public.wt_record(text, text, int, int, text);
create or replace function public.wt_record(p_key text, p_pattern text, p_ep int default null, p_server int default null, p_title text default null, p_sub text default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  w private.wt_works;
  same boolean;
  ep int;
  k text := private.wt_work_key(p_pattern);
  known boolean;
  -- 주소에 작품 번호가 없는 사이트는 주소만으로 작품을 구분할 수 없어 제목까지 같아야 같은 작품입니다.
  numbered boolean := coalesce(k ~ '/.*[0-9]', false);
  cut text := case when numbered then '[?#].*$' else '#.*$' end;
begin
  if not exists (select 1 from private.wt_devices where key_hash = private.wt_token_hash(p_key)) then
    return '{"ok": false, "reason": "device"}'::jsonb;
  end if;
  select * into w from private.wt_works
    where private.wt_work_key(pattern) = k
      and (numbered or private.wt_title_key(title) = private.wt_title_key(p_title))
    order by updated_at desc limit 1 for update;
  if not found then
    if k is null or coalesce(p_title, '') = '' then return '{"ok": false, "reason": "unregistered"}'::jsonb; end if;
    -- 다른 사이트의 번호로 서버 번호가 바뀌지 않게, 이미 쓰는 사이트일 때만 번호를 올립니다.
    known := not exists (select 1 from private.wt_works)
      or exists (select 1 from private.wt_works where split_part(private.wt_work_key(pattern), '/', 1) = split_part(k, '/', 1));
    insert into private.wt_works (title, pattern, last_read) values (left(p_title, 200), p_pattern, coalesce(p_ep, 0));
    if known then perform private.wt_raise_server(p_server, p_sub); end if;
    return jsonb_build_object('ok', true, 'added', true, 'title', left(p_title, 200), 'ep', coalesce(p_ep, 0));
  end if;

  same := regexp_replace(regexp_replace(w.pattern, cut, ''), '^.*/', '')
        = regexp_replace(regexp_replace(p_pattern, cut, ''), '^.*/', '');
  ep := coalesce(p_ep, case when same or w.last_read = 0 then w.last_read else w.last_read + 1 end);
  update private.wt_works set last_read = ep, pattern = p_pattern, updated_at = now() where id = w.id;
  perform private.wt_raise_server(p_server, p_sub);
  return jsonb_build_object('ok', true, 'title', w.title, 'ep', ep,
    'guessed', p_ep is null and ep <> w.last_read);
end $$;

-- PIN을 바꾸면 다른 기기의 접속과 공유 저장용 키는 모두 끊깁니다.
create or replace function public.wt_change_pin(p_token text, p_old text, p_new text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare r jsonb;
begin
  if not private.wt_session_ok(p_token) then return private.wt_no_session(); end if;
  if p_new is null or p_new !~ '^[0-9]{4}$' then
    return '{"ok": false, "reason": "format"}'::jsonb;
  end if;
  r := private.wt_check_pin(p_old);
  if not (r->>'ok')::boolean then return r; end if;
  update private.wt_config
    set pin_hash = extensions.crypt(p_new, extensions.gen_salt('bf', 10)) where id = 1;
  delete from private.wt_sessions where token_hash <> private.wt_token_hash(p_token);
  delete from private.wt_devices where true;
  return private.wt_state();
end $$;

-- ---------- 권한 ----------
revoke all on all tables in schema private from public, anon, authenticated;
revoke all on all functions in schema private from public, anon, authenticated;

do $$
declare f regprocedure;
begin
  for f in select p.oid::regprocedure from pg_proc p
           where p.pronamespace = 'public'::regnamespace
             and p.proname in ('wt_login','wt_logout','wt_load','wt_set_server','wt_add_work',
                               'wt_save_progress','wt_delete_work','wt_import','wt_change_pin',
                               'wt_register_device','wt_record','wt_lookup','wt_mark')
  loop
    execute format('revoke all on function %s from public, authenticated', f);
    execute format('grant execute on function %s to anon', f);
  end loop;
end $$;

notify pgrst, 'reload schema';
