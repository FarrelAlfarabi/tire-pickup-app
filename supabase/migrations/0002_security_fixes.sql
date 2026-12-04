-- Jemput Ban: security and fraud fixes found in the review of 0001_init.sql.
-- Run after 0001_init.sql. Rollback: supabase/rollback/0002_security_fixes_down.sql
--
-- What changes:
--  1. Table writes: the app never writes tables directly (all writes go through
--     the functions below), so direct INSERT/UPDATE/DELETE is revoked. Profiles
--     keep an update grant on full_name only. RLS stays on as the second wall.
--  2. submit_report(): every file must really exist in the proofs bucket, a
--     path can be used once, the same photo cannot be listed twice to fake
--     "2 photos", file counts are capped, text length is capped, and the
--     storage server's own checksum (eTag) is saved and used for the duplicate
--     photo check, so a forged client hash no longer hides a reused photo.
--     The 5 per day limit is now safe against parallel submits.
--  3. decide_report(): only admin (not finance) decides, nobody decides their
--     own report, and only open reports (submitted or needs_fix) can be decided.
--     An approved or paid report can no longer be flipped.
--  4. mark_paid(): finance cannot pay their own report or a blocked NIB.
--  5. delete_my_data(): file names and paths are erased, but the photo hashes
--     stay, so deleting an account no longer wipes the duplicate photo evidence.
--  6. set_partner_blocked(): admin only.

-- --------------------------------------------------------------- 1. grants
revoke all on public.reports, public.report_files, public.report_flags,
  public.bank_accounts, public.partners, public.audit_log, public.profiles,
  public.settings from anon;
revoke insert, update, delete on public.reports, public.report_files,
  public.report_flags, public.bank_accounts, public.partners, public.audit_log,
  public.profiles from authenticated;
grant update (full_name) on public.profiles to authenticated;

-- ----------------------------------------------------- 2. report_files etag
alter table public.report_files add column etag text;
create index report_files_etag_idx on public.report_files (etag);
create unique index report_files_path_uniq on public.report_files (path) where path <> '';

-- ------------------------------------------------------- 2. submit_report()
create or replace function public.submit_report(p jsonb) returns text
language plpgsql security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  rid uuid := gen_random_uuid();
  rcode text;
  f jsonb;
  v_motor int := (p ->> 'motor')::int;
  v_car int := (p ->> 'car')::int;
  v_truck int := (p ->> 'truck')::int;
  v_kg numeric := (p ->> 'weight_kg')::numeric;
  v_nib text := trim(p ->> 'nib');
  v_addr text := trim(p ->> 'address');
  v_total int;
  v_lo numeric;
  v_hi numeric;
  v_cap numeric;
  v_days numeric;
  n_photo int := 0;
  n_nib int := 0;
  n_po int := 0;
  v_etag text;
  hit text;
  dup record;
