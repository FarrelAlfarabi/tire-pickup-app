-- Rollback for 0002_security_fixes.sql: puts back the 0001 functions and grants.
-- Run only if 0002 must be undone. It brings back the holes 0002 closed.

grant select, insert, update, delete on public.reports, public.report_files, public.report_flags,
  public.bank_accounts, public.partners, public.audit_log, public.profiles, public.settings
  to anon, authenticated;

drop index if exists public.report_files_path_uniq;
drop index if exists public.report_files_etag_idx;
alter table public.report_files drop column if exists etag;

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
  has_nib boolean := false;
  has_po boolean := false;
  hit text;
  dup record;
  s record;
begin
  if uid is null then raise exception 'Harus masuk dulu.'; end if;
  if (p ->> 'consent')::boolean is not true then
    raise exception 'Persetujuan data pribadi wajib.';
  end if;
  if v_motor < 0 or v_car < 0 or v_truck < 0 then raise exception 'Jumlah ban tidak valid.'; end if;
  v_total := v_motor + v_car + v_truck;
  if v_total = 0 then raise exception 'Isi minimal satu ban.'; end if;
  if v_kg <= 0 then raise exception 'Berat tidak valid.'; end if;
  if length(trim(p ->> 'name')) < 3 then raise exception 'Nama terlalu pendek.'; end if;

  -- Light rate limit: at most 5 reports per user per day.
  if (select count(*) from reports where reporter_id = uid and created_at > now() - interval '1 day') >= 5 then
    raise exception 'Batas 5 laporan per hari tercapai.';
  end if;

  for f in select * from jsonb_array_elements(p -> 'files') loop
    if (f ->> 'path') not like uid::text || '/%' then
      raise exception 'Path berkas tidak valid.';
    end if;
    if f ->> 'kind' = 'photo' then n_photo := n_photo + 1; end if;
    if f ->> 'kind' = 'nib' then has_nib := true; end if;
    if f ->> 'kind' = 'po' then has_po := true; end if;
  end loop;
  if not has_nib then raise exception 'Berkas NIB wajib.'; end if;
  if n_photo < 2 then raise exception 'Minimal 2 foto.'; end if;
  if p ->> 'reporter_type' = 'freelancer' and not has_po then
    raise exception 'Freelancer wajib melampirkan purchase order.';
  end if;

  rcode := 'R-' || lpad(nextval('report_seq')::text, 4, '0');
  insert into reports (id, code, reporter_id, name, whatsapp, nib, reporter_type, address,
                       motor, car, truck, weight_kg, pickup_date, consent_at)
  values (rid, rcode, uid, trim(p ->> 'name'), trim(p ->> 'whatsapp'), v_nib,
          p ->> 'reporter_type', v_addr, v_motor, v_car, v_truck, v_kg,
          (p ->> 'pickup_date')::date, now());

  for f in select * from jsonb_array_elements(p -> 'files') loop
    insert into report_files (report_id, kind, name, path, hash)
    values (rid, f ->> 'kind', f ->> 'name', f ->> 'path', f ->> 'hash');
  end loop;

  insert into bank_accounts (report_id, owner_id, bank, account_no, holder)
  values (rid, uid, p -> 'bank' ->> 'bank', p -> 'bank' ->> 'account_no', p -> 'bank' ->> 'holder');

  -- ---- fraud checks ----
  select value into v_cap from settings where key = 'max_tires_per_report';
  select value into v_days from settings where key = 'duplicate_window_days';

  if v_nib !~ '^\d{13}$' then
    insert into report_flags (report_id, kind, level, text)
    values (rid, 'nib_format', 'warn', 'NIB bukan 13 digit. Cek manual ke OSS.');
  end if;

  if v_total > coalesce(v_cap, 500) then
    insert into report_flags (report_id, kind, level, text)
    values (rid, 'count_cap', 'warn',
      format('Klaim %s ban, di atas batas %s per laporan [batas draf].', v_total, v_cap));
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

  -- Duplicate photo: same SHA-256 as a photo in any other report. Exact copies
  -- only. Re-saved, cropped or screenshotted photos are NOT caught (v1 limit).
  for dup in
    select distinct f2.name as fname, r.code as other_code
    from report_files f2
    join report_files o on o.hash = f2.hash and o.report_id <> rid and o.kind = 'photo'
    join reports r on r.id = o.report_id
    where f2.report_id = rid and f2.kind = 'photo'
  loop
    insert into report_flags (report_id, kind, level, text)
    values (rid, 'duplicate_photo', 'bad',
      format('Foto "%s" sama persis dengan foto di laporan %s.', dup.fname, dup.other_code));
  end loop;

  -- Duplicate report: same NIB, or same address once punctuation is removed.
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

  -- Blocked partner with the same NIB.
  if exists (select 1 from partners where nib = v_nib and blocked) then
    insert into report_flags (report_id, kind, level, text)
    values (rid, 'blocked_partner', 'bad', 'NIB ini milik mitra yang sedang diblokir.');
  end if;

  insert into audit_log (actor, action, target) values (uid, 'submit_report', rcode);
  return rcode;
