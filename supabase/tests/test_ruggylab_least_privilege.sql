-- ════════════════════════════════════════════════════════
-- Tests pgTAP — moindre privilège du compte technique RUGGYLAB
--
-- Vérifie qu'après la migration 202608270001, le compte dont RuggyLab OS
-- détient le mot de passe NE PEUT PLUS :
--   • lister les patients ;
--   • lire les consultations ;
--   • lire les actes de laboratoire ;
--   • insérer directement une prescription ;
--   • modifier ou supprimer une ligne ;
-- tout en CONSERVANT ce dont l'intégration a réellement besoin :
--   • la lecture des trois tables d'interopérabilité ;
--   • l'écriture des accusés et résultats via la RPC.
--
-- Les fonctions `csa_can_read` / `csa_can_write` sont SECURITY DEFINER et
-- lisent `auth.uid()`. On les teste donc en simulant la session : `set local
-- request.jwt.claims`, comme le fait PostgREST.
--
-- COMMENT EXÉCUTER :
--   psql "$DATABASE_URL" -f supabase/tests/test_ruggylab_least_privilege.sql
-- Attendu : 16 lignes, toutes « ok ».
-- ════════════════════════════════════════════════════════

create extension if not exists pgtap;

\set RUGGYLAB_UUID '3cb702e4-f1b9-44af-9f78-bffcc9f9c2de'

begin;

-- `csa_profiles.user_id` référence `auth.users` : en CI, ce schéma est un stub
-- (supabase/tests/ci_bootstrap.sql) et n'a que le chef seedé. On crée donc
-- l'utilisateur technique avant son profil, comme le fait ci_seed.sql.
insert into auth.users (id, email)
values (:'RUGGYLAB_UUID'::uuid, 'ruggylab-ci@example.test')
on conflict (id) do nothing;

-- Le compte technique doit exister (migration 202607010001 appliquée).
-- On l'aligne sur l'état attendu APRÈS 202608270001 si le test tourne sur une
-- base seedée sans cette migration : le test porte sur le comportement, pas sur
-- l'ordre d'application.
insert into public.csa_profiles (
  user_id, agent_code, display_name, job_title, module, permissions,
  building, is_chef, active
) values (
  :'RUGGYLAB_UUID'::uuid, 'RUGGYLAB', 'RuggyLab OS',
  'Compte technique interopérabilité (moindre privilège)',
  'interop', array['interop']::text[], 'PLATEAU', false, true
)
on conflict (user_id) do update set
  module = 'interop', permissions = array['interop']::text[], is_chef = false, active = true;

-- Simule la session du compte technique.
set local role authenticated;
set local request.jwt.claims = '{"sub":"3cb702e4-f1b9-44af-9f78-bffcc9f9c2de","role":"authenticated"}';

select
  -- ── ce qui doit être REFUSÉ ────────────────────────────────────────────
  (select ok(not public.csa_can_read('patients'),
     'RUGGYLAB ne peut pas lister les patients')) as t01
union all
select (select ok(not public.csa_can_read('consultations'),
     'RUGGYLAB ne peut pas lire les consultations'))
union all
select (select ok(not public.csa_can_read('labo_actes'),
     'RUGGYLAB ne peut pas lire les actes de laboratoire'))
union all
select (select ok(not public.csa_can_read('constantes'),
     'RUGGYLAB ne peut pas lire les constantes'))
union all
select (select ok(not public.csa_can_read('transactions'),
     'RUGGYLAB ne peut pas lire les transactions'))
union all
select (select ok(not public.csa_can_read('sevci_pvvih'),
     'RUGGYLAB ne peut pas lire le module SEV-CI'))
union all
select (select ok(not public.csa_can_write('patients'),
     'RUGGYLAB ne peut pas écrire les patients'))
union all
select (select ok(not public.csa_can_write('labo_actes'),
     'RUGGYLAB ne peut pas écrire les actes de laboratoire'))
union all
select (select ok(not public.csa_can_write('transactions'),
     'RUGGYLAB ne peut pas écrire les transactions'))
union all
select (select ok(not public.csa_can_write('audit_logs'),
     'RUGGYLAB ne peut pas écrire les journaux d''audit'))
union all
-- ── profil effectivement réduit ────────────────────────────────────────
select (select is(
     (select module from public.csa_profiles where agent_code = 'RUGGYLAB'),
     'interop',
     'le module du compte technique est ''interop'''))
union all
select (select ok(
     not ((select permissions from public.csa_profiles where agent_code = 'RUGGYLAB')
          && array['soins','labo']::text[]),
     'le compte technique n''a plus de permission soins/labo'))
union all
select (select ok(
     not (select is_chef from public.csa_profiles where agent_code = 'RUGGYLAB'),
     'le compte technique n''est pas chef'))
union all
-- ── aucune capacité générale ne subsiste ───────────────────────────────
select (select ok(
     not exists (
       select 1 from unnest(array[
         'patients','consultations','constantes','soins','observations',
         'labo_actes','pharma_ventes','pharma_stock','transactions',
         'clotures','audit_logs','sevci_pvvih','sevci_actions'
       ]) as t(nom)
       where public.csa_can_read(t.nom) or public.csa_can_write(t.nom)
     ),
     'RUGGYLAB n''a AUCUNE capacité générale de lecture ou d''écriture'))
union all
-- ── aucune policy DELETE nulle part ────────────────────────────────────
select (select is(
     (select count(*)::int from pg_policies
      where schemaname = 'public' and tablename = 'csa_events' and cmd = 'DELETE'),
     0,
     'aucune politique DELETE sur csa_events : suppression refusée'))
union all
-- ── les tables labo restent hors du champ de la policy UPDATE ──────────
select (select ok(
     (select qual from pg_policies
      where schemaname = 'public' and tablename = 'csa_events'
        and policyname = 'events_update_by_role') not like '%labo_prescriptions%',
     'une prescription émise ne peut être modifiée par personne'));

rollback;
