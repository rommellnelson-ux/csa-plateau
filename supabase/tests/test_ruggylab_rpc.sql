-- ════════════════════════════════════════════════════════
-- Tests pgTAP — contrat des deux RPC d'interopérabilité RuggyLab
--
-- Exécuté sur les VRAIES migrations : le workflow pgTAP applique
-- 202607010001 (interop) puis 202608270001 (moindre privilège) par-dessus
-- staging_bootstrap.sql. On teste donc ce qui sera réellement déployé, pas un
-- snapshot recopié.
--
-- Réduire les privilèges d'un compte ne vaut que si l'on démontre aussi qu'il
-- peut encore faire son travail : ce fichier teste les DEUX sens.
--
--   POSITIF  — RUGGYLAB peut exécuter les deux RPC, avec un retour borné.
--   NÉGATIF  — anon/public ne peuvent rien ; un autre authentifié ne peut pas
--              usurper RUGGYLAB ; RUGGYLAB ne peut ni lire les patients, ni
--              insérer une prescription, ni modifier ou supprimer.
--   STRUCTURE — SECURITY DEFINER, search_path fixé, propriétaire, droits
--              EXECUTE minimaux, absence de FORCE ROW LEVEL SECURITY.
--
-- COMMENT EXÉCUTER :
--   psql "$DATABASE_URL" -f supabase/tests/test_ruggylab_rpc.sql
-- Attendu : 30 lignes, toutes « ok ».
-- ════════════════════════════════════════════════════════

create extension if not exists pgtap;

\set RUGGYLAB_UUID '3cb702e4-f1b9-44af-9f78-bffcc9f9c2de'
\set INTRUS_UUID   '00000000-0000-0000-0000-0000000000ff'

begin;

-- Un second compte authentifié, habilité labo mais SANS être RUGGYLAB :
-- c'est lui qui doit échouer à usurper les RPC.
insert into auth.users (id, email)
values (:'INTRUS_UUID'::uuid, 'intrus-ci@example.test')
on conflict (id) do nothing;

insert into public.csa_profiles (
  user_id, agent_code, display_name, job_title, module, permissions,
  building, is_chef, active
) values (
  :'INTRUS_UUID'::uuid, 'INTRUS', 'Agent labo', 'Technicien',
  'labo', array['labo']::text[], 'PLATEAU', false, true
)
on conflict (user_id) do nothing;

-- Une prescription à tirer, posée hors RLS (session superuser).
insert into public.csa_events (event_key, table_name, item_id, payload, agent_id, agent_nom, created_by)
values (
  'labo_prescriptions:CI-PRESC-1', 'labo_prescriptions', 'CI-PRESC-1',
  jsonb_build_object(
    'prescription_id', 'CI-PRESC-1',
    'dossier_no', 'CI-0001',
    'patient_nom', 'SYNTHETIQUE PatientCI',
    'examens', jsonb_build_array(jsonb_build_object('code', 'BNDA008', 'nom', 'Glycemie'))
  ),
  'MEDCHEF', 'Chef CI', :'INTRUS_UUID'::uuid
)
on conflict (event_key) do nothing;

select * from no_plan();

-- ════════ STRUCTURE ════════════════════════════════════════════════════════

select * from ok(
  (select p.prosecdef from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'csa_ruggylab_pull_prescriptions'),
  'pull_prescriptions est SECURITY DEFINER')
union all select * from ok(
  (select p.prosecdef from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'csa_ruggylab_push_event'),
  'push_event est SECURITY DEFINER')
union all select * from ok(
  (select 'search_path=public' = any(p.proconfig) from pg_proc p
   join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'csa_ruggylab_pull_prescriptions'),
  'pull_prescriptions fixe search_path=public')
union all select * from ok(
  (select 'search_path=public' = any(p.proconfig) from pg_proc p
   join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'csa_ruggylab_push_event'),
  'push_event fixe search_path=public')
union all select * from ok(
  (select count(distinct p.proowner) = 1 from pg_proc p
   join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname like 'csa_ruggylab_%'),
  'les deux RPC ont le meme proprietaire identifie')
union all select * from ok(
  (select p.prosrc like '%auth.uid()%' and p.prosrc like '%3cb702e4-f1b9-44af-9f78-bffcc9f9c2de%'
   from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'csa_ruggylab_pull_prescriptions'),
  'pull_prescriptions valide explicitement auth.uid() contre l UUID attendu')
