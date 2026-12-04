-- Local-only SQL test for 0002_security_fixes.sql. Stops at the first failure.
-- Run on a FRESH throwaway Postgres, in this order:
--   stub_local_only.sql, then the default grants below, 0001_init.sql, 0002_security_fixes.sql, this file.
-- Easiest: bash supabase/tests/run_local.sh
-- Not for the real Supabase project (it inserts fake auth users and storage rows).
\set ON_ERROR_STOP on

insert into auth.users(id, raw_user_meta_data) values
 ('11111111-1111-1111-1111-111111111111', '{"full_name":"Rina"}'),
 ('22222222-2222-2222-2222-222222222222', '{"full_name":"Budi"}'),
 ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '{"full_name":"Admin"}'),
 ('ffffffff-ffff-ffff-ffff-ffffffffffff', '{"full_name":"Fin"}');
update profiles set role = 'admin' where id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
update profiles set role = 'finance' where id = 'ffffffff-ffff-ffff-ffff-ffffffffffff';

-- Uploaded files (what the storage server would hold). Budi's photo b2 is a
-- byte for byte copy of Rina's p1, so it has the same eTag.
insert into storage.objects (bucket_id, name, metadata) values
 ('proofs', '11111111-1111-1111-1111-111111111111/nib', '{"eTag":"\"e-nib1\""}'),
 ('proofs', '11111111-1111-1111-1111-111111111111/p1',  '{"eTag":"\"e-photo-1\""}'),
 ('proofs', '11111111-1111-1111-1111-111111111111/p2',  '{"eTag":"\"e-photo-2\""}'),
 ('proofs', '11111111-1111-1111-1111-111111111111/p3',  '{"eTag":"\"e-photo-3\""}'),
 ('proofs', '22222222-2222-2222-2222-222222222222/nib', '{"eTag":"\"e-nib2\""}'),
 ('proofs', '22222222-2222-2222-2222-222222222222/b1',  '{"eTag":"\"e-photo-9\""}'),
 ('proofs', '22222222-2222-2222-2222-222222222222/b2',  '{"eTag":"\"e-photo-1\""}'),
 ('proofs', 'ffffffff-ffff-ffff-ffff-ffffffffffff/nib', '{"eTag":"\"e-nibf\""}'),
 ('proofs', 'ffffffff-ffff-ffff-ffff-ffffffffffff/f1',  '{"eTag":"\"e-photo-f1\""}'),
 ('proofs', 'ffffffff-ffff-ffff-ffff-ffffffffffff/f2',  '{"eTag":"\"e-photo-f2\""}');

-- Helpers: build a report payload, and assert that a call fails with a message.
create function pg_temp.payload(uid text, files jsonb, nib text default '1234567890123',
                                addr text default 'Jl. Contoh 1') returns jsonb
language sql as $$
  select jsonb_build_object('name', 'Bengkel Uji', 'whatsapp', '0811', 'nib', nib,
    'reporter_type', 'workshop', 'address', addr, 'motor', 40, 'car', 80, 'truck', 0,
    'weight_kg', 1050, 'pickup_date', '2026-12-20', 'consent', true,
    'bank', jsonb_build_object('bank', 'BCA', 'account_no', '1234564821', 'holder', 'Uji'),
    'files', files)
$$;
create function pg_temp.f(kind text, path text, h text) returns jsonb language sql as $$
  select jsonb_build_object('kind', kind, 'name', kind || '.jpg', 'path', path, 'hash', repeat(h, 64))
$$;
create function pg_temp.must_fail(label text, stmt text, pattern text) returns void
language plpgsql as $$
begin
  begin
    execute stmt;
  exception when others then
    if sqlerrm !~* pattern then
      raise exception 'FAIL %: wrong error "%"', label, sqlerrm;
    end if;
    raise notice 'ok   %', label;
    return;
  end;
  raise exception 'FAIL %: call did not fail', label;
