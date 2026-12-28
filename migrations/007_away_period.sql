-- 결석 기간: [{"f":"2026-12-28","t":"2027-01-05","r":"여행"}]. 기록이 없는 수업일에 결석으로 보이고, 연속 결석 알림에서는 뺍니다.
alter table dojang.students add column if not exists away jsonb not null default '[]';
create or replace function dojang.is_away(p_away jsonb, p_day date) returns boolean language sql immutable set search_path = '' as $$
  select exists (select 1 from jsonb_array_elements(p_away) e where p_day between (e->>'f')::date and (e->>'t')::date) $$;
revoke all on function dojang.is_away(jsonb, date) from public, anon, authenticated;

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
