create function public.voting_public_election_title()
returns text
language sql
stable
security definer
set search_path = ''
as $$
  select case when right(rtrim(e.title), 4) = e.election_year::text then e.title else e.title || ' ' || e.election_year::text end
  from public.voting_elections e
  where e.election_year = extract(year from now() at time zone 'America/Panama')
  order by e.created_at desc
  limit 1
$$;

revoke all on function public.voting_public_election_title() from public;
grant execute on function public.voting_public_election_title() to anon, authenticated;