union all select * from ok(
  (select p.prosrc like '%auth.uid()%' and p.prosrc like '%3cb702e4-f1b9-44af-9f78-bffcc9f9c2de%'
   from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname = 'csa_ruggylab_push_event'),
  'push_event valide explicitement auth.uid() contre l UUID attendu')
union all select * from ok(
  not exists (
    select 1 from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'public' and c.relname in ('csa_events','csa_profiles')
      and c.relforcerowsecurity),
  'aucune table interop en FORCE ROW LEVEL SECURITY (les RPC restent operantes)')

-- ════════ DROITS EXECUTE MINIMAUX ══════════════════════════════════════════

union all select * from ok(
  not has_function_privilege('anon', 'public.csa_ruggylab_pull_prescriptions(timestamptz, integer)', 'EXECUTE'),
  'anon n a PAS EXECUTE sur pull_prescriptions')
union all select * from ok(
  not has_function_privilege('anon', 'public.csa_ruggylab_push_event(text, text, jsonb)', 'EXECUTE'),
  'anon n a PAS EXECUTE sur push_event')
union all select * from ok(
  not has_function_privilege('public', 'public.csa_ruggylab_pull_prescriptions(timestamptz, integer)', 'EXECUTE'),
  'public n a PAS EXECUTE sur pull_prescriptions')
union all select * from ok(
  not has_function_privilege('public', 'public.csa_ruggylab_push_event(text, text, jsonb)', 'EXECUTE'),
  'public n a PAS EXECUTE sur push_event')
union all select * from ok(
  has_function_privilege('authenticated', 'public.csa_ruggylab_pull_prescriptions(timestamptz, integer)', 'EXECUTE'),
  'authenticated a EXECUTE (le filtrage fin se fait dans la fonction)')

-- ════════ NEGATIF : un autre authentifie ne peut pas usurper ═══════════════

union all select * from throws_ok(
  $$ select set_config('request.jwt.claims','{"sub":"00000000-0000-0000-0000-0000000000ff","role":"authenticated"}',true);
     select * from public.csa_ruggylab_pull_prescriptions('1970-01-01'::timestamptz, 10) $$,
  'P0001', 'csa: accès RuggyLab refusé',
  'un autre authentifie ne peut PAS tirer les prescriptions')
union all select * from throws_ok(
  $$ select set_config('request.jwt.claims','{"sub":"00000000-0000-0000-0000-0000000000ff","role":"authenticated"}',true);
     select public.csa_ruggylab_push_event('labo_resultats','X',' {}'::jsonb) $$,
  'P0001', 'csa: accès RuggyLab refusé',
  'un autre authentifie ne peut PAS pousser d evenement')
-- Régression réelle trouvée par ce test : la garde s'écrivait
-- `if auth.uid() <> '<uuid>' then raise`. Avec `auth.uid()` NULL — session sans
-- identité, jeton sans `sub`, GUC absent — la comparaison vaut NULL, pas TRUE :
-- le `if` ne se déclenchait pas et la fonction renvoyait TOUTES les
-- prescriptions. Corrigé par `IS DISTINCT FROM` (fail-closed).
union all select * from throws_ok(
  $$ select set_config('request.jwt.claims','{}',true);
     select * from public.csa_ruggylab_pull_prescriptions('1970-01-01'::timestamptz, 10) $$,
  'P0001', 'csa: accès RuggyLab refusé',
  'une session sans identite ne peut PAS tirer les prescriptions')
union all select * from throws_ok(
  $$ select set_config('request.jwt.claims','{}',true);
     select public.csa_ruggylab_push_event('labo_receipts','X','{}'::jsonb) $$,
  'P0001', 'csa: accès RuggyLab refusé',
  'une session sans identite ne peut PAS pousser d evenement')
