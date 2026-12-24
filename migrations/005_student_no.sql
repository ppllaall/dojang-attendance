-- 설정 탭에서 출석번호를 적고 고칩니다. 숫자만, 다른 원생과 겹치지 않게.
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
  if p_patch ? 'no' then
    if (p_patch->>'no') !~ '^[0-9]{0,10}$' then raise exception 'bad_no'; end if;
    if p_patch->>'no' <> '' and exists (select 1 from dojang.students where no = p_patch->>'no' and id <> p_id) then raise exception 'dup_no'; end if;
    update dojang.students set no = p_patch->>'no' where id = p_id;
  end if;
  update dojang.students set name = coalesce(nullif(left(trim(p_patch->>'name'),40),''), name),
    birth = coalesce(p_patch->>'birth', birth), byear = case when p_patch ? 'year' then (p_patch->>'year')::smallint else byear end, usual = coalesce(left(p_patch->>'usual',20), usual) where id = p_id;
  perform dojang.bump();
end $$;
