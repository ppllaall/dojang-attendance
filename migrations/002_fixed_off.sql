-- 고정결석: 원생마다 매주 안 오는 요일. off = [{"f":"시작일","d":"요일 숫자(0=일 … 6=토)"}], 바꾼 날부터 적용되고 지난 날은 그대로입니다.
alter table dojang.students add column if not exists off jsonb not null default '[]';

create or replace function dojang.is_off(p_off jsonb, p_day date) returns boolean language sql immutable set search_path = '' as $$
  select coalesce((select strpos(e->>'d', extract(dow from p_day)::int::text) > 0 from jsonb_array_elements(p_off) e
    where (e->>'f')::date <= p_day order by (e->>'f')::date desc limit 1), false) $$;
revoke all on function dojang.is_off(jsonb, date) from public, anon, authenticated;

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
    birth = coalesce(p_patch->>'birth', birth), usual = coalesce(left(p_patch->>'usual',20), usual) where id = p_id;
  perform dojang.bump();
end $$;
