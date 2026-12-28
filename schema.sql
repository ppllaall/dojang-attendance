-- 도장 직원 출석부: 서버 설정 (Supabase SQL Editor 또는 마이그레이션으로 한 번 실행)
-- 표는 모두 비공개 스키마(dojang)에 두고, 앱은 아래 public.att_* 함수로만 접근합니다.
-- 모든 함수는 비밀번호로 받은 로그인 토큰을 확인합니다.
create extension if not exists pgcrypto with schema extensions;
create schema if not exists dojang;
revoke all on schema dojang from public, anon, authenticated;

create table if not exists dojang.config(
  id int primary key default 1 check (id = 1),
  pw_hash text,
  slots jsonb not null default '[{"name": "1부", "start": "13:20"}, {"name": "2부", "start": "14:10"}, {"name": "3부", "start": "15:00"}, {"name": "4부", "start": "16:00"}, {"name": "5부", "start": "16:50"}, {"name": "유치부", "start": "16:50"}, {"name": "K-TOP 줄넘기", "start": "17:40"}, {"name": "6부", "start": "17:40"}, {"name": "국기원반", "start": "18:30"}, {"name": "전문반", "start": "18:30"}, {"name": "성인부", "start": "19:20"}, {"name": "중고등부", "start": "20:10"}]',
  early int not null default 20,
  rev bigint not null default 1);
insert into dojang.config(id) values (1) on conflict do nothing;

create table if not exists dojang.students(
  id text primary key,
  no text not null default '',
  name text not null check (length(name) between 1 and 40),
  birth text not null default '' check (birth ~ '^(\d\d-\d\d)?$'),
  usual text not null default '',
  created_at timestamptz not null default now());

create table if not exists dojang.checks(
  day date not null,
  student_id text not null,
  t text not null default '' check (t ~ '^([0-2]\d:[0-5]\d)?$'),
  slot text not null default '',
  absent boolean not null default false,
  reason text not null default '',
  name text not null default '',
  by_name text not null default '',
  at timestamptz not null default now(),
  primary key(day, student_id));

create index if not exists checks_last on dojang.checks(student_id, day desc) where t <> '';

create table if not exists dojang.sessions(
  token_hash text primary key,
  nick text not null default '',
  created_at timestamptz not null default now(),
  last_used timestamptz not null default now());

create table if not exists dojang.login_fails(ip text not null, at timestamptz not null default now());
create index if not exists login_fails_at on dojang.login_fails(at);

alter table dojang.config enable row level security;
alter table dojang.students enable row level security;
alter table dojang.checks enable row level security;
alter table dojang.sessions enable row level security;
alter table dojang.login_fails enable row level security;

-- 고정결석: 원생마다 매주 안 오는 요일. off = [{"f":"시작일","d":"요일 숫자(0=일 … 6=토)"}], 바꾼 날부터 적용되고 지난 날은 그대로입니다.
alter table dojang.students add column if not exists off jsonb not null default '[]';

create or replace function dojang.is_off(p_off jsonb, p_day date) returns boolean language sql immutable set search_path = '' as $$
  select coalesce((select strpos(e->>'d', extract(dow from p_day)::int::text) > 0 from jsonb_array_elements(p_off) e
    where (e->>'f')::date <= p_day order by (e->>'f')::date desc limit 1), false) $$;
revoke all on function dojang.is_off(jsonb, date) from public, anon, authenticated;

-- 결석 기간: [{"f":"2026-12-28","t":"2027-01-05","r":"여행"}]. 기록이 없는 수업일에 결석으로 보이고, 연속 결석 알림에서는 뺍니다.
alter table dojang.students add column if not exists away jsonb not null default '[]';
create or replace function dojang.is_away(p_away jsonb, p_day date) returns boolean language sql immutable set search_path = '' as $$
  select exists (select 1 from jsonb_array_elements(p_away) e where p_day between (e->>'f')::date and (e->>'t')::date) $$;
revoke all on function dojang.is_away(jsonb, date) from public, anon, authenticated;

-- 태어난 해: 학년순 보기와 유치부/초등부 구분에 씁니다.
alter table dojang.students add column if not exists byear smallint check (byear between 1920 and 2100);

-- ---------- 내부 함수 ----------
create or replace function dojang.hash_token(p text) returns text language sql immutable set search_path = '' as
$$ select encode(sha256(convert_to(coalesce(p,''),'UTF8')),'hex') $$;

