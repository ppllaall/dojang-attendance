-- 공지는 쓴 날짜에만 나옵니다. '매일 보이기'(daily)는 그날부터 매일 나옵니다.
alter table dojang.notices add column if not exists day date;
update dojang.notices set day = (created_at at time zone 'Asia/Seoul')::date where day is null;
alter table dojang.notices alter column day set default (now() at time zone 'Asia/Seoul')::date, alter column day set not null;

create or replace function dojang.notices_json(p_today date) returns jsonb language sql stable set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object('id',n.id,'body',n.body,'daily',n.daily,'by',n.by_name,'at',(extract(epoch from n.updated_at)*1000)::bigint,
    'items',(select coalesce(jsonb_agg(jsonb_build_object('id',i.id,'label',i.label,'done',c.item_id is not null,'by',c.by_name,'at',(extract(epoch from c.at)*1000)::bigint) order by i.pos),'[]')
      from dojang.notice_items i left join dojang.notice_checks c on c.item_id = i.id and c.day = case when n.daily then p_today else '1970-01-01'::date end
      where i.notice_id = n.id)) order by n.created_at desc),'[]') from dojang.notices n
    where n.day = p_today or (n.daily and n.day <= p_today) $$;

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
    'notices', dojang.notices_json(p_day),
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
revoke all on function public.att_notice_save(text,uuid,text,jsonb,boolean), public.att_notice_save(text,uuid,text,jsonb,boolean,date) from public, anon, authenticated;
grant execute on function public.att_notice_save(text,uuid,text,jsonb,boolean), public.att_notice_save(text,uuid,text,jsonb,boolean,date) to anon, authenticated;
notify pgrst, 'reload schema';