begin
  if uid is null then raise exception 'Harus masuk dulu.'; end if;
  if (p ->> 'consent')::boolean is not true then
    raise exception 'Persetujuan data pribadi wajib.';
  end if;
  if v_motor is null or v_car is null or v_truck is null
     or v_motor < 0 or v_car < 0 or v_truck < 0 then
    raise exception 'Jumlah ban tidak valid.';
  end if;
  v_total := v_motor + v_car + v_truck;
  if v_total = 0 then raise exception 'Isi minimal satu ban.'; end if;
  if v_kg is null or v_kg <= 0 then raise exception 'Berat tidak valid.'; end if;
  if coalesce(length(trim(p ->> 'name')), 0) < 3 then raise exception 'Nama terlalu pendek.'; end if;
  if length(p ->> 'name') > 120 or length(p ->> 'whatsapp') > 30 or length(v_nib) > 30
     or length(v_addr) > 500 or length(p -> 'bank' ->> 'bank') > 60
     or length(p -> 'bank' ->> 'account_no') > 40 or length(p -> 'bank' ->> 'holder') > 120 then
    raise exception 'Isian terlalu panjang.';
  end if;
  if coalesce(trim(p -> 'bank' ->> 'bank'), '') = '' or coalesce(trim(p -> 'bank' ->> 'account_no'), '') = ''
     or coalesce(trim(p -> 'bank' ->> 'holder'), '') = '' then
    raise exception 'Data rekening wajib diisi.';
  end if;
  if jsonb_typeof(p -> 'files') is distinct from 'array' then raise exception 'Berkas wajib.'; end if;

  -- Rate limit: 5 reports per user per day. The lock stops parallel submits
  -- from all passing the count at the same time.
  perform pg_advisory_xact_lock(hashtext('submit_report:' || uid::text));
  if (select count(*) from reports where reporter_id = uid and created_at > now() - interval '1 day') >= 5 then
    raise exception 'Batas 5 laporan per hari tercapai.';
  end if;

  for f in select * from jsonb_array_elements(p -> 'files') loop
    if (f ->> 'path') is null or (f ->> 'path') not like uid::text || '/%' then
      raise exception 'Path berkas tidak valid.';
    end if;
    if coalesce(f ->> 'hash', '') !~ '^[0-9a-f]{64}$' then
      raise exception 'Berkas tidak valid.';
    end if;
    -- The file must really be in the private bucket (no made up paths).
    if not exists (select 1 from storage.objects o
                   where o.bucket_id = 'proofs' and o.name = f ->> 'path') then
      raise exception 'Berkas belum terunggah. Coba kirim lagi.';
    end if;
    -- A stored file can back one report only.
    if exists (select 1 from report_files rf where rf.path = f ->> 'path') then
      raise exception 'Berkas sudah dipakai di laporan lain.';
    end if;
    case f ->> 'kind'
      when 'photo' then n_photo := n_photo + 1;
      when 'nib' then n_nib := n_nib + 1;
      when 'po' then n_po := n_po + 1;
      else raise exception 'Jenis berkas tidak valid.';
    end case;
  end loop;
  -- Same path or same bytes listed twice in one report = one real file.
  if (select count(*) from jsonb_array_elements(p -> 'files'))
     <> (select count(distinct e ->> 'path') from jsonb_array_elements(p -> 'files') e) then
    raise exception 'Berkas yang sama dikirim dua kali.';
  end if;
  if (select count(*) from jsonb_array_elements(p -> 'files') e where e ->> 'kind' = 'photo')
     <> (select count(distinct e ->> 'hash') from jsonb_array_elements(p -> 'files') e where e ->> 'kind' = 'photo') then
    raise exception 'Foto yang sama dipakai dua kali. Unggah foto dari sudut berbeda.';
  end if;
  if n_nib <> 1 then raise exception 'Berkas NIB wajib (satu berkas).'; end if;
  if n_po > 1 then raise exception 'Purchase order cukup satu berkas.'; end if;
  if n_photo < 2 then raise exception 'Minimal 2 foto.'; end if;
  if n_photo > 5 then raise exception 'Maksimal 5 foto.'; end if;
  if p ->> 'reporter_type' = 'freelancer' and n_po = 0 then
    raise exception 'Freelancer wajib melampirkan purchase order.';
  end if;

  rcode := 'R-' || lpad(nextval('report_seq')::text, 4, '0');
  insert into reports (id, code, reporter_id, name, whatsapp, nib, reporter_type, address,
                       motor, car, truck, weight_kg, pickup_date, consent_at)
  values (rid, rcode, uid, trim(p ->> 'name'), trim(p ->> 'whatsapp'), v_nib,
          p ->> 'reporter_type', v_addr, v_motor, v_car, v_truck, v_kg,
          (p ->> 'pickup_date')::date, now());

  for f in select * from jsonb_array_elements(p -> 'files') loop
    -- eTag is computed by the storage server, not by the app, so it cannot be forged.
    select nullif(trim(both '"' from o.metadata ->> 'eTag'), '') into v_etag
    from storage.objects o where o.bucket_id = 'proofs' and o.name = f ->> 'path';
    insert into report_files (report_id, kind, name, path, hash, etag)
    values (rid, f ->> 'kind', left(f ->> 'name', 200), f ->> 'path', f ->> 'hash', v_etag);
  end loop;

  insert into bank_accounts (report_id, owner_id, bank, account_no, holder)
  values (rid, uid, trim(p -> 'bank' ->> 'bank'), trim(p -> 'bank' ->> 'account_no'),
          trim(p -> 'bank' ->> 'holder'));

  -- ---- fraud checks (same as 0001, duplicate photo now also uses eTag) ----
  select value into v_cap from settings where key = 'max_tires_per_report';
  select value into v_days from settings where key = 'duplicate_window_days';

  if v_nib !~ '^\d{13}$' then
    insert into report_flags (report_id, kind, level, text)
    values (rid, 'nib_format', 'warn', 'NIB bukan 13 digit. Cek manual ke OSS.');
  end if;

  if v_total > coalesce(v_cap, 500) then
    insert into report_flags (report_id, kind, level, text)
    values (rid, 'count_cap', 'warn',
      format('Klaim %s ban, di atas batas %s per laporan [batas draf].', v_total, coalesce(v_cap, 500)));
  end if;

  select v_motor * (select value from settings where key = 'kg_min_motor')
       + v_car   * (select value from settings where key = 'kg_min_car')
       + v_truck * (select value from settings where key = 'kg_min_truck'),
         v_motor * (select value from settings where key = 'kg_max_motor')
       + v_car   * (select value from settings where key = 'kg_max_car')
       + v_truck * (select value from settings where key = 'kg_max_truck')
    into v_lo, v_hi;
  if v_kg < v_lo or v_kg > v_hi then
    insert into report_flags (report_id, kind, level, text)
    values (rid, 'weight_range', 'warn',
      format('Berat %s kg di luar kisaran %s sampai %s kg untuk jumlah ini [kisaran draf].',
             round(v_kg), round(v_lo), round(v_hi)));
  end if;

  -- Duplicate photo: same app hash OR same storage eTag as a photo in any
  -- other report. Exact copies only; edited or re-saved photos still pass.
  for dup in
    select distinct f2.name as fname, r.code as other_code
    from report_files f2
    join report_files o on o.report_id <> rid and o.kind = 'photo'
      and (o.hash = f2.hash or (f2.etag is not null and o.etag = f2.etag))
    join reports r on r.id = o.report_id
    where f2.report_id = rid and f2.kind = 'photo'
  loop
    insert into report_flags (report_id, kind, level, text)
    values (rid, 'duplicate_photo', 'bad',
      format('Foto "%s" sama persis dengan foto di laporan %s.', dup.fname, dup.other_code));
  end loop;

  select r.code into hit
  from reports r
  where r.id <> rid
    and r.status <> 'rejected'
    and r.created_at > now() - make_interval(days => coalesce(v_days, 30)::int)
    and (r.nib = v_nib
         or regexp_replace(lower(r.address), '[^a-z0-9]', '', 'g')
          = regexp_replace(lower(v_addr), '[^a-z0-9]', '', 'g'))
  order by r.created_at desc limit 1;
  if hit is not null then
    insert into report_flags (report_id, kind, level, text)
    values (rid, 'duplicate_report', 'warn',
      format('NIB atau alamat sama dengan laporan %s dalam %s hari terakhir.', hit, coalesce(v_days, 30)));
  end if;

  if exists (select 1 from partners where nib = v_nib and blocked) then
    insert into report_flags (report_id, kind, level, text)
    values (rid, 'blocked_partner', 'bad', 'NIB ini milik mitra yang sedang diblokir.');
  end if;

  insert into audit_log (actor, action, target) values (uid, 'submit_report', rcode);
  return rcode;