create or replace function dojang.auth(p_token text) returns text language plpgsql set search_path = '' as $$
declare s dojang.sessions;
begin
  select * into s from dojang.sessions where token_hash = dojang.hash_token(p_token) and last_used > now() - interval '180 days';
  if not found then raise exception 'login_required' using errcode = 'P0001'; end if;
  if s.last_used < now() - interval '1 day' then update dojang.sessions set last_used = now() where token_hash = s.token_hash; end if;
  return s.nick;
end $$;

create or replace function dojang.bump() returns void language sql set search_path = '' as
$$ update dojang.config set rev = rev + 1 where id = 1 $$;

-- 틀린 비밀번호: 같은 곳에서 15분에 10번, 전체 1시간에 100번까지
create or replace function dojang.blocked(p_ip text) returns boolean language sql set search_path = '' as $$
  select (select count(*) from dojang.login_fails where ip = p_ip and at > now() - interval '15 minutes') >= 10
      or (select count(*) from dojang.login_fails where at > now() - interval '1 hour') >= 100 $$;

create or replace function dojang.client_ip() returns text language plpgsql stable set search_path = '' as $$
declare h jsonb := coalesce(nullif(current_setting('request.headers', true),''),'{}')::jsonb;
begin return coalesce(h->>'cf-connecting-ip', h->>'x-forwarded-for', 'unknown'); end $$;

