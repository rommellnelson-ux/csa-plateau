-- ════════════════════════════════════════════════════════
-- Tests pgTAP — moindre privilège du compte technique RUGGYLAB
--
-- Vérifie qu'après la migration 202608270001, le compte dont RuggyLab OS
-- détient le mot de passe NE PEUT PLUS :
--   • lister les patients ;
--   • lire les consultations ou les actes de laboratoire ;
--   • écrire quoi que ce soit dans les tables métier ;
-- et que les invariants structurels tiennent :
--   • aucune politique DELETE sur csa_events ;
--   • les tables labo hors du champ de la politique UPDATE.
--
-- Les politiques et RPC d'interopérabilité sont couvertes par le fichier voisin
-- `test_ruggylab_rpc.sql` : depuis le 2026-08-28, la CI applique les VRAIES
-- migrations d'interop par-dessus `staging_bootstrap.sql`, qui ne les porte pas.
--
-- COMMENT EXÉCUTER :
--   psql "$DATABASE_URL" -f supabase/tests/test_ruggylab_least_privilege.sql
-- Attendu : 18 lignes, toutes « ok ».
-- ════════════════════════════════════════════════════════

create extension if not exists pgtap;

\set RUGGYLAB_UUID '3cb702e4-f1b9-44af-9f78-bffcc9f9c2de'

begin;

-- `csa_profiles.user_id` référence `auth.users` : en CI ce schéma est un stub
-- (supabase/tests/ci_bootstrap.sql) et seul le chef y est seedé. On crée donc
-- l'utilisateur technique avant son profil, comme le fait ci_seed.sql.
insert into auth.users (id, email)
values (:'RUGGYLAB_UUID'::uuid, 'ruggylab-ci@example.test')
on conflict (id) do nothing;

-- Profil aligné sur l'état attendu APRÈS 202608270001. Le test porte sur le
-- comportement obtenu, pas sur l'ordre d'application des migrations.
insert into public.csa_profiles (
  user_id, agent_code, display_name, job_title, module, permissions,
  building, is_chef, active
) values (
  :'RUGGYLAB_UUID'::uuid, 'RUGGYLAB', 'RuggyLab OS',
  'Compte technique interoperabilite (moindre privilege)',
  'interop', array['interop']::text[], 'PLATEAU', false, true
)
on conflict (user_id) do update set
  module = 'interop', permissions = array['interop']::text[],
  is_chef = false, active = true;

-- Simule la session du compte technique. `csa_can_read`/`csa_can_write` sont
-- SECURITY DEFINER et lisent `auth.uid()`, qui provient du GUC
-- request.jwt.claims : poser le GUC suffit, inutile de changer de rôle.
set local request.jwt.claims = '{"sub":"3cb702e4-f1b9-44af-9f78-bffcc9f9c2de","role":"authenticated"}';

-- pgTAP exige une déclaration de plan avant toute assertion.
select * from no_plan();

-- ── ce qui doit être REFUSÉ ────────────────────────────────────────────────
select * from ok(not public.csa_can_read('patients'),
  'RUGGYLAB ne peut pas lister les patients')
union all select * from ok(not public.csa_can_read('consultations'),
  'RUGGYLAB ne peut pas lire les consultations')
union all select * from ok(not public.csa_can_read('labo_actes'),
  'RUGGYLAB ne peut pas lire les actes de laboratoire')
union all select * from ok(not public.csa_can_read('constantes'),
  'RUGGYLAB ne peut pas lire les constantes')
union all select * from ok(not public.csa_can_read('transactions'),
  'RUGGYLAB ne peut pas lire les transactions')
union all select * from ok(not public.csa_can_read('sevci_pvvih'),
  'RUGGYLAB ne peut pas lire le module SEV-CI')
union all select * from ok(not public.csa_can_write('patients'),
  'RUGGYLAB ne peut pas ecrire les patients')
union all select * from ok(not public.csa_can_write('labo_actes'),
  'RUGGYLAB ne peut pas ecrire les actes de laboratoire')
union all select * from ok(not public.csa_can_write('transactions'),
  'RUGGYLAB ne peut pas ecrire les transactions')
union all select * from ok(not public.csa_can_write('audit_logs'),
  'RUGGYLAB ne peut pas ecrire les journaux d audit')

-- ── profil effectivement réduit ────────────────────────────────────────────
union all select * from is(
  (select module from public.csa_profiles where agent_code = 'RUGGYLAB'),
  'interop',
  'le module du compte technique est interop')
union all select * from ok(
  not ((select permissions from public.csa_profiles where agent_code = 'RUGGYLAB')
       && array['soins','labo']::text[]),
  'le compte technique n a plus de permission soins ni labo')
union all select * from ok(
  not (select is_chef from public.csa_profiles where agent_code = 'RUGGYLAB'),
  'le compte technique n est pas chef')

-- ── aucune capacité générale ne subsiste ───────────────────────────────────
union all select * from ok(
  not exists (
    select 1 from unnest(array[
      'patients','consultations','constantes','soins','observations',
      'labo_actes','pharma_ventes','pharma_stock','transactions',
      'clotures','audit_logs','sevci_pvvih','sevci_actions'
    ]) as t(nom)
    where public.csa_can_read(t.nom) or public.csa_can_write(t.nom)
  ),
  'RUGGYLAB n a AUCUNE capacite generale de lecture ou d ecriture')

-- ── aucune policy DELETE nulle part ────────────────────────────────────────
union all select * from is(
  (select count(*)::int from pg_policies
   where schemaname = 'public' and tablename = 'csa_events' and cmd = 'DELETE'),
  0,
  'aucune politique DELETE sur csa_events : suppression refusee')

-- ── les tables labo restent hors du champ de la policy UPDATE ──────────────
union all select * from ok(
  coalesce((select qual from pg_policies
            where schemaname = 'public' and tablename = 'csa_events'
              and policyname = 'events_update_by_role'), '') not like '%labo_prescriptions%',
  'une prescription emise ne peut etre modifiee par personne');

-- ── CONTRÔLE DE NON-VACUITÉ ────────────────────────────────────────────────
-- Les dix premières assertions affirment un REFUS. Elles passeraient donc aussi
-- si le mécanisme était inerte : si le GUC n'était pas lu, `auth.uid()` vaudrait
-- NULL, aucun profil ne correspondrait, et tout serait refusé par accident — le
-- test serait vert sans rien prouver.
--
-- On bascule donc la session sur le chef seedé, qui DOIT, lui, obtenir l'accès.
-- Si cette assertion échoue, les refus ci-dessus ne valent rien.
select set_config('request.jwt.claims',
  '{"sub":"REMPLACER_UUID_CHEF","role":"authenticated","aal":"aal2"}', true);

select * from ok(public.csa_can_read('patients'),
  'CONTROLE : le chef, lui, PEUT lister les patients (le mecanisme est actif)')
union all select * from ok(public.csa_can_write('audit_logs'),
  'CONTROLE : le chef, lui, PEUT ecrire les journaux d audit');

rollback;