end $$;

-- ------------------------------------------------------- 3. decide_report()
create or replace function public.decide_report(
  p_id uuid, p_status text, p_note text, p_counted_total int, p_counted_kg numeric
) returns void
language plpgsql security definer set search_path = public as $$
declare
  r reports%rowtype;
  diff numeric;
begin
  if public.my_role() is distinct from 'admin' then raise exception 'Hanya admin.'; end if;
  if p_status not in ('approved', 'needs_fix', 'rejected') then raise exception 'Status tidak valid.'; end if;
  if p_status <> 'approved' and coalesce(trim(p_note), '') = '' then
    raise exception 'Alasan wajib untuk keputusan ini.';
  end if;
  if p_counted_total is not null and p_counted_total < 0
     or p_counted_kg is not null and p_counted_kg < 0 then
    raise exception 'Hasil survei tidak valid.';
  end if;
  select * into r from reports where id = p_id for update;
  if not found then raise exception 'Laporan tidak ditemukan.'; end if;
  if r.reporter_id = auth.uid() then raise exception 'Tidak boleh memutus laporan sendiri.'; end if;
  if r.status not in ('submitted', 'needs_fix') then
    raise exception 'Laporan sudah diputus (%). Tidak bisa diubah.', r.status;
  end if;

  update reports set status = p_status, decision_note = nullif(trim(p_note), ''),
    decided_by = auth.uid(), decided_at = now(),
    counted_total = p_counted_total, counted_kg = p_counted_kg
  where id = p_id;

  delete from report_flags where report_id = p_id and kind = 'count_mismatch';
  if p_counted_total is not null and (r.motor + r.car + r.truck) > 0 then
    diff := abs(p_counted_total - (r.motor + r.car + r.truck))::numeric / (r.motor + r.car + r.truck);
    insert into report_flags (report_id, kind, level, text) values (p_id, 'count_mismatch',
      case when diff > 0.3 then 'bad' when diff > 0.1 then 'warn' else 'ok' end,
      format('Hitung di lokasi %s ban, klaim %s ban.', p_counted_total, r.motor + r.car + r.truck));
  end if;

  if p_status = 'approved' then
    insert into partners (name, type, address, whatsapp, nib)
    values (r.name, r.reporter_type, r.address, r.whatsapp, r.nib)
    on conflict (nib) do nothing;
  end if;

  insert into audit_log (actor, action, target, detail)
  values (auth.uid(), 'decide_report', r.code, jsonb_build_object('status', p_status, 'note', p_note,
          'counted_total', p_counted_total, 'counted_kg', p_counted_kg));