-- ---------- 앱이 부르는 함수 ----------
create or replace function public.att_login(p_password text, p_nick text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare h text; v_ip text := dojang.client_ip(); tok text;
begin
  perform pg_advisory_xact_lock(7340101);
  delete from dojang.login_fails where at < now() - interval '1 day';
  delete from dojang.sessions where last_used < now() - interval '180 days';
  if dojang.blocked(v_ip) then return '{"ok":false,"why":"blocked"}'; end if;
  select pw_hash into h from dojang.config where id = 1;
  if h is null then return '{"ok":false,"why":"not_ready"}'; end if;
  if h <> extensions.crypt(coalesce(p_password,''), h) then
    insert into dojang.login_fails(ip) values (v_ip);
    return '{"ok":false,"why":"wrong"}';
  end if;
  tok := encode(extensions.gen_random_bytes(32),'hex');
  insert into dojang.sessions(token_hash, nick) values (dojang.hash_token(tok), left(trim(coalesce(p_nick,'')),12));
  return jsonb_build_object('ok', true, 'token', tok);
end $$;

create or replace function public.att_logout(p_token text) returns void
language sql security definer set search_path = '' as
$$ delete from dojang.sessions where token_hash = dojang.hash_token(p_token) $$;

-- 비밀번호 바꾸기: 다른 모든 기기는 로그아웃
create or replace function public.att_password(p_token text, p_old text, p_new text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare h text; v_ip text := dojang.client_ip();
begin
  perform dojang.auth(p_token);
  perform pg_advisory_xact_lock(7340101);
  if dojang.blocked(v_ip) then return '{"ok":false,"why":"blocked"}'; end if;
  select pw_hash into h from dojang.config where id = 1;
  if h <> extensions.crypt(coalesce(p_old,''), h) then
    insert into dojang.login_fails(ip) values (v_ip);
    return '{"ok":false,"why":"wrong"}';
  end if;
  if length(coalesce(p_new,'')) < 8 or octet_length(p_new) > 72 then return '{"ok":false,"why":"short"}'; end if;
  update dojang.config set pw_hash = extensions.crypt(p_new, extensions.gen_salt('bf',10)) where id = 1;
  delete from dojang.sessions where token_hash <> dojang.hash_token(p_token);
  return '{"ok":true}';
end $$;

create or replace function dojang.checks_json(p_from date, p_to date) returns jsonb language sql stable set search_path = '' as $$
  select coalesce(jsonb_object_agg(d, c), '{}') from (
    select day::text d, jsonb_object_agg(student_id, jsonb_build_object('t',t,'slot',slot,'absent',absent,'reason',reason,'name',name,'by',by_name,'at',(extract(epoch from at)*1000)::bigint)) c
    from dojang.checks where day between p_from and p_to group by day) x $$;

-- 바뀐 것이 없으면 rev만 돌려줍니다 (몇 초마다 확인용)
create or replace function public.att_state(p_token text, p_day date, p_rev bigint) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare c dojang.config; v_nick text; v_today date := (now() at time zone 'Asia/Seoul')::date;
begin
  v_nick := dojang.auth(p_token);
  select * into c from dojang.config where id = 1;
  if c.rev = p_rev then return jsonb_build_object('rev', c.rev); end if;
  return jsonb_build_object('rev', c.rev, 'nick', v_nick,
    'settings', jsonb_build_object('slots', c.slots, 'early', c.early),
    'students', (select coalesce(jsonb_agg(jsonb_build_object('id',id,'no',no,'name',name,'birth',birth,'year',byear,'usual',usual,'off',st.off,'away',st.away,'lastSlot',coalesce(l.slot,''))),'[]')
      from dojang.students st left join lateral (select k.slot from dojang.checks k where k.student_id = st.id and k.t <> '' order by k.day desc limit 1) l on true),
    'notices', dojang.notices_json(p_day),
    'checks', coalesce(dojang.checks_json(p_day, p_day)->(p_day::text), '{}'),
    -- 수업한 날(누군가 출석한 날) 기준 3일 이상 연속으로 안 온 원생, 최근 60일
    'streaks', (
      with cd as (select distinct day from dojang.checks where t <> '' and day < v_today and day >= v_today - 60),
      s as (select st.id, count(cd.day) n, min(cd.day) f from dojang.students st join cd
              on cd.day >= (st.created_at at time zone 'Asia/Seoul')::date
             and cd.day > coalesce((select max(k.day) from dojang.checks k where k.student_id = st.id and k.t <> '' and k.day < v_today), '-infinity')
             and not dojang.is_off(st.off, cd.day)
             and not dojang.is_away(st.away, cd.day)
            group by st.id)
      select coalesce(jsonb_agg(jsonb_build_object('id',id,'n',n,'from',f) order by n desc),'[]') from s where n >= 3));
end $$;

create or replace function public.att_month(p_token text, p_month date) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare a date := date_trunc('month', p_month)::date;
begin
  perform dojang.auth(p_token);
  return dojang.checks_json(a, (a + interval '1 month - 1 day')::date);
end $$;

-- p_val 이 비어 있으면 기록을 지웁니다
create or replace function public.att_check(p_token text, p_day date, p_student text, p_val jsonb) returns void
language plpgsql security definer set search_path = '' as $$
declare v_nick text; v_t text := coalesce(p_val->>'t',''); v_slot text := left(coalesce(p_val->>'slot',''),20); v_abs boolean := coalesce((p_val->>'absent')::boolean,false); v_name text;
begin
  v_nick := dojang.auth(p_token);
  select name into v_name from dojang.students where id = p_student;
  if v_name is null then select name into v_name from dojang.checks where student_id = p_student limit 1; end if;
  if v_name is null then raise exception 'no_student'; end if;
  if v_t = '' and not v_abs then
    delete from dojang.checks where day = p_day and student_id = p_student;
  else
    insert into dojang.checks(day,student_id,t,slot,absent,reason,name,by_name)
    values (p_day,p_student,v_t,case when v_t='' then '' else v_slot end,v_t='',left(coalesce(p_val->>'reason',''),40),v_name,v_nick)
    on conflict (day,student_id) do update set t=excluded.t,slot=excluded.slot,absent=excluded.absent,reason=excluded.reason,name=excluded.name,by_name=excluded.by_name,at=now();
  end if;
  perform dojang.bump();
end $$;

create or replace function public.att_students_add(p_token text, p_rows jsonb) returns int
language plpgsql security definer set search_path = '' as $$
declare n int;
begin
  perform dojang.auth(p_token);
  if jsonb_array_length(p_rows) > 500 then raise exception 'too_many'; end if;
  insert into dojang.students(id,name,birth,byear)
    select 's'||replace(gen_random_uuid()::text,'-',''), r.name, coalesce(r.birth,''), r.byear
    from (select distinct on (left(trim(x->>'name'),40)) left(trim(x->>'name'),40) as name, x->>'birth' as birth, (x->>'year')::smallint as byear from jsonb_array_elements(p_rows) x) r
    where r.name <> '' and not exists (select 1 from dojang.students s where s.name = r.name);
  get diagnostics n = row_count;
  perform dojang.bump();
  return n;
end $$;

create or replace function public.att_student_update(p_token text, p_id text, p_patch jsonb) returns void
language plpgsql security definer set search_path = '' as $$
declare v_today date := (now() at time zone 'Asia/Seoul')::date;
begin
  perform dojang.auth(p_token);
  if p_patch ? 'off' then
    if (p_patch->>'off') !~ '^[0-6]{0,7}$' then raise exception 'bad_off'; end if;
    update dojang.students set off = (select coalesce(jsonb_agg(e),'[]') from jsonb_array_elements(off) e where (e->>'f')::date < v_today)
      || jsonb_build_array(jsonb_build_object('f', v_today, 'd', p_patch->>'off')) where id = p_id;
  end if;
  if p_patch ? 'away' then
    if jsonb_typeof(p_patch->'away') <> 'array' or jsonb_array_length(p_patch->'away') > 60 then raise exception 'bad_away'; end if;
    if exists (select 1 from jsonb_array_elements(p_patch->'away') e where coalesce(e->>'f','') !~ '^\d{4}-\d\d-\d\d$' or coalesce(e->>'t','') !~ '^\d{4}-\d\d-\d\d$') then raise exception 'bad_away'; end if;
    if exists (select 1 from jsonb_array_elements(p_patch->'away') e where (e->>'t')::date < (e->>'f')::date) then raise exception 'bad_away'; end if;
    update dojang.students set away = (select coalesce(jsonb_agg(jsonb_build_object('f',e->>'f','t',e->>'t','r',left(coalesce(e->>'r',''),40)) order by e->>'f', e->>'t'),'[]') from jsonb_array_elements(p_patch->'away') e) where id = p_id;
  end if;
  if p_patch ? 'no' then
    if (p_patch->>'no') !~ '^[0-9]{0,10}$' then raise exception 'bad_no'; end if;
    if p_patch->>'no' <> '' and exists (select 1 from dojang.students where no = p_patch->>'no' and id <> p_id) then raise exception 'dup_no'; end if;
    update dojang.students set no = p_patch->>'no' where id = p_id;
  end if;
  update dojang.students set name = coalesce(nullif(left(trim(p_patch->>'name'),40),''), name),
    birth = coalesce(p_patch->>'birth', birth), byear = case when p_patch ? 'year' then (p_patch->>'year')::smallint else byear end, usual = coalesce(left(p_patch->>'usual',20), usual) where id = p_id;
  perform dojang.bump();
end $$;

create or replace function public.att_student_delete(p_token text, p_id text) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform dojang.auth(p_token);
  delete from dojang.students where id = p_id;
  perform dojang.bump();
end $$;

create or replace function public.att_settings(p_token text, p_slots jsonb, p_early int) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform dojang.auth(p_token);
  if jsonb_typeof(p_slots) <> 'array' or jsonb_array_length(p_slots) not between 1 and 12 then raise exception 'bad_slots'; end if;
  update dojang.config set slots = p_slots, early = greatest(0, least(60, p_early)) where id = 1;
  perform dojang.bump();
end $$;

create or replace function public.att_nick(p_token text, p_nick text) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform dojang.auth(p_token);
  update dojang.sessions set nick = left(trim(coalesce(p_nick,'')),12) where token_hash = dojang.hash_token(p_token);
end $$;

-- ---------- 공지사항 ----------
-- 공지사항과 그 안의 체크리스트. daily 이면 체크가 매일 새로 시작하고, 아니면 day 는 '1970-01-01' 한 줄만 씁니다.
create table if not exists dojang.notices(
  id uuid primary key default gen_random_uuid(),
  body text not null check (length(body) between 1 and 2000),
  daily boolean not null default false,
  by_name text not null default '',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now());
create table if not exists dojang.notice_items(
  id uuid primary key default gen_random_uuid(),
  notice_id uuid not null references dojang.notices(id) on delete cascade,
  label text not null check (length(label) between 1 and 100),
  pos int not null default 0,
  unique(notice_id, label));
create table if not exists dojang.notice_checks(
  item_id uuid not null references dojang.notice_items(id) on delete cascade,
  day date not null,
  by_name text not null default '',
  at timestamptz not null default now(),
  primary key(item_id, day));
-- day: 공지가 나오는 날. daily 이면 그날부터 매일 나옵니다.
alter table dojang.notices add column if not exists day date;
update dojang.notices set day = (created_at at time zone 'Asia/Seoul')::date where day is null;
alter table dojang.notices alter column day set default (now() at time zone 'Asia/Seoul')::date, alter column day set not null;
alter table dojang.notices enable row level security;
alter table dojang.notice_items enable row level security;
alter table dojang.notice_checks enable row level security;
revoke all on dojang.notices, dojang.notice_items, dojang.notice_checks from public, anon, authenticated;

create or replace function dojang.notices_json(p_today date) returns jsonb language sql stable set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object('id',n.id,'body',n.body,'daily',n.daily,'by',n.by_name,'at',(extract(epoch from n.updated_at)*1000)::bigint,
    'items',(select coalesce(jsonb_agg(jsonb_build_object('id',i.id,'label',i.label,'done',c.item_id is not null,'by',c.by_name,'at',(extract(epoch from c.at)*1000)::bigint) order by i.pos),'[]')
      from dojang.notice_items i left join dojang.notice_checks c on c.item_id = i.id and c.day = case when n.daily then p_today else '1970-01-01'::date end
      where i.notice_id = n.id)) order by n.created_at desc),'[]') from dojang.notices n
    where n.day = p_today or (n.daily and n.day <= p_today) $$;