end $$;

create or replace function public.decide_report(
  p_id uuid, p_status text, p_note text, p_counted_total int, p_counted_kg numeric
) returns void
language plpgsql security definer set search_path = public as $$
declare
  r reports%rowtype;
  diff numeric;
begin
  if not public.is_staff() then raise exception 'Hanya admin.'; end if;
  if p_status not in ('approved', 'needs_fix', 'rejected') then raise exception 'Status tidak valid.'; end if;
  if p_status <> 'approved' and coalesce(trim(p_note), '') = '' then
    raise exception 'Alasan wajib untuk keputusan ini.';
  end if;
  select * into r from reports where id = p_id for update;
  if not found then raise exception 'Laporan tidak ditemukan.'; end if;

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
  values (auth.uid(), 'decide_report', r.code, jsonb_build_object('status', p_status, 'note', p_note));
end $$;

create or replace function public.mark_paid(p_id uuid, p_ref text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if public.my_role() <> 'finance' then raise exception 'Hanya admin keuangan.'; end if;
  if coalesce(trim(p_ref), '') = '' then raise exception 'Referensi transfer wajib.'; end if;
  update reports set payment_status = 'paid', transfer_ref = trim(p_ref),
    paid_by = auth.uid(), paid_at = now()
  where id = p_id and status = 'approved' and payment_status = 'unpaid';
  if not found then raise exception 'Laporan belum disetujui atau sudah dibayar.'; end if;
  insert into audit_log (actor, action, target, detail)
  values (auth.uid(), 'mark_paid', p_id::text, jsonb_build_object('ref', p_ref));
end $$;

create or replace function public.set_partner_blocked(p_id uuid, p_blocked boolean, p_reason text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_staff() then raise exception 'Hanya admin.'; end if;
  if p_blocked and coalesce(trim(p_reason), '') = '' then raise exception 'Alasan blokir wajib.'; end if;
  update partners set blocked = p_blocked,
    block_reason = case when p_blocked then trim(p_reason) else null end
  where id = p_id;
  insert into audit_log (actor, action, target, detail)
  values (auth.uid(), 'set_partner_blocked', p_id::text,
          jsonb_build_object('blocked', p_blocked, 'reason', p_reason));
end $$;

create or replace function public.delete_my_data() returns void
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid();
begin
  if uid is null then raise exception 'Harus masuk dulu.'; end if;
  delete from bank_accounts where owner_id = uid;
  update reports set name = '[dihapus]', whatsapp = '[dihapus]', address = '[dihapus]'
  where reporter_id = uid;
  delete from report_files where report_id in (select id from reports where reporter_id = uid);
  update profiles set full_name = '[dihapus]' where id = uid;
  insert into audit_log (actor, action, target) values (uid, 'delete_my_data', uid::text);
end $$;
