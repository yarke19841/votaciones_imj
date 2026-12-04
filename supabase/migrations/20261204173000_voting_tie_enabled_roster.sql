alter table public.voting_rounds drop constraint voting_rounds_attendance_policy_check;
alter table public.voting_rounds add constraint voting_rounds_attendance_policy_check check (
  attendance_policy in ('origin','new','either') or (round_kind='tie' and attendance_policy='waived')
);

CREATE OR REPLACE FUNCTION voting_private.access_state(target_identity uuid, target_round uuid)
 RETURNS text
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare r public.voting_rounds%rowtype;
begin
  select * into r from public.voting_rounds where id=target_round;
  if r.id is null then return 'waiting'; end if;
  if r.round_kind='tie' and r.attendance_policy='waived' then
    if exists(select 1 from voting_private.eligibility e where e.identity_id=target_identity and e.election_id=r.election_id and e.enabled) then return null; end if;
    return 'not_enabled';
  end if;
  if r.round_kind<>'tie' and not exists(select 1 from voting_private.eligibility e where e.identity_id=target_identity and e.election_id=r.election_id and e.enabled) then return 'not_enabled'; end if;
  if r.round_kind='tie' and not exists(select 1 from voting_private.participation p where p.identity_id=target_identity and p.round_id=r.origin_round_id) then return 'not_in_tie_electorate'; end if;
  if not (case r.attendance_policy
    when 'origin' then exists(select 1 from voting_private.attendance a where a.identity_id=target_identity and a.round_id=r.origin_round_id)
    when 'either' then exists(select 1 from voting_private.attendance a where a.identity_id=target_identity and a.round_id in(r.id,r.origin_round_id))
    else exists(select 1 from voting_private.attendance a where a.identity_id=target_identity and a.round_id=r.id) end) then return 'attendance_required'; end if;
  return null;
end;
$function$;