revoke all on function dojang.notices_json(date) from public, anon, authenticated;

-- p_id 가 비어 있으면 새 공지. 할 일은 글이 같으면 체크를 그대로 둡니다.
create or replace function public.att_notice_save(p_token text, p_id uuid, p_body text, p_items jsonb, p_daily boolean, p_day date) returns void
language plpgsql security definer set search_path = '' as $$
declare v_nick text; v_id uuid := p_id; v_body text := trim(coalesce(p_body,''));
begin
  v_nick := dojang.auth(p_token);
  if jsonb_array_length(p_items) > 50 then raise exception 'too_many'; end if;
  if v_id is null then
    insert into dojang.notices(body,daily,by_name,day) values (v_body,p_daily,v_nick,coalesce(p_day,(now() at time zone 'Asia/Seoul')::date)) returning id into v_id;
  else
    update dojang.notices set body = v_body, daily = p_daily, day = case when p_daily then day else coalesce(p_day,day) end, by_name = v_nick, updated_at = now() where id = v_id;
    if not found then raise exception 'no_notice'; end if;
  end if;
  delete from dojang.notice_items where notice_id = v_id and label not in (select left(trim(x),100) from jsonb_array_elements_text(p_items) x);
  insert into dojang.notice_items(notice_id,label,pos)
    select v_id, l, min(o) from (select left(trim(x),100) l, o from jsonb_array_elements_text(p_items) with ordinality t(x,o)) q where l <> '' group by l
    on conflict (notice_id,label) do update set pos = excluded.pos;
  perform dojang.bump();
