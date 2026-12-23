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
alter table dojang.notices enable row level security;
alter table dojang.notice_items enable row level security;
alter table dojang.notice_checks enable row level security;
revoke all on dojang.notices, dojang.notice_items, dojang.notice_checks from public, anon, authenticated;

create or replace function dojang.notices_json(p_today date) returns jsonb language sql stable set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object('id',n.id,'body',n.body,'daily',n.daily,'by',n.by_name,'at',(extract(epoch from n.updated_at)*1000)::bigint,
    'items',(select coalesce(jsonb_agg(jsonb_build_object('id',i.id,'label',i.label,'done',c.item_id is not null,'by',c.by_name,'at',(extract(epoch from c.at)*1000)::bigint) order by i.pos),'[]')
      from dojang.notice_items i left join dojang.notice_checks c on c.item_id = i.id and c.day = case when n.daily then p_today else '1970-01-01'::date end
      where i.notice_id = n.id)) order by n.created_at desc),'[]') from dojang.notices n $$;
revoke all on function dojang.notices_json(date) from public, anon, authenticated;

-- p_id 가 비어 있으면 새 공지. 할 일은 글이 같으면 체크를 그대로 둡니다.
create or replace function public.att_notice_save(p_token text, p_id uuid, p_body text, p_items jsonb, p_daily boolean) returns void
language plpgsql security definer set search_path = '' as $$
declare v_nick text; v_id uuid := p_id; v_body text := trim(coalesce(p_body,''));
begin
  v_nick := dojang.auth(p_token);
  if jsonb_array_length(p_items) > 50 then raise exception 'too_many'; end if;
  if v_id is null then
    insert into dojang.notices(body,daily,by_name) values (v_body,p_daily,v_nick) returning id into v_id;
  else
    update dojang.notices set body = v_body, daily = p_daily, by_name = v_nick, updated_at = now() where id = v_id;
    if not found then raise exception 'no_notice'; end if;
  end if;
  delete from dojang.notice_items where notice_id = v_id and label not in (select left(trim(x),100) from jsonb_array_elements_text(p_items) x);
  insert into dojang.notice_items(notice_id,label,pos)
    select v_id, l, min(o) from (select left(trim(x),100) l, o from jsonb_array_elements_text(p_items) with ordinality t(x,o)) q where l <> '' group by l
    on conflict (notice_id,label) do update set pos = excluded.pos;
  perform dojang.bump();
end $$;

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

revoke all on function public.att_notice_save(text,uuid,text,jsonb,boolean), public.att_notice_delete(text,uuid), public.att_notice_check(text,uuid,boolean) from public, anon, authenticated;
grant execute on function public.att_notice_save(text,uuid,text,jsonb,boolean), public.att_notice_delete(text,uuid), public.att_notice_check(text,uuid,boolean) to anon, authenticated;

create or replace function public.att_state(p_token text, p_day date, p_rev bigint) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare c dojang.config; v_nick text; v_today date := (now() at time zone 'Asia/Seoul')::date;
begin
  v_nick := dojang.auth(p_token);
  select * into c from dojang.config where id = 1;
  if c.rev = p_rev then return jsonb_build_object('rev', c.rev); end if;
  return jsonb_build_object('rev', c.rev, 'nick', v_nick,
    'settings', jsonb_build_object('slots', c.slots, 'early', c.early),
    'students', (select coalesce(jsonb_agg(jsonb_build_object('id',id,'no',no,'name',name,'birth',birth,'usual',usual,'off',st.off,'lastSlot',coalesce(l.slot,''))),'[]')
      from dojang.students st left join lateral (select k.slot from dojang.checks k where k.student_id = st.id and k.t <> '' order by k.day desc limit 1) l on true),
    'notices', dojang.notices_json(v_today),
    'checks', coalesce(dojang.checks_json(p_day, p_day)->(p_day::text), '{}'),
    -- 수업한 날(누군가 출석한 날) 기준 3일 이상 연속으로 안 온 원생, 최근 60일
    'streaks', (
      with cd as (select distinct day from dojang.checks where t <> '' and day < v_today and day >= v_today - 60),
      s as (select st.id, count(cd.day) n, min(cd.day) f from dojang.students st join cd
              on cd.day >= (st.created_at at time zone 'Asia/Seoul')::date
             and cd.day > coalesce((select max(k.day) from dojang.checks k where k.student_id = st.id and k.t <> '' and k.day < v_today), '-infinity')
             and not dojang.is_off(st.off, cd.day)
            group by st.id)
      select coalesce(jsonb_agg(jsonb_build_object('id',id,'n',n,'from',f) order by n desc),'[]') from s where n >= 3));
end $$;
notify pgrst, 'reload schema';