end $$;
create function pg_temp.must(label text, ok boolean) returns void language plpgsql as $$
begin
  if ok is not true then raise exception 'FAIL %', label; end if;
  raise notice 'ok   %', label;
end $$;
grant execute on all functions in schema pg_temp to authenticated;

set role authenticated;

-- ================================================================ reporter
set request.jwt.sub = '11111111-1111-1111-1111-111111111111';
select pg_temp.must('T1 Rina submits a clean report',
  submit_report(pg_temp.payload('1', jsonb_build_array(
    pg_temp.f('nib',   '11111111-1111-1111-1111-111111111111/nib', 'a'),
    pg_temp.f('photo', '11111111-1111-1111-1111-111111111111/p1',  'b'),
    pg_temp.f('photo', '11111111-1111-1111-1111-111111111111/p2',  'c')))) = 'R-0418');

select pg_temp.must_fail('T2 made up path (file never uploaded) is rejected', $q$
  select submit_report(pg_temp.payload('1', jsonb_build_array(
    pg_temp.f('nib',   '11111111-1111-1111-1111-111111111111/nib-x', 'a'),
    pg_temp.f('photo', '11111111-1111-1111-1111-111111111111/p3',    'd'),
    pg_temp.f('photo', '11111111-1111-1111-1111-111111111111/p9',    'e')), '1234567890999', 'Jl. B'))
$q$, 'belum terunggah');

select pg_temp.must_fail('T3 a file already used in another report is rejected', $q$
  select submit_report(pg_temp.payload('1', jsonb_build_array(
    pg_temp.f('nib',   '11111111-1111-1111-1111-111111111111/nib', 'a'),
    pg_temp.f('photo', '11111111-1111-1111-1111-111111111111/p3',  'd'),
    pg_temp.f('photo', '11111111-1111-1111-1111-111111111111/p2',  'c')), '1234567890999', 'Jl. B'))
$q$, 'sudah dipakai');

select pg_temp.must_fail('T4 same photo listed twice to fake 2 photos is rejected', $q$
  select submit_report(pg_temp.payload('1', jsonb_build_array(
    pg_temp.f('photo', '11111111-1111-1111-1111-111111111111/p3', 'd'),
    pg_temp.f('photo', '11111111-1111-1111-1111-111111111111/p3', 'd')), '1234567890999', 'Jl. B'))
$q$, 'dua kali');

select pg_temp.must_fail('T5 a hash that is not sha256 is rejected', $q$
  select submit_report(jsonb_set(pg_temp.payload('1', jsonb_build_array(
    pg_temp.f('nib', '11111111-1111-1111-1111-111111111111/p3', 'd'))), '{files,0,hash}', '"H1"'))
$q$, 'tidak valid');

select pg_temp.must_fail('T6 direct insert into reports is refused', $q$
  insert into reports(code, reporter_id, name, whatsapp, nib, reporter_type, address, motor, car, truck,
    weight_kg, pickup_date, consent_at)
  values ('R-HACK', auth.uid(), 'a', 'b', 'c', 'workshop', 'd', 1, 0, 0, 1, now(), now())
$q$, 'permission denied');

select pg_temp.must_fail('T7 reporter cannot change own role', $q$
  update profiles set role = 'admin' where id = auth.uid()
$q$, 'permission denied');
update profiles set full_name = 'Rina S' where id = auth.uid();
select pg_temp.must('T8 reporter can still change own name',
  (select full_name from profiles where id = auth.uid()) = 'Rina S');

-- ================================================ Budi reuses Rina's photo
set request.jwt.sub = '22222222-2222-2222-2222-222222222222';
-- He sends a fake hash for the copied photo. The eTag from storage still catches it.
select pg_temp.must('T9 Budi submits with a forged hash',
  submit_report(pg_temp.payload('2', jsonb_build_array(
    pg_temp.f('nib',   '22222222-2222-2222-2222-222222222222/nib', '1'),
    pg_temp.f('photo', '22222222-2222-2222-2222-222222222222/b1',  '2'),
    pg_temp.f('photo', '22222222-2222-2222-2222-222222222222/b2',  '3')), '9999999999999', 'Jl. Lain 2')) = 'R-0419');

