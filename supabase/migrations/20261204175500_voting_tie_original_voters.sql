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
    if exists (
      with recursive ancestors as (
        select o.id,o.origin_round_id from public.voting_rounds o where o.id=r.origin_round_id and o.election_id=r.election_id
        union
        select o.id,o.origin_round_id from public.voting_rounds o join ancestors a on a.origin_round_id=o.id
        where o.election_id=r.election_id
      )
      select 1 from ancestors a join voting_private.participation p on p.round_id=a.id
      where a.origin_round_id is null and p.identity_id=target_identity
    ) then return null; end if;
    return 'not_in_tie_electorate';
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
    where (e.enabled or r.round_kind='tie')
      and not exists(select 1 from voting_private.participation v where v.round_id=r.id and v.identity_id=i.id)
      and (r.round_kind<>'tie' or (r.attendance_policy='waived' and voting_private.access_state(i.id,r.id) is null) or (r.attendance_policy<>'waived' and exists(select 1 from voting_private.participation v where v.round_id=r.origin_round_id and v.identity_id=i.id)))
    order by p.full_name;
end;
$function$;

CREATE OR REPLACE FUNCTION public.voting_resume_tie(p_token uuid, p_latitude double precision, p_longitude double precision)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  prior voting_private.sessions%rowtype;
  next_round uuid;
  next_token uuid;
  access_error text;
  ballot jsonb;
begin
  select * into prior from voting_private.sessions
  where token_hash=voting_private.cedula_hash(p_token::text) and expires_at>now();
  if not found then return jsonb_build_object('state','session_expired'); end if;

  select r.id into next_round from public.voting_rounds r
  where r.election_id=prior.election_id and r.round_kind='tie' and r.attendance_policy='waived'
    and r.status='open' and r.id<>prior.round_id
    and exists(select 1 from public.voting_rounds old where old.id=prior.round_id and old.status='closed');
  if not found then return jsonb_build_object('state','waiting'); end if;
  access_error := voting_private.access_state(prior.identity_id,next_round);
  if access_error is not null then
    return jsonb_build_object('state',access_error);
  end if;
  if voting_private.location_allowed(prior.identity_id,next_round,p_latitude,p_longitude) is null then
    return jsonb_build_object('state','location_denied');
  end if;
  if exists(select 1 from voting_private.participation where round_id=next_round and identity_id=prior.identity_id) then
    return jsonb_build_object('state','already_voted');
  end if;

  next_token := gen_random_uuid();
  insert into voting_private.sessions(token_hash,identity_id,election_id,round_id,expires_at)
  values(voting_private.cedula_hash(next_token::text),prior.identity_id,prior.election_id,next_round,prior.expires_at);
  ballot := public.voting_ballot(next_token,p_latitude,p_longitude);
  if ballot->>'state'='ready' then return ballot || jsonb_build_object('token',next_token); end if;
  delete from voting_private.sessions where token_hash=voting_private.cedula_hash(next_token::text);
  return ballot;
end;
$function$;