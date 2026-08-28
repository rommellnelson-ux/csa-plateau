-- CSA PLATEAU <-> RuggyLab OS : moindre privilège du compte technique.
--
-- CONSTAT (revue RLS du 2026-08-27)
-- Le compte technique RUGGYLAB était créé avec module='labo' et
-- permissions={'labo'} (migration 202607010001). Or les politiques RLS se
-- cumulent en OR : la politique générale `events_read_by_role` s'applique à
-- tout rôle `authenticated` via `csa_can_read()`, qui pour module='labo'
-- autorise 'patients', 'consultations' et 'labo_actes'.
--
-- Conséquence : le compte dont RuggyLab OS détient le mot de passe pouvait
--   - lister l'ENSEMBLE des patients de CSA Plateau ;
--   - lire les consultations et les actes de laboratoire ;
--   - insérer une prescription (`lab_prescription_insert_staff` accepte
--     permissions && {soins,labo}, satisfait par ce compte).
--
-- RuggyLab OS n'exerçait aucune de ces capacités — il n'appelle que les deux
-- RPC SECURITY DEFINER. Mais le privilège existait, et un identifiant compromis
-- l'aurait exposé. Le principe de moindre privilège n'était pas respecté.
--
-- CORRECTION
-- Le compte passe à module='interop' et permissions={'interop'}. Ni l'un ni
-- l'autre n'apparaît dans `csa_can_read`/`csa_can_write` ni dans
-- `lab_prescription_insert_staff` : toutes les capacités générales tombent.
--
-- CE QUI CONTINUE DE FONCTIONNER — vérifié avant écriture :
--   1. `csa_ruggylab_pull_prescriptions` et `csa_ruggylab_push_event` sont
--      SECURITY DEFINER : elles s'exécutent avec les droits du propriétaire et
--      ne dépendent donc d'aucune politique RLS. Aucune table du dépôt n'est en
--      `force row level security`, la bascule est sans effet sur elles.
--   2. `lab_interop_read_staff` autorise déjà la lecture des trois tables labo
--      par l'UUID du compte technique (troisième disjonction), indépendamment
--      du module.
--   3. `lab_interop_insert_ruggylab` est déjà borné à cet UUID seul.
--
-- Cette migration est IDEMPOTENTE et ne touche que la ligne du compte technique.

begin;

-- Autoriser le module et la permission 'interop' : les contraintes CHECK
-- existantes ne listaient que les modules métier. Même démarche que la
-- migration 202606240001 lors de l'ajout du module 'sevci'.
alter table public.csa_profiles drop constraint if exists csa_profiles_module_check;
alter table public.csa_profiles add constraint csa_profiles_module_check
  check (module in ('accueil','soins','labo','pharmacie','compta','chef','sevci','interop'));

-- `cardinality(permissions) > 0` interdit un tableau vide : le compte technique
-- reçoit donc une permission dédiée, qui n'ouvre aucune table métier.
alter table public.csa_profiles drop constraint if exists csa_profiles_permissions_check;
alter table public.csa_profiles add constraint csa_profiles_permissions_check
  check (
    permissions <@ array[
      'accueil','as','soins','labo','pharmacie','compta','chef',
      'sevci_med','sevci_data','sevci_sup','interop'
    ]::text[]
    and cardinality(permissions) > 0
  );

-- La mise à jour doit toucher EXACTEMENT une ligne. Zéro signifierait que le
-- compte technique est absent (migration 202607010001 non appliquée, ou compte
-- recréé sous un autre `agent_code`) : la migration passerait alors en silence
-- en laissant croire au moindre privilège. Plus d'une ligne signifierait un
-- doublon de compte technique, tout aussi anormal. Les deux cas échouent.
do $$
declare touchees integer;
begin
  update public.csa_profiles
  set module      = 'interop',
      permissions = array['interop']::text[],
      job_title   = 'Compte technique interopérabilité (moindre privilège)',
      is_chef     = false,
      updated_at  = now()
  where agent_code = 'RUGGYLAB';

  get diagnostics touchees = row_count;
  if touchees <> 1 then
    raise exception
      'csa: attendu exactement 1 compte technique RUGGYLAB, % trouve(s). '
      'Appliquer 202607010001 d''abord, ou corriger l''agent_code du compte.',
      touchees;
  end if;
end $$;

-- Ceinture et bretelles : exclure explicitement le compte technique de la
-- politique d'insertion de prescriptions. Si un futur profil venait à lui
-- rendre une permission 'labo', l'insertion resterait refusée — l'écriture
-- passe par la RPC, jamais par la table.
drop policy if exists "lab_prescription_insert_staff" on public.csa_events;
create policy "lab_prescription_insert_staff" on public.csa_events
for insert to authenticated
with check (
  table_name = 'labo_prescriptions'
  and created_by = auth.uid()
  and auth.uid() <> '3cb702e4-f1b9-44af-9f78-bffcc9f9c2de'::uuid
  and exists (
    select 1 from public.csa_profiles p
    where p.user_id = auth.uid() and p.active
      and (p.is_chef or p.permissions && array['soins','labo']::text[])
      and coalesce(payload->>'agent_id','') = p.agent_code
  )
);

-- ══════════════════════════════════════════════════════════════════════════
-- CORRECTIF : les gardes des deux RPC n'étaient pas fail-closed
--
-- Elles s'écrivaient :
--     if auth.uid() <> '3cb702e4-…'::uuid then raise exception … end if;
--
-- Or si `auth.uid()` est NULL — session sans identité, jeton sans `sub`, GUC
-- `request.jwt.claims` absent ou malformé — la comparaison vaut **NULL**, pas
-- TRUE. Le `if` ne se déclenche donc pas, et la fonction s'exécute : un appelant
-- sans identité obtenait l'intégralité des prescriptions de laboratoire.
--
-- `IS DISTINCT FROM` renvoie TRUE lorsqu'un côté est NULL : la garde refuse
-- désormais par défaut. Le corps des fonctions est inchangé par ailleurs.
-- ══════════════════════════════════════════════════════════════════════════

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
  if auth.uid() is distinct from '3cb702e4-f1b9-44af-9f78-bffcc9f9c2de'::uuid then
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
  if auth.uid() is distinct from '3cb702e4-f1b9-44af-9f78-bffcc9f9c2de'::uuid then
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

-- Les droits sont re-affirmés : `create or replace` conserve les grants, mais
-- les réécrire rend la surface explicite si la fonction est un jour recréée.
revoke all on function public.csa_ruggylab_pull_prescriptions(timestamptz, integer)
  from public, anon;
revoke all on function public.csa_ruggylab_push_event(text, text, jsonb)
  from public, anon;
grant execute on function public.csa_ruggylab_pull_prescriptions(timestamptz, integer)
  to authenticated;
grant execute on function public.csa_ruggylab_push_event(text, text, jsonb)
  to authenticated;

commit;
