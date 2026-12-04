CREATE OR REPLACE FUNCTION public.voting_submit(p_token uuid, p_candidate_ids uuid[], p_latitude double precision, p_longitude double precision)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare ses voting_private.sessions%rowtype; rnd public.voting_rounds%rowtype; loc text; m int; f int; total int; distinct_total int;
begin
  select * into ses from voting_private.sessions where token_hash=voting_private.cedula_hash(p_token::text) and expires_at>now() for update;
  if ses.token_hash is null then return jsonb_build_object('state','session_expired'); end if;
  select * into rnd from public.voting_rounds where election_id=ses.election_id and id=ses.round_id and status='open' limit 1 for update;
  if rnd.id is null then return jsonb_build_object('state',case when exists(select 1 from public.voting_rounds where id=ses.round_id and status='closed') then 'closed' else 'waiting' end); end if;
  loc := voting_private.access_state(ses.identity_id,rnd.id);
  if loc is not null then return jsonb_build_object('state',loc); end if;
  loc := voting_private.location_allowed(ses.identity_id,rnd.id,p_latitude,p_longitude);
  if loc is null then return jsonb_build_object('state','location_denied'); end if;
  if exists(select 1 from voting_private.participation p where p.round_id=rnd.id and p.identity_id=ses.identity_id) then
    return jsonb_build_object('state','already_voted'); end if;
  select count(*),count(distinct x) into total,distinct_total from unnest(coalesce(p_candidate_ids,'{}'::uuid[])) x;
  if total<>distinct_total or total<>rnd.male_slots+rnd.female_slots then return jsonb_build_object('state','invalid_quota'); end if;
  select count(*) filter(where c.gender='M'),count(*) filter(where c.gender='F') into m,f
    from unnest(p_candidate_ids) x join public.voting_round_candidates rc on rc.round_id=rnd.id and rc.candidate_id=x
    join public.voting_candidates c on c.id=x and c.active;
  if m<>rnd.male_slots or f<>rnd.female_slots then return jsonb_build_object('state','invalid_quota'); end if;
  insert into voting_private.participation(round_id,identity_id) values(rnd.id,ses.identity_id);
  insert into public.voting_tallies(round_id,candidate_id,vote_count)
    select rnd.id,x,1 from unnest(p_candidate_ids) x
    on conflict(round_id,candidate_id) do update set vote_count=public.voting_tallies.vote_count+1;

  return jsonb_build_object('state','accepted');
end;
$function$;

create function public.voting_resume_tie(p_token uuid, p_latitude double precision, p_longitude double precision)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  prior voting_private.sessions%rowtype;
  next_round uuid;
  next_token uuid;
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
  if voting_private.access_state(prior.identity_id,next_round) is not null then
    return jsonb_build_object('state','not_enabled');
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
$$;

revoke all on function public.voting_resume_tie(uuid,double precision,double precision) from public;
grant execute on function public.voting_resume_tie(uuid,double precision,double precision) to anon, authenticated;
