-- 태어난 해: 학년순 보기와 유치부/초등부 구분에 씁니다.
alter table dojang.students add column if not exists byear smallint check (byear between 1920 and 2100);

create or replace function public.att_state(p_token text, p_day date, p_rev bigint) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare c dojang.config; v_nick text; v_today date := (now() at time zone 'Asia/Seoul')::date;
begin
  v_nick := dojang.auth(p_token);
  select * into c from dojang.config where id = 1;
  if c.rev = p_rev then return jsonb_build_object('rev', c.rev); end if;
  return jsonb_build_object('rev', c.rev, 'nick', v_nick,
    'settings', jsonb_build_object('slots', c.slots, 'early', c.early),
    'students', (select coalesce(jsonb_agg(jsonb_build_object('id',id,'no',no,'name',name,'birth',birth,'year',byear,'usual',usual,'off',st.off,'lastSlot',coalesce(l.slot,''))),'[]')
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
  update dojang.students set name = coalesce(nullif(left(trim(p_patch->>'name'),40),''), name),
    birth = coalesce(p_patch->>'birth', birth), byear = case when p_patch ? 'year' then (p_patch->>'year')::smallint else byear end, usual = coalesce(left(p_patch->>'usual',20), usual) where id = p_id;
  perform dojang.bump();
end $$;