union all select * from ok(
  (select bool_and(p.prosrc like '%is distinct from%')
   from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public' and p.proname like 'csa_ruggylab_%'),
  'les gardes utilisent IS DISTINCT FROM : NULL ne les contourne pas');

-- ════════ POSITIF : RUGGYLAB fait son travail ══════════════════════════════

select set_config('request.jwt.claims',
  '{"sub":"3cb702e4-f1b9-44af-9f78-bffcc9f9c2de","role":"authenticated"}', true);

select * from ok(
  (select count(*) from public.csa_ruggylab_pull_prescriptions('1970-01-01'::timestamptz, 100)) >= 1,
  'POSITIF : RUGGYLAB peut executer pull_prescriptions')
union all select * from ok(
  (select bool_and(r.item_id = 'CI-PRESC-1')
   from public.csa_ruggylab_pull_prescriptions('1970-01-01'::timestamptz, 100) r),
  'POSITIF : le retour ne contient que la prescription attendue')
union all select * from is(
  (select count(*)::int from public.csa_ruggylab_pull_prescriptions('2999-01-01'::timestamptz, 100)),
  0,
  'le watermark borne bien le retour (rien apres 2999)')
union all select * from ok(
  (select count(*) from public.csa_ruggylab_pull_prescriptions('1970-01-01'::timestamptz, 100000)) <= 500,
  'le volume retourne est plafonne a 500 quoi qu on demande')
union all select * from is(
  (select string_agg(a.attname, ',' order by a.attnum)
   from pg_proc p
   join pg_namespace n on n.oid = p.pronamespace
   join unnest(p.proallargtypes, p.proargnames) with ordinality as a(atttypid, attname, attnum) on true
   where n.nspname = 'public' and p.proname = 'csa_ruggylab_pull_prescriptions'
     and a.attname is not null and a.attnum > 2),
  'event_key,item_id,payload,created_at,updated_at',
  'le retour est limite aux champs prevus du contrat')
union all select * from is(
  public.csa_ruggylab_push_event('labo_receipts', 'CI-PRESC-1',
    jsonb_build_object('statut','recu','prescription_id','CI-PRESC-1')),
  'labo_receipts:CI-PRESC-1',
  'POSITIF : RUGGYLAB peut executer push_event (accuse)')
union all select * from is(
  public.csa_ruggylab_push_event('labo_resultats', 'CI-PRESC-1:GLYC',
    jsonb_build_object('prescription_id','CI-PRESC-1','statut','valide')),
  'labo_resultats:CI-PRESC-1:GLYC',
  'POSITIF : RUGGYLAB peut executer push_event (resultat)')
union all select * from throws_ok(
  $$ select public.csa_ruggylab_push_event('patients','X','{}'::jsonb) $$,
  'P0001', 'csa: type événement RuggyLab invalide',
  'l ecriture autorisee ne peut viser qu un evenement conforme');

-- La relecture doit être une INSTRUCTION SÉPARÉE : PostgreSQL ne garantit pas
-- l'ordre d'évaluation des branches d'un `UNION ALL`. Chaînée avec les appels
-- ci-dessus, elle pouvait être évaluée AVANT l'insertion qu'elle vérifie.
select * from ok(
  exists (select 1 from public.csa_events where event_key = 'labo_receipts:CI-PRESC-1'),
  'l accuse pousse par la RPC est bien enregistre')
union all select * from is(
  (select agent_id from public.csa_events where event_key = 'labo_receipts:CI-PRESC-1'),
  'RUGGYLAB',
  'l evenement pousse est estampille RUGGYLAB par la fonction')
union all select * from is(
  (select created_by from public.csa_events where event_key = 'labo_receipts:CI-PRESC-1'),
  '3cb702e4-f1b9-44af-9f78-bffcc9f9c2de'::uuid,
  'l evenement pousse porte l identite du compte technique')

-- ════════ NEGATIF : aucun acces direct aux tables ══════════════════════════

union all select * from ok(
  not public.csa_can_read('patients'),
  'NEGATIF : RUGGYLAB ne peut toujours pas lire les patients')
union all select * from ok(
  not public.csa_can_write('labo_prescriptions'),
  'NEGATIF : RUGGYLAB ne peut pas inserer directement une prescription')
union all select * from is(
  (select count(*)::int from pg_policies
   where schemaname = 'public' and tablename = 'csa_events' and cmd = 'DELETE'),
  0,
  'NEGATIF : aucune policy DELETE — suppression impossible')
union all select * from ok(
  (select qual from pg_policies
   where schemaname = 'public' and tablename = 'csa_events'
     and policyname = 'events_update_by_role') not like '%labo_%',
  'NEGATIF : aucune table labo dans la policy UPDATE')
union all select * from ok(
  (select with_check from pg_policies
   where schemaname = 'public' and tablename = 'csa_events'
     and policyname = 'lab_prescription_insert_staff')
  like '%3cb702e4-f1b9-44af-9f78-bffcc9f9c2de%',
  'NEGATIF : la policy d insertion de prescription exclut l UUID technique');

rollback;
