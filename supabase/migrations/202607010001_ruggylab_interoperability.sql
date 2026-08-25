-- CSA PLATEAU <-> RuggyLab OS : contrat laboratoire STAGING.
-- Compte technique autorisé : 3cb702e4-f1b9-44af-9f78-bffcc9f9c2de
-- Cette migration ne contient aucun mot de passe ni clé de service.
begin;

insert into public.csa_profiles (
  user_id, agent_code, display_name, job_title, module, permissions, building, is_chef, active
) values (
  '3cb702e4-f1b9-44af-9f78-bffcc9f9c2de'::uuid,
  'RUGGYLAB',
  'RuggyLab OS',
  'Compte technique laboratoire',
  'labo',
  array['labo']::text[],
  'PLATEAU',
  false,
  true
)
on conflict (user_id) do update set
  agent_code = excluded.agent_code,
  display_name = excluded.display_name,
  job_title = excluded.job_title,
  module = excluded.module,
  permissions = excluded.permissions,
  building = excluded.building,
  is_chef = false,
  active = true,
  updated_at = now();

-- Les utilisateurs autorisés peuvent créer/lire les prescriptions structurées.
drop policy if exists "lab_interop_read_staff" on public.csa_events;
create policy "lab_interop_read_staff" on public.csa_events
for select to authenticated
using (
  table_name in ('labo_prescriptions','labo_receipts','labo_resultats')
  and exists (
    select 1 from public.csa_profiles p
    where p.user_id = auth.uid() and p.active
      and (
        p.is_chef
        or p.permissions && array['soins','labo']::text[]
        or p.user_id = '3cb702e4-f1b9-44af-9f78-bffcc9f9c2de'::uuid
      )
  )
);

drop policy if exists "lab_prescription_insert_staff" on public.csa_events;
create policy "lab_prescription_insert_staff" on public.csa_events
for insert to authenticated
with check (
  table_name = 'labo_prescriptions'
  and created_by = auth.uid()
  and exists (
    select 1 from public.csa_profiles p
    where p.user_id = auth.uid() and p.active
      and (p.is_chef or p.permissions && array['soins','labo']::text[])
      and coalesce(payload->>'agent_id','') = p.agent_code
  )
);

-- Seul le compte technique peut accuser réception ou retourner un résultat.
drop policy if exists "lab_interop_insert_ruggylab" on public.csa_events;
create policy "lab_interop_insert_ruggylab" on public.csa_events
for insert to authenticated
with check (
  table_name in ('labo_receipts','labo_resultats')
  and auth.uid() = '3cb702e4-f1b9-44af-9f78-bffcc9f9c2de'::uuid
  and created_by = auth.uid()
  and coalesce(payload->>'agent_id','') = 'RUGGYLAB'
);

-- Lecture serveur bornée aux seules prescriptions; aucune table métier générale.
create or replace function public.csa_ruggylab_pull_prescriptions(
  changed_since timestamptz default '1970-01-01'::timestamptz,
  max_rows integer default 100
)
returns table (
  event_key text,
  item_id text,
  payload jsonb,
  created_at timestamptz,
  updated_at timestamptz
)
language plpgsql security definer set search_path = public
as $$
begin
  if auth.uid() <> '3cb702e4-f1b9-44af-9f78-bffcc9f9c2de'::uuid then
    raise exception 'csa: accès RuggyLab refusé';
  end if;
  return query
    select e.event_key, e.item_id, e.payload, e.created_at, e.updated_at
    from public.csa_events e
    where e.table_name = 'labo_prescriptions'
      and e.updated_at > changed_since
    order by e.updated_at, e.id
    limit least(greatest(max_rows, 1), 500);
end;
$$;

create or replace function public.csa_ruggylab_push_event(
  event_kind text,
  source_item_id text,
  event_payload jsonb
)
returns text
language plpgsql security definer set search_path = public
as $$
declare generated_key text;
begin
  if auth.uid() <> '3cb702e4-f1b9-44af-9f78-bffcc9f9c2de'::uuid then
    raise exception 'csa: accès RuggyLab refusé';
  end if;
  if event_kind not in ('labo_receipts','labo_resultats') then
    raise exception 'csa: type événement RuggyLab invalide';
  end if;
  generated_key := event_kind || ':' || source_item_id;
  insert into public.csa_events (
    event_key, table_name, item_id, payload, agent_id, agent_nom, created_by
  ) values (
    generated_key,
    event_kind,
    source_item_id,
    event_payload || jsonb_build_object('agent_id','RUGGYLAB','agent_nom','RuggyLab OS'),
    'RUGGYLAB',
    'RuggyLab OS',
    auth.uid()
  )
  on conflict (event_key) do nothing;
  return generated_key;
end;
$$;

revoke all on function public.csa_ruggylab_pull_prescriptions(timestamptz, integer)
  from public, anon;
revoke all on function public.csa_ruggylab_push_event(text, text, jsonb)
  from public, anon;
grant execute on function public.csa_ruggylab_pull_prescriptions(timestamptz, integer)
  to authenticated;
grant execute on function public.csa_ruggylab_push_event(text, text, jsonb)
  to authenticated;

commit;