-- ================================================================ finance
set request.jwt.sub = 'ffffffff-ffff-ffff-ffff-ffffffffffff';
select pg_temp.must('T10 finance (as a reporter) submits own report',
  submit_report(pg_temp.payload('f', jsonb_build_array(
    pg_temp.f('nib',   'ffffffff-ffff-ffff-ffff-ffffffffffff/nib', '4'),
    pg_temp.f('photo', 'ffffffff-ffff-ffff-ffff-ffffffffffff/f1',  '5'),
    pg_temp.f('photo', 'ffffffff-ffff-ffff-ffff-ffffffffffff/f2',  '6')), '5555555555555', 'Jl. Kas 5')) = 'R-0420');
select pg_temp.must_fail('T11 finance cannot approve reports', $q$
  select decide_report((select id from reports where code = 'R-0418'), 'approved', 'ok', 120, 1000)
$q$, 'Hanya admin');
select pg_temp.must_fail('T12 finance cannot block partners', $q$
  select set_partner_blocked(gen_random_uuid(), true, 'x')
$q$, 'Hanya admin');

-- ================================================================== admin
set request.jwt.sub = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
select pg_temp.must('T13 eTag catches the reused photo despite the forged hash',
  exists (select 1 from report_flags f join reports r on r.id = f.report_id
          where r.code = 'R-0419' and f.kind = 'duplicate_photo' and f.level = 'bad'));
select pg_temp.must('T14 the clean report has no duplicate flag',
  not exists (select 1 from report_flags f join reports r on r.id = f.report_id
              where r.code = 'R-0418' and f.kind = 'duplicate_photo'));
select decide_report((select id from reports where code = 'R-0418'), 'approved', 'ok', 120, 1000);
select decide_report((select id from reports where code = 'R-0420'), 'approved', 'ok', 120, 1000);
select pg_temp.must_fail('T15 an approved report cannot be flipped', $q$
  select decide_report((select id from reports where code = 'R-0418'), 'rejected', 'oops', null, null)
$q$, 'sudah diputus');
select pg_temp.must_fail('T16 admin cannot write partners directly', $q$
  update partners set blocked = true
$q$, 'permission denied');

-- ======================================================= finance payments
set request.jwt.sub = 'ffffffff-ffff-ffff-ffff-ffffffffffff';
select pg_temp.must_fail('T17 finance cannot pay own report', $q$
  select mark_paid((select id from reports where code = 'R-0420'), 'TRF-SELF')
$q$, 'sendiri');
select mark_paid((select id from reports where code = 'R-0418'), 'TRF1');
select pg_temp.must_fail('T18 double payment still blocked', $q$
  select mark_paid((select id from reports where code = 'R-0418'), 'TRF2')
$q$, 'sudah dibayar');

-- ======================================== data deletion keeps photo hashes
set request.jwt.sub = '11111111-1111-1111-1111-111111111111';
select delete_my_data();
reset role;
select pg_temp.must('T19 delete_my_data erases names and paths',
  not exists (select 1 from report_files f join reports r on r.id = f.report_id
              where r.reporter_id = '11111111-1111-1111-1111-111111111111' and (f.path <> '' or f.name <> '[dihapus]')));
select pg_temp.must('T20 delete_my_data keeps photo hashes for fraud checks',
  (select count(*) from report_files f join reports r on r.id = f.report_id
   where r.reporter_id = '11111111-1111-1111-1111-111111111111' and f.etag is not null) = 3);
select pg_temp.must('T21 anon has no table access',
  not has_table_privilege('anon', 'public.reports', 'select'));

\echo == ALL 0002 TESTS PASSED