end $$;

-- ----------------------------------------------------------- 4. mark_paid()
create or replace function public.mark_paid(p_id uuid, p_ref text) returns void
language plpgsql security definer set search_path = public as $$
declare r reports%rowtype;
begin
  if public.my_role() is distinct from 'finance' then raise exception 'Hanya admin keuangan.'; end if;
  if coalesce(trim(p_ref), '') = '' then raise exception 'Referensi transfer wajib.'; end if;
  select * into r from reports where id = p_id for update;
  if not found then raise exception 'Laporan tidak ditemukan.'; end if;
  if r.reporter_id = auth.uid() then raise exception 'Tidak boleh membayar laporan sendiri.'; end if;
  if exists (select 1 from partners where nib = r.nib and blocked) then
    raise exception 'Mitra dengan NIB ini sedang diblokir.';
  end if;
  update reports set payment_status = 'paid', transfer_ref = trim(p_ref),
    paid_by = auth.uid(), paid_at = now()
  where id = p_id and status = 'approved' and payment_status = 'unpaid';
  if not found then raise exception 'Laporan belum disetujui atau sudah dibayar.'; end if;
  insert into audit_log (actor, action, target, detail)
  values (auth.uid(), 'mark_paid', r.code, jsonb_build_object('ref', trim(p_ref)));
end $$;

-- ------------------------------------------------- 6. set_partner_blocked()
create or replace function public.set_partner_blocked(p_id uuid, p_blocked boolean, p_reason text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if public.my_role() is distinct from 'admin' then raise exception 'Hanya admin.'; end if;
  if p_blocked and coalesce(trim(p_reason), '') = '' then raise exception 'Alasan blokir wajib.'; end if;
  update partners set blocked = p_blocked,
    block_reason = case when p_blocked then trim(p_reason) else null end
  where id = p_id;
  if not found then raise exception 'Mitra tidak ditemukan.'; end if;
  insert into audit_log (actor, action, target, detail)
  values (auth.uid(), 'set_partner_blocked', p_id::text,
          jsonb_build_object('blocked', p_blocked, 'reason', p_reason));
end $$;

-- ------------------------------------------------------ 5. delete_my_data()
-- Personal data goes; photo hashes stay (a hash is not personal data and it
-- is the only way to catch the same photo coming back from a new account).
create or replace function public.delete_my_data() returns void
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid();
begin
  if uid is null then raise exception 'Harus masuk dulu.'; end if;
  delete from bank_accounts where owner_id = uid;
  update reports set name = '[dihapus]', whatsapp = '[dihapus]', address = '[dihapus]'
  where reporter_id = uid;
  update report_files set name = '[dihapus]', path = ''
  where report_id in (select id from reports where reporter_id = uid);
  update profiles set full_name = '[dihapus]' where id = uid;
  insert into audit_log (actor, action, target) values (uid, 'delete_my_data', uid::text);
end $$;
