-- 1. Private schema and security-definer role helpers (non-exposed schema)
CREATE SCHEMA IF NOT EXISTS private;
REVOKE ALL ON SCHEMA private FROM PUBLIC;
GRANT USAGE ON SCHEMA private TO authenticated;

CREATE TABLE public.user_profiles (
  user_id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  role text NOT NULL DEFAULT 'viewer' CHECK (role IN ('admin', 'viewer')),
  display_name text NOT NULL DEFAULT '',
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE OR REPLACE FUNCTION private.is_active_member()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT (SELECT auth.uid()) IS NOT NULL
    AND EXISTS (
      SELECT 1 FROM public.user_profiles
      WHERE user_id = (SELECT auth.uid())
        AND role IN ('admin', 'viewer')
    );
$$;

CREATE OR REPLACE FUNCTION private.is_admin()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT (SELECT auth.uid()) IS NOT NULL
    AND EXISTS (
      SELECT 1 FROM public.user_profiles
      WHERE user_id = (SELECT auth.uid())
        AND role = 'admin'
    );
$$;

REVOKE ALL ON FUNCTION private.is_active_member() FROM PUBLIC;
REVOKE ALL ON FUNCTION private.is_admin() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION private.is_active_member() TO authenticated;
GRANT EXECUTE ON FUNCTION private.is_admin() TO authenticated;

-- 2. Accounting tables in public
CREATE TABLE public.company_info (
  key text PRIMARY KEY,
  value text NOT NULL DEFAULT '',
  sort_order integer NOT NULL DEFAULT 0
);

CREATE TABLE public.app_settings (
  key text PRIMARY KEY CHECK (key IN ('projects','people','categories','workers','methods','clients')),
  items jsonb NOT NULL DEFAULT '[]'::jsonb
);

CREATE TABLE public.accounts (
  id text PRIMARY KEY,
  code text NOT NULL UNIQUE,
  name text NOT NULL,
  parent text NOT NULL DEFAULT '',
  type text NOT NULL CHECK (type IN ('أصول','خصوم','حقوق ملكية','إيرادات','مصروفات')),
  link text NOT NULL DEFAULT ''
);

CREATE TABLE public.expenses (
  id text PRIMARY KEY,
  no integer NOT NULL,
  date date NOT NULL,
  project text NOT NULL DEFAULT '',
  "desc" text NOT NULL,
  category text NOT NULL DEFAULT '',
  amount numeric(14,2) NOT NULL CHECK (amount >= 0),
  vat numeric(14,2) NOT NULL DEFAULT 0 CHECK (vat >= 0 AND vat <= amount),
  doc text NOT NULL DEFAULT '',
  payer text NOT NULL DEFAULT '',
  method text NOT NULL DEFAULT ''
);

CREATE TABLE public.custody (
  id text PRIMARY KEY,
  no integer NOT NULL,
  date date NOT NULL,
  project text NOT NULL DEFAULT '',
  "from" text NOT NULL,
  "to" text NOT NULL,
  amount numeric(14,2) NOT NULL CHECK (amount >= 0),
  method text NOT NULL DEFAULT '',
  "desc" text NOT NULL DEFAULT ''
);

CREATE TABLE public.workers (
  id text PRIMARY KEY,
  no integer NOT NULL,
  date date NOT NULL,
  project text NOT NULL DEFAULT '',
  worker text NOT NULL,
  type text NOT NULL,
  "desc" text NOT NULL DEFAULT '',
  amount numeric(14,2) NOT NULL CHECK (amount >= 0),
  payer text NOT NULL DEFAULT '',
  method text NOT NULL DEFAULT ''
);

CREATE TABLE public.invoices (
  id text PRIMARY KEY,
  no integer NOT NULL,
  date date NOT NULL,
  project text NOT NULL DEFAULT '',
  kind text NOT NULL CHECK (kind IN ('فاتورة','إشعار دائن')),
  number text NOT NULL,
  client text NOT NULL,
  net numeric(14,2) NOT NULL,
  vat numeric(14,2) NOT NULL DEFAULT 0,
  total numeric(14,2) NOT NULL,
  status text NOT NULL DEFAULT 'غير محصّلة',
  collected_date date
);

CREATE TABLE public.journal_lines (
  id text PRIMARY KEY,
  entry text NOT NULL,
  no integer NOT NULL,
  date date NOT NULL,
  project text NOT NULL DEFAULT '',
  "desc" text NOT NULL,
  ref text NOT NULL DEFAULT '',
  account text NOT NULL REFERENCES public.accounts(code) ON UPDATE CASCADE,
  debit numeric(14,2) NOT NULL DEFAULT 0 CHECK (debit >= 0),
  credit numeric(14,2) NOT NULL DEFAULT 0 CHECK (credit >= 0),
  memo text NOT NULL DEFAULT '',
  kind text NOT NULL DEFAULT '' CHECK (kind IN ('','قبض','صرف')),
  vno integer
);

CREATE TABLE public.bank_statements (
  id text PRIMARY KEY,
  date date NOT NULL,
  type text NOT NULL,
  party text NOT NULL DEFAULT '',
  details text NOT NULL DEFAULT '',
  ref text NOT NULL DEFAULT '',
  credit numeric(14,2) NOT NULL DEFAULT 0,
  debit numeric(14,2) NOT NULL DEFAULT 0,
  balance numeric(14,2) NOT NULL DEFAULT 0
);

-- Indexes
CREATE INDEX idx_expenses_date ON public.expenses(date);
CREATE INDEX idx_custody_date ON public.custody(date);
CREATE INDEX idx_workers_date ON public.workers(date);
CREATE INDEX idx_invoices_date ON public.invoices(date);
CREATE INDEX idx_journal_lines_entry ON public.journal_lines(entry);
CREATE INDEX idx_journal_lines_date ON public.journal_lines(date);
CREATE INDEX idx_journal_lines_account ON public.journal_lines(account);
CREATE INDEX idx_bank_statements_date ON public.bank_statements(date);

-- 3. Atomic RPCs (SECURITY INVOKER with search_path = '')
CREATE OR REPLACE FUNCTION public.save_accounting_record(p_table text, p_record jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = ''
AS $$
DECLARE
  v_id text;
  v_no integer;
  v_seq integer;
  v_exp public.expenses%ROWTYPE;
  v_cus public.custody%ROWTYPE;
  v_wrk public.workers%ROWTYPE;
  v_inv public.invoices%ROWTYPE;
  v_acc public.accounts%ROWTYPE;
BEGIN
  IF NOT private.is_admin() THEN
    RAISE EXCEPTION 'غير مصرح لك بالتعديل';
  END IF;

  v_id := NULLIF(trim(COALESCE(p_record->>'id', '')), '');

  IF p_table = 'expenses' THEN
    IF v_id IS NULL THEN
      SELECT COALESCE(MAX((regexp_match(id, '^e([0-9]+)$'))[1]::integer), 0) + 1 INTO v_seq FROM public.expenses;
      SELECT COALESCE(MAX(no), 0) + 1 INTO v_no FROM public.expenses;
      v_id := 'e' || lpad(v_seq::text, 4, '0');
      INSERT INTO public.expenses (id, no, date, project, "desc", category, amount, vat, doc, payer, method)
      VALUES (
        v_id,
        v_no,
        (p_record->>'date')::date,
        COALESCE(p_record->>'project', ''),
        COALESCE(p_record->>'desc', ''),
        COALESCE(p_record->>'category', ''),
        COALESCE((p_record->>'amount')::numeric, 0),
        COALESCE((p_record->>'vat')::numeric, 0),
        COALESCE(p_record->>'doc', ''),
        COALESCE(p_record->>'payer', ''),
        COALESCE(p_record->>'method', '')
      )
      RETURNING * INTO v_exp;
    ELSE
      UPDATE public.expenses
      SET date = (p_record->>'date')::date,
          project = COALESCE(p_record->>'project', ''),
          "desc" = COALESCE(p_record->>'desc', ''),
          category = COALESCE(p_record->>'category', ''),
          amount = COALESCE((p_record->>'amount')::numeric, 0),
          vat = COALESCE((p_record->>'vat')::numeric, 0),
          doc = COALESCE(p_record->>'doc', ''),
          payer = COALESCE(p_record->>'payer', ''),
          method = COALESCE(p_record->>'method', '')
      WHERE id = v_id
      RETURNING * INTO v_exp;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'السجل غير موجود';
      END IF;
    END IF;
    RETURN jsonb_build_object(
      'id', v_exp.id, 'no', v_exp.no, 'date', to_char(v_exp.date, 'YYYY-MM-DD'),
      'project', v_exp.project, 'desc', v_exp."desc", 'category', v_exp.category,
      'amount', v_exp.amount, 'vat', v_exp.vat, 'doc', v_exp.doc,
      'payer', v_exp.payer, 'method', v_exp.method
    );

  ELSIF p_table = 'custody' THEN
    IF v_id IS NULL THEN
      SELECT COALESCE(MAX((regexp_match(id, '^c([0-9]+)$'))[1]::integer), 0) + 1 INTO v_seq FROM public.custody;
      SELECT COALESCE(MAX(no), 0) + 1 INTO v_no FROM public.custody;
      v_id := 'c' || lpad(v_seq::text, 4, '0');
      INSERT INTO public.custody (id, no, date, project, "from", "to", amount, method, "desc")
      VALUES (
        v_id,
        v_no,
        (p_record->>'date')::date,
        COALESCE(p_record->>'project', ''),
        COALESCE(p_record->>'from', ''),
        COALESCE(p_record->>'to', ''),
        COALESCE((p_record->>'amount')::numeric, 0),
        COALESCE(p_record->>'method', ''),
        COALESCE(p_record->>'desc', '')
      )
      RETURNING * INTO v_cus;
    ELSE
      UPDATE public.custody
      SET date = (p_record->>'date')::date,
          project = COALESCE(p_record->>'project', ''),
          "from" = COALESCE(p_record->>'from', ''),
          "to" = COALESCE(p_record->>'to', ''),
          amount = COALESCE((p_record->>'amount')::numeric, 0),
          method = COALESCE(p_record->>'method', ''),
          "desc" = COALESCE(p_record->>'desc', '')
      WHERE id = v_id
      RETURNING * INTO v_cus;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'السجل غير موجود';
      END IF;
    END IF;
    RETURN jsonb_build_object(
      'id', v_cus.id, 'no', v_cus.no, 'date', to_char(v_cus.date, 'YYYY-MM-DD'),
      'project', v_cus.project, 'from', v_cus."from", 'to', v_cus."to",
      'amount', v_cus.amount, 'method', v_cus.method, 'desc', v_cus."desc"
    );

  ELSIF p_table = 'workers' THEN
    IF v_id IS NULL THEN
      SELECT COALESCE(MAX((regexp_match(id, '^w([0-9]+)$'))[1]::integer), 0) + 1 INTO v_seq FROM public.workers;
      SELECT COALESCE(MAX(no), 0) + 1 INTO v_no FROM public.workers;
      v_id := 'w' || lpad(v_seq::text, 4, '0');
      INSERT INTO public.workers (id, no, date, project, worker, type, "desc", amount, payer, method)
      VALUES (
        v_id,
        v_no,
        (p_record->>'date')::date,
        COALESCE(p_record->>'project', ''),
        COALESCE(p_record->>'worker', ''),
        COALESCE(p_record->>'type', ''),
        COALESCE(p_record->>'desc', ''),
        COALESCE((p_record->>'amount')::numeric, 0),
        COALESCE(p_record->>'payer', ''),
        COALESCE(p_record->>'method', '')
      )
      RETURNING * INTO v_wrk;
    ELSE
      UPDATE public.workers
      SET date = (p_record->>'date')::date,
          project = COALESCE(p_record->>'project', ''),
          worker = COALESCE(p_record->>'worker', ''),
          type = COALESCE(p_record->>'type', ''),
          "desc" = COALESCE(p_record->>'desc', ''),
          amount = COALESCE((p_record->>'amount')::numeric, 0),
          payer = COALESCE(p_record->>'payer', ''),
          method = COALESCE(p_record->>'method', '')
      WHERE id = v_id
      RETURNING * INTO v_wrk;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'السجل غير موجود';
      END IF;
    END IF;
    RETURN jsonb_build_object(
      'id', v_wrk.id, 'no', v_wrk.no, 'date', to_char(v_wrk.date, 'YYYY-MM-DD'),
      'project', v_wrk.project, 'worker', v_wrk.worker, 'type', v_wrk.type,
      'desc', v_wrk."desc", 'amount', v_wrk.amount, 'payer', v_wrk.payer, 'method', v_wrk.method
    );

  ELSIF p_table = 'invoices' THEN
    IF v_id IS NULL THEN
      SELECT COALESCE(MAX((regexp_match(id, '^i([0-9]+)$'))[1]::integer), 0) + 1 INTO v_seq FROM public.invoices;
      SELECT COALESCE(MAX(no), 0) + 1 INTO v_no FROM public.invoices;
      v_id := 'i' || lpad(v_seq::text, 4, '0');
      INSERT INTO public.invoices (id, no, date, project, kind, number, client, net, vat, total, status, collected_date)
      VALUES (
        v_id,
        v_no,
        (p_record->>'date')::date,
        COALESCE(p_record->>'project', ''),
        COALESCE(p_record->>'kind', 'فاتورة'),
        COALESCE(p_record->>'number', ''),
        COALESCE(p_record->>'client', ''),
        COALESCE((p_record->>'net')::numeric, 0),
        COALESCE((p_record->>'vat')::numeric, 0),
        COALESCE((p_record->>'total')::numeric, 0),
        COALESCE(p_record->>'status', 'غير محصّلة'),
        NULLIF(COALESCE(p_record->>'collectedDate', p_record->>'collected_date', ''), '')::date
      )
      RETURNING * INTO v_inv;
    ELSE
      UPDATE public.invoices
      SET date = (p_record->>'date')::date,
          project = COALESCE(p_record->>'project', ''),
          kind = COALESCE(p_record->>'kind', 'فاتورة'),
          number = COALESCE(p_record->>'number', ''),
          client = COALESCE(p_record->>'client', ''),
          net = COALESCE((p_record->>'net')::numeric, 0),
          vat = COALESCE((p_record->>'vat')::numeric, 0),
          total = COALESCE((p_record->>'total')::numeric, 0),
          status = COALESCE(p_record->>'status', 'غير محصّلة'),
          collected_date = NULLIF(COALESCE(p_record->>'collectedDate', p_record->>'collected_date', ''), '')::date
      WHERE id = v_id
      RETURNING * INTO v_inv;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'السجل غير موجود';
      END IF;
    END IF;
    RETURN jsonb_build_object(
      'id', v_inv.id, 'no', v_inv.no, 'date', to_char(v_inv.date, 'YYYY-MM-DD'),
      'project', v_inv.project, 'kind', v_inv.kind, 'number', v_inv.number,
      'client', v_inv.client, 'net', v_inv.net, 'vat', v_inv.vat,
      'total', v_inv.total, 'status', v_inv.status,
      'collectedDate', COALESCE(to_char(v_inv.collected_date, 'YYYY-MM-DD'), '')
    );

  ELSIF p_table = 'accounts' THEN
    IF v_id IS NULL THEN
      SELECT COALESCE(MAX((regexp_match(id, '^a([0-9]+)$'))[1]::integer), 0) + 1 INTO v_seq FROM public.accounts;
      v_id := 'a' || lpad(v_seq::text, 4, '0');
      INSERT INTO public.accounts (id, code, name, parent, type, link)
      VALUES (
        v_id,
        trim(COALESCE(p_record->>'code', '')),
        trim(COALESCE(p_record->>'name', '')),
        trim(COALESCE(p_record->>'parent', '')),
        trim(COALESCE(p_record->>'type', '')),
        trim(COALESCE(p_record->>'link', ''))
      )
      RETURNING * INTO v_acc;
    ELSE
      UPDATE public.accounts
      SET code = trim(COALESCE(p_record->>'code', '')),
          name = trim(COALESCE(p_record->>'name', '')),
          parent = trim(COALESCE(p_record->>'parent', '')),
          type = trim(COALESCE(p_record->>'type', '')),
          link = trim(COALESCE(p_record->>'link', ''))
      WHERE id = v_id
      RETURNING * INTO v_acc;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'الحساب غير موجود';
      END IF;
    END IF;
    RETURN jsonb_build_object(
      'id', v_acc.id, 'code', v_acc.code, 'name', v_acc.name,
      'parent', v_acc.parent, 'type', v_acc.type, 'link', v_acc.link
    );

  ELSE
    RAISE EXCEPTION 'جدول غير مدعوم: %', p_table;
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.save_journal_entry(p_entry jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = ''
AS $$
DECLARE
  v_entry_id text;
  v_no integer;
  v_vno integer;
  v_kind text;
  v_date date;
  v_project text;
  v_desc text;
  v_ref text;
  v_lines jsonb;
  v_sum_dr numeric(14,2);
  v_sum_cr numeric(14,2);
  v_out jsonb;
BEGIN
  IF NOT private.is_admin() THEN
    RAISE EXCEPTION 'غير مصرح لك بالتعديل';
  END IF;

  v_date := NULLIF(COALESCE(p_entry->>'date', ''), '')::date;
  v_desc := trim(COALESCE(p_entry->>'desc', ''));
  v_project := COALESCE(p_entry->>'project', '');
  v_ref := COALESCE(p_entry->>'ref', '');
  v_kind := COALESCE(p_entry->>'kind', '');
  v_lines := p_entry->'lines';

  IF v_date IS NULL THEN
    RAISE EXCEPTION 'اكتب تاريخ القيد';
  END IF;
  IF v_desc = '' THEN
    RAISE EXCEPTION 'اكتب بيان القيد';
  END IF;
  IF v_kind NOT IN ('', 'قبض', 'صرف') THEN
    RAISE EXCEPTION 'نوع السند غير صحيح';
  END IF;
  IF v_lines IS NULL OR jsonb_typeof(v_lines) <> 'array' OR jsonb_array_length(v_lines) < 2 THEN
    RAISE EXCEPTION 'القيد لازم يكون فيه سطرين على الأقل: مدين ودائن';
  END IF;

  SELECT
    COALESCE(SUM(ROUND(COALESCE((l->>'debit')::numeric, 0), 2)), 0),
    COALESCE(SUM(ROUND(COALESCE((l->>'credit')::numeric, 0), 2)), 0)
  INTO v_sum_dr, v_sum_cr
  FROM jsonb_array_elements(v_lines) AS l;

  IF EXISTS (
    SELECT 1 FROM jsonb_array_elements(v_lines) AS l
    WHERE COALESCE((l->>'debit')::numeric, 0) < 0
       OR COALESCE((l->>'credit')::numeric, 0) < 0
       OR (COALESCE((l->>'debit')::numeric, 0) = 0 AND COALESCE((l->>'credit')::numeric, 0) = 0)
  ) THEN
    RAISE EXCEPTION 'كل سطر لازم يكون فيه مبلغ مدين أو دائن صحيح';
  END IF;

  IF ABS(v_sum_dr - v_sum_cr) >= 0.005 OR v_sum_dr <= 0 THEN
    RAISE EXCEPTION 'القيد مش متوازن: المدين % والدائن %', v_sum_dr, v_sum_cr;
  END IF;

  v_entry_id := NULLIF(trim(COALESCE(p_entry->>'id', '')), '');
  IF v_entry_id IS NOT NULL THEN
    SELECT MAX(no), MAX(vno) INTO v_no, v_vno
    FROM public.journal_lines
    WHERE entry = v_entry_id;

    IF v_no IS NULL THEN
      RAISE EXCEPTION 'القيد غير موجود';
    END IF;

    DELETE FROM public.journal_lines WHERE entry = v_entry_id;

    IF v_kind = '' THEN
      v_vno := NULL;
    ELSIF v_vno IS NULL THEN
      SELECT COALESCE(MAX(vno), 0) + 1 INTO v_vno
      FROM public.journal_lines
      WHERE kind = v_kind;
    END IF;
  ELSE
    v_entry_id := 'j' || substr(md5(gen_random_uuid()::text), 1, 9);
    SELECT COALESCE(MAX(no), 0) + 1 INTO v_no FROM public.journal_lines;
    IF v_kind <> '' THEN
      SELECT COALESCE(MAX(vno), 0) + 1 INTO v_vno
      FROM public.journal_lines
      WHERE kind = v_kind;
    ELSE
      v_vno := NULL;
    END IF;
  END IF;

  INSERT INTO public.journal_lines (id, entry, no, date, project, "desc", ref, account, debit, credit, memo, kind, vno)
  SELECT
    v_entry_id || '-' || t.idx,
    v_entry_id,
    v_no,
    v_date,
    v_project,
    v_desc,
    v_ref,
    trim(t.line->>'account'),
    ROUND(COALESCE((t.line->>'debit')::numeric, 0), 2),
    ROUND(COALESCE((t.line->>'credit')::numeric, 0), 2),
    COALESCE(t.line->>'memo', ''),
    v_kind,
    v_vno
  FROM jsonb_array_elements(v_lines) WITH ORDINALITY AS t(line, idx);

  SELECT jsonb_agg(
    jsonb_build_object(
      'id', i.id,
      'entry', i.entry,
      'no', i.no,
      'date', to_char(i.date, 'YYYY-MM-DD'),
      'project', i.project,
      'desc', i."desc",
      'ref', i.ref,
      'account', i.account,
      'debit', i.debit,
      'credit', i.credit,
      'memo', i.memo,
      'kind', i.kind,
      'vno', i.vno
    ) ORDER BY split_part(i.id, '-', 2)::integer
  ) INTO v_out
  FROM public.journal_lines AS i
  WHERE i.entry = v_entry_id;

  RETURN v_out;
END;
$$;

CREATE OR REPLACE FUNCTION public.save_app_settings(p_settings jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = ''
AS $$
DECLARE
  v_keys text[] := ARRAY['projects','people','categories','workers','methods','clients'];
  v_k text;
  v_out jsonb := '{}'::jsonb;
  v_items jsonb;
BEGIN
  IF NOT private.is_admin() THEN
    RAISE EXCEPTION 'غير مصرح لك بالتعديل';
  END IF;

  FOREACH v_k IN ARRAY v_keys LOOP
    v_items := COALESCE(p_settings->v_k, '[]'::jsonb);
    IF jsonb_typeof(v_items) <> 'array' THEN
      v_items := '[]'::jsonb;
    END IF;
    INSERT INTO public.app_settings (key, items)
    VALUES (v_k, v_items)
    ON CONFLICT (key) DO UPDATE SET items = EXCLUDED.items;
    v_out := v_out || jsonb_build_object(v_k, v_items);
  END LOOP;

  RETURN v_out;
END;
$$;

-- 4. Enable RLS and attach policies
ALTER TABLE public.user_profiles ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.company_info ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.app_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.accounts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.expenses ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.custody ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.workers ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.invoices ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.journal_lines ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.bank_statements ENABLE ROW LEVEL SECURITY;

-- user_profiles policies
CREATE POLICY user_profiles_select ON public.user_profiles FOR SELECT TO authenticated
  USING ((SELECT auth.uid()) = user_id OR private.is_admin());
CREATE POLICY user_profiles_insert ON public.user_profiles FOR INSERT TO authenticated
  WITH CHECK (private.is_admin());
CREATE POLICY user_profiles_update ON public.user_profiles FOR UPDATE TO authenticated
  USING (private.is_admin()) WITH CHECK (private.is_admin());
CREATE POLICY user_profiles_delete ON public.user_profiles FOR DELETE TO authenticated
  USING (private.is_admin());

-- Accounting data table policies (active members read, admins mutate)
DO $$
DECLARE
  t text;
  tbls text[] := ARRAY[
    'company_info','app_settings','accounts','expenses',
    'custody','workers','invoices','journal_lines','bank_statements'
  ];
BEGIN
  FOREACH t IN ARRAY tbls LOOP
    EXECUTE format('CREATE POLICY %I ON public.%I FOR SELECT TO authenticated USING (private.is_active_member())', t || '_select', t);
    EXECUTE format('CREATE POLICY %I ON public.%I FOR INSERT TO authenticated WITH CHECK (private.is_admin())', t || '_insert', t);
    EXECUTE format('CREATE POLICY %I ON public.%I FOR UPDATE TO authenticated USING (private.is_admin()) WITH CHECK (private.is_admin())', t || '_update', t);
    EXECUTE format('CREATE POLICY %I ON public.%I FOR DELETE TO authenticated USING (private.is_admin())', t || '_delete', t);
  END LOOP;
END;
$$;

-- 5. Strict table, sequence, and function privileges
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM PUBLIC, anon;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA public FROM PUBLIC, anon;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA public FROM PUBLIC, anon;

GRANT USAGE ON SCHEMA public TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO authenticated;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO authenticated;
GRANT EXECUTE ON FUNCTION public.save_accounting_record(text, jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.save_journal_entry(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.save_app_settings(jsonb) TO authenticated;

ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE ALL ON TABLES FROM PUBLIC, anon;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO authenticated;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT USAGE, SELECT ON SEQUENCES TO authenticated;

-- ============ أجور اللحامين (welders_wages) ============
-- أجور اللحامين: اللحامين، الأمتار اليومية، وتوزيع الدفعات اللي متسجلة من غير اسم
create table public.welders (
  id text primary key,
  no integer not null,
  project text not null default '',
  name text not null check (btrim(name) <> ''),
  aliases jsonb not null default '[]'::jsonb check (jsonb_typeof(aliases) = 'array'),
  rate numeric(10,2) not null default 50 check (rate >= 0),
  unique (project, name)
);
create table public.weld_meters (
  welder_id text not null references public.welders(id) on delete restrict,
  date date not null,
  meters numeric(10,2) not null check (meters > 0 and meters <= 500),
  rate numeric(10,2) not null check (rate >= 0),
  primary key (welder_id, date)
);
create index weld_meters_date_idx on public.weld_meters (date);
create table public.weld_splits (
  worker_id text not null references public.workers(id) on delete cascade,
  welder_id text not null references public.welders(id) on delete restrict,
  amount numeric(14,2) not null check (amount > 0),
  primary key (worker_id, welder_id)
);
create index weld_splits_welder_idx on public.weld_splits (welder_id);

do $$ declare t text; begin
  foreach t in array array['welders','weld_meters','weld_splits'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('create policy %I on public.%I for select to authenticated using (private.is_active_member())', t||'_select', t);
    execute format('create policy %I on public.%I for insert to authenticated with check (private.is_admin())', t||'_insert', t);
    execute format('create policy %I on public.%I for update to authenticated using (private.is_admin()) with check (private.is_admin())', t||'_update', t);
    execute format('create policy %I on public.%I for delete to authenticated using (private.is_admin())', t||'_delete', t);
    execute format('revoke all on public.%I from public, anon, authenticated', t);
    execute format('grant select, insert, update, delete on public.%I to authenticated', t);
  end loop;
end $$;

-- أمتار يوم واحد: صفر أو فاضي يمسح خانة اليوم. السعر المسجل على يوم قديم ما يتغيرش
create function public.save_weld_day(p_date date, p_rows jsonb) returns jsonb
language plpgsql set search_path = '' as $$
declare x jsonb; m numeric; w public.welders%rowtype;
begin
  if not private.is_admin() then raise exception 'غير مصرح لك بالتعديل'; end if;
  if p_date is null then raise exception 'التاريخ مطلوب'; end if;
  if p_rows is null or jsonb_typeof(p_rows) <> 'array' then raise exception 'بيانات الأمتار مش صحيحة'; end if;
  for x in select value from jsonb_array_elements(p_rows) loop
    select * into w from public.welders where id = x->>'welder_id';
    if w.id is null then raise exception 'اللحام مش موجود'; end if;
    m := round(coalesce(nullif(btrim(x->>'meters'),''),'0')::numeric, 2);
    if m < 0 or m > 500 then raise exception 'أمتار % مش منطقية: %', w.name, m; end if;
    if m = 0 then delete from public.weld_meters where welder_id = w.id and date = p_date;
    else insert into public.weld_meters(welder_id, date, meters, rate) values (w.id, p_date, m, w.rate)
      on conflict (welder_id, date) do update set meters = excluded.meters;
    end if;
  end loop;
  return (select coalesce(jsonb_agg(to_jsonb(d)), '[]'::jsonb) from public.weld_meters d where d.date = p_date);
end $$;

-- لحام جديد أو تعديل. لو السعر اتغير، بيتطبق على الأيام من p_rate_from وطالع بس
create function public.save_welder(p_rec jsonb, p_rate_from date default null) returns jsonb
language plpgsql set search_path = '' as $$
declare v_id text := nullif(p_rec->>'id',''); v_name text := btrim(coalesce(p_rec->>'name','')); v_prj text := btrim(coalesce(p_rec->>'project',''));
  v_rate numeric := round(coalesce(nullif(p_rec->>'rate',''),'0')::numeric, 2); v_al jsonb := coalesce(p_rec->'aliases','[]'::jsonb); o public.welders%rowtype; clash text;
begin
  if not private.is_admin() then raise exception 'غير مصرح لك بالتعديل'; end if;
  if v_name = '' then raise exception 'اسم اللحام مطلوب'; end if;
  if v_prj = '' then raise exception 'المشروع مطلوب'; end if;
  if v_rate <= 0 then raise exception 'سعر المتر لازم يكون أكبر من صفر'; end if;
  perform pg_advisory_xact_lock(hashtext('public.welders'));
  select w.name into clash from public.welders w where w.project = v_prj and w.id is distinct from v_id
    and (w.name = v_name or w.aliases ? v_name or v_al ? w.name or exists (select 1 from jsonb_array_elements_text(v_al) a where w.aliases ? a)) limit 1;
  if clash is not null then raise exception 'الاسم ده مربوط بلحام تاني: %', clash; end if;
  if v_id is null then
    insert into public.welders(id, no, project, name, aliases, rate)
    select 'wd' || lpad((coalesce(max(no),0)+1)::text, 4, '0'), coalesce(max(no),0)+1, v_prj, v_name, v_al, v_rate from public.welders
    returning * into o;
  else
    update public.welders set project = v_prj, name = v_name, aliases = v_al, rate = v_rate where id = v_id returning * into o;
    if o.id is null then raise exception 'اللحام مش موجود'; end if;
    if p_rate_from is not null then update public.weld_meters set rate = v_rate where welder_id = v_id and date >= p_rate_from; end if;
  end if;
  return to_jsonb(o);
end $$;

-- توزيع دفعة متسجلة من غير اسم لحام
create function public.save_weld_split(p_worker_id text, p_rows jsonb) returns jsonb
language plpgsql set search_path = '' as $$
declare w public.workers%rowtype; t numeric;
begin
  if not private.is_admin() then raise exception 'غير مصرح لك بالتعديل'; end if;
  select * into w from public.workers where id = p_worker_id for update;
  if w.id is null then raise exception 'الدفعة مش موجودة'; end if;
  select coalesce(sum(round((x->>'amount')::numeric,2)),0) into t from jsonb_array_elements(coalesce(p_rows,'[]'::jsonb)) x;
  if t > w.amount then raise exception 'المجموع أكبر من مبلغ الدفعة'; end if;
  delete from public.weld_splits where worker_id = p_worker_id;
  insert into public.weld_splits(worker_id, welder_id, amount)
  select p_worker_id, x->>'welder_id', round((x->>'amount')::numeric,2) from jsonb_array_elements(coalesce(p_rows,'[]'::jsonb)) x where round((x->>'amount')::numeric,2) > 0;
  return (select coalesce(jsonb_agg(to_jsonb(s)), '[]'::jsonb) from public.weld_splits s where s.worker_id = p_worker_id);
end $$;
revoke all on function public.save_weld_day(date,jsonb), public.save_welder(jsonb,date), public.save_weld_split(text,jsonb) from public, anon;
grant execute on function public.save_weld_day(date,jsonb), public.save_welder(jsonb,date), public.save_weld_split(text,jsonb) to authenticated;
