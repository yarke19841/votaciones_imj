create function public.voting_admin_bulk_enable_existing_roster(p_election_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  roster_member record;
  enabled_count integer := 0;
  review_count integer := 0;
  revoked_count integer := 0;
begin
  if not voting_private.is_admin() then
    raise exception 'Solo Administración' using errcode = '42501';
  end if;

  perform 1 from public.voting_elections where id = p_election_id for update;
  if not found then
    raise exception 'Elección no encontrada';
  end if;

  for roster_member in
    select m.id::text as member_id, m.cedula, r.enabled, r.needs_review,
      exists (
        select 1 from voting_private.eligibility e
        join voting_private.identities i on i.id = e.identity_id
        where e.election_id = p_election_id and not e.enabled
          and i.cedula_hash = voting_private.cedula_hash(upper(regexp_replace(m.cedula, '[^0-9A-Za-z]', '', 'g')))
      ) as revoked
    from jsonb_to_recordset(public.voting_admin_existing_roster(p_election_id))
      as r(member_id text, active boolean, enabled boolean, needs_review boolean)
    join public.member m on m.id::text = r.member_id
    where r.active
    order by m.id
  loop
    if roster_member.needs_review then
      review_count := review_count + 1;
    elsif roster_member.revoked then
      revoked_count := revoked_count + 1;
    elsif not roster_member.enabled then
      perform public.voting_admin_enable_existing_member(
        p_election_id, roster_member.member_id, roster_member.cedula, true
      );
      enabled_count := enabled_count + 1;
    end if;
  end loop;

  return jsonb_build_object('enabled', enabled_count, 'needs_review', review_count, 'revoked', revoked_count);
end;
$$;

revoke all on function public.voting_admin_bulk_enable_existing_roster(uuid) from public, anon;
grant execute on function public.voting_admin_bulk_enable_existing_roster(uuid) to authenticated;