CREATE OR REPLACE FUNCTION public.voting_admin_create_tie_round(p_origin_round_id uuid, p_attendance_policy text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare origin public.voting_rounds%rowtype; rid uuid; next_no int; g text; slots int; cutoff int; above_count int; tied_count int;
  male_pending int:=0; female_pending int:=0; tied_ids uuid[]:='{}'::uuid[];
begin
  if not voting_private.is_admin() then raise exception 'Solo Administración' using errcode='42501'; end if;
  select * into origin from public.voting_rounds where id=p_origin_round_id and status='closed';
  if origin.id is null then raise exception 'La ronda origen debe estar cerrada'; end if;
  foreach g in array array['M','F'] loop
    slots:=case when g='M' then origin.male_slots else origin.female_slots end;
    if slots>0 then
      select x.vote_count into cutoff from (
        select coalesce(t.vote_count,0) vote_count
        from public.voting_round_candidates rc join public.voting_candidates c on c.id=rc.candidate_id
        left join public.voting_tallies t on t.round_id=rc.round_id and t.candidate_id=rc.candidate_id
        where rc.round_id=origin.id and c.gender=g order by coalesce(t.vote_count,0) desc,c.id limit 1 offset slots-1
      ) x;
      if cutoff is not null then
        select count(*) filter(where coalesce(t.vote_count,0)>cutoff),count(*) filter(where coalesce(t.vote_count,0)=cutoff)
          into above_count,tied_count from public.voting_round_candidates rc join public.voting_candidates c on c.id=rc.candidate_id
          left join public.voting_tallies t on t.round_id=rc.round_id and t.candidate_id=rc.candidate_id
          where rc.round_id=origin.id and c.gender=g;
        if tied_count > slots-above_count then
          tied_ids:=tied_ids || array(select c.id from public.voting_round_candidates rc join public.voting_candidates c on c.id=rc.candidate_id
            left join public.voting_tallies t on t.round_id=rc.round_id and t.candidate_id=rc.candidate_id
            where rc.round_id=origin.id and c.gender=g and coalesce(t.vote_count,0)=cutoff);
          if g='M' then male_pending:=slots-above_count; else female_pending:=slots-above_count; end if;
        end if;
      end if;
    end if;
  end loop;
  if cardinality(tied_ids)=0 then raise exception 'No hay empate en el corte de cupos'; end if;
  select coalesce(max(round_number),0)+1 into next_no from public.voting_rounds where election_id=origin.election_id and round_kind='tie';
  insert into public.voting_rounds(election_id,round_kind,round_number,origin_round_id,attendance_policy,male_slots,female_slots,created_by)
    values(origin.election_id,'tie',next_no,origin.id,'waived',male_pending,female_pending,auth.uid()) returning id into rid;
  insert into public.voting_round_candidates(round_id,candidate_id) select rid,x from unnest(tied_ids) x;
  insert into voting_private.audit_log(actor_id,action,entity_type,entity_id,detail)
    values(auth.uid(),'create_tie','round',rid::text,jsonb_build_object('origin_round_id',origin.id,'male_slots',male_pending,'female_slots',female_pending));
  return jsonb_build_object('ok',true,'round_id',rid,'candidate_count',cardinality(tied_ids),'male_slots',male_pending,'female_slots',female_pending);
end;
$function$;

CREATE OR REPLACE FUNCTION public.voting_enter(p_cedula text, p_latitude double precision, p_longitude double precision)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare ident voting_private.identities%rowtype; rnd public.voting_rounds%rowtype; elect public.voting_elections%rowtype;
  tok uuid; loc text; already boolean; allowed_attendance boolean;
begin
  if length(regexp_replace(coalesce(p_cedula,''),'[^0-9A-Za-z]','','g')) < 5 then
    return jsonb_build_object('state','not_found');
  end if;
  select * into ident from voting_private.identities where cedula_hash=voting_private.cedula_hash(p_cedula);
  if ident.id is null then return jsonb_build_object('state','not_found'); end if;
  select * into rnd from public.voting_rounds where status in ('open','checkin') order by (status='open') desc limit 1;
  if rnd.id is null then return jsonb_build_object('state','waiting','reason','no_active_round','attended',false,'enabled',false); end if;
  select * into elect from public.voting_elections where id=rnd.election_id;
  loc := voting_private.location_allowed(ident.id,rnd.id,p_latitude,p_longitude);
  if loc is null then return jsonb_build_object('state','location_denied'); end if;
  if loc='gps' and rnd.attendance_policy<>'waived' then
    insert into voting_private.attendance(round_id,identity_id,latitude,longitude,source)
      values(rnd.id,ident.id,p_latitude,p_longitude,loc) on conflict do nothing;
  end if;
  -- Arrival is independent of eligibility; registering it never enables a voter.
  loc := voting_private.access_state(ident.id,rnd.id);

  tok := gen_random_uuid();
  insert into voting_private.sessions(token_hash,identity_id,election_id,round_id,expires_at)
    values(voting_private.cedula_hash(tok::text),ident.id,elect.id,rnd.id,now()+interval '4 hours');
  if loc is not null then return jsonb_build_object('state','waiting','reason',loc,'attended',exists(select 1 from voting_private.attendance a where a.identity_id=ident.id and a.round_id=rnd.id),'enabled',loc not in ('not_enabled','not_in_tie_electorate'),'attendance_registered',exists(select 1 from voting_private.attendance a where a.identity_id=ident.id and a.round_id=rnd.id),'token',tok,'round_id',rnd.id,'round_kind',rnd.round_kind,'year',elect.election_year,'title',elect.title); end if;
  if rnd.status='checkin' then
    return jsonb_build_object('state','waiting','attended',true,'enabled',true,'attendance_registered',true,'token',tok,'round_id',rnd.id,'round_kind',rnd.round_kind,
      'year',elect.election_year,'title',elect.title);
  end if;
  select exists(select 1 from voting_private.participation p where p.round_id=rnd.id and p.identity_id=ident.id) into already;
  return jsonb_build_object('state',case when already then 'already_voted' else 'ready' end,'token',tok,
    'attended',true,'enabled',true,'round_id',rnd.id,'round_kind',rnd.round_kind,'year',elect.election_year,'title',elect.title);
end;
$function$;

CREATE OR REPLACE FUNCTION public.voting_staff_pending(p_round_id uuid)
 RETURNS TABLE(person_id bigint, full_name text, cedula_last4 text, attended boolean, voted boolean)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if auth.uid() is null then raise exception 'Autenticación requerida' using errcode='42501'; end if;
  return query select scoped.person_id,p.full_name,i.cedula_last4,
    (case r.attendance_policy
      when 'origin' then exists(select 1 from voting_private.attendance a where a.round_id=r.origin_round_id and a.identity_id=i.id)
      when 'either' then exists(select 1 from voting_private.attendance a where a.round_id in(r.id,r.origin_round_id) and a.identity_id=i.id)
      else exists(select 1 from voting_private.attendance a where a.round_id=r.id and a.identity_id=i.id) end),
    false
    from voting_private.eligibility e join voting_private.identities i on i.id=e.identity_id
    join public.voting_rounds r on r.election_id=e.election_id and r.id=p_round_id
    join lateral (select min(ip.person_id) person_id from voting_private.identity_people ip
      where ip.identity_id=i.id and voting_private.identity_in_actor_scope(ip.person_id)) scoped on scoped.person_id is not null
    join public.people p on p.id=scoped.person_id
    where (e.enabled or (r.round_kind='tie' and r.attendance_policy<>'waived'))
      and not exists(select 1 from voting_private.participation v where v.round_id=r.id and v.identity_id=i.id)
      and (r.round_kind<>'tie' or r.attendance_policy='waived' or exists(select 1 from voting_private.participation v where v.round_id=r.origin_round_id and v.identity_id=i.id))
    order by p.full_name;
end;
$function$;

update public.voting_rounds r set attendance_policy='waived'
from public.voting_elections e
where r.election_id=e.id and e.election_year=2026 and r.round_kind='tie' and r.status in ('draft','checkin');