end $$;
-- 새로 고침 전의 화면이 부르는 옛 모양
create or replace function public.att_notice_save(p_token text, p_id uuid, p_body text, p_items jsonb, p_daily boolean) returns void
language sql security definer set search_path = '' as $$ select public.att_notice_save(p_token, p_id, p_body, p_items, p_daily, null::date) $$;

create or replace function public.att_notice_delete(p_token text, p_id uuid) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform dojang.auth(p_token);
  delete from dojang.notices where id = p_id;
  perform dojang.bump();
end $$;

create or replace function public.att_notice_check(p_token text, p_item uuid, p_on boolean) returns void
language plpgsql security definer set search_path = '' as $$
declare v_nick text; v_day date;
begin
  v_nick := dojang.auth(p_token);
  select case when n.daily then (now() at time zone 'Asia/Seoul')::date else '1970-01-01'::date end into v_day
    from dojang.notice_items i join dojang.notices n on n.id = i.notice_id where i.id = p_item;
  if v_day is null then raise exception 'no_item'; end if;
  if p_on then insert into dojang.notice_checks(item_id,day,by_name) values (p_item,v_day,v_nick) on conflict do nothing;
  else delete from dojang.notice_checks where item_id = p_item and day = v_day; end if;
  perform dojang.bump();
end $$;

revoke all on function public.att_notice_save(text,uuid,text,jsonb,boolean), public.att_notice_save(text,uuid,text,jsonb,boolean,date), public.att_notice_delete(text,uuid), public.att_notice_check(text,uuid,boolean) from public, anon, authenticated;
grant execute on function public.att_notice_save(text,uuid,text,jsonb,boolean), public.att_notice_save(text,uuid,text,jsonb,boolean,date), public.att_notice_delete(text,uuid), public.att_notice_check(text,uuid,boolean) to anon, authenticated;

-- ---------- 권한: 내부 함수는 막고 att_* 만 엽니다 ----------
revoke all on all functions in schema dojang from public, anon, authenticated;
revoke all on all tables in schema dojang from public, anon, authenticated;
do $$ declare f regprocedure; begin
  for f in select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname like 'att\_%' loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
    execute format('grant execute on function %s to anon, authenticated', f);
  end loop;
end $$;
notify pgrst, 'reload schema';
