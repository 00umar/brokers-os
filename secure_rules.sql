-- ============================================================
-- Brokers OS — COMPANY DATA ISOLATION
-- Run the WHOLE file in Supabase → SQL Editor → New query.
-- All-or-nothing: if any step fails, nothing is changed. Safe to run again.
--
-- What it does
--   1. Each company's staff can only see and change their own company's data
--   2. Nobody can make themselves super admin, change company, or approve themselves
--   3. Clients, pending and suspended accounts cannot read company data
--   4. Public pages keep working (active listings, sending an enquiry)
-- The previous rules are saved in security_backup.policies first.
-- ============================================================

BEGIN;

-- ── 0. Safety check: exactly one super admin, linked to a company ───────────
DO $$
DECLARE n int; linked int; names text;
BEGIN
  SELECT count(*), count(company_id), string_agg(full_name || ' <' || email || '>', ', ')
    INTO n, linked, names FROM public.profiles WHERE is_super_admin = true;
  IF n <> 1 THEN
    RAISE EXCEPTION 'STOPPED, nothing changed. Expected 1 super admin but found %: %', n, coalesce(names, 'none');
  END IF;
  IF linked <> 1 THEN
    RAISE EXCEPTION 'STOPPED, nothing changed. The super admin has no company. Create it in Company Settings first.';
  END IF;
END $$;

-- ── 1. Save the current rules ───────────────────────────────────────────────
CREATE SCHEMA IF NOT EXISTS security_backup;
REVOKE ALL ON SCHEMA security_backup FROM PUBLIC;
CREATE TABLE IF NOT EXISTS security_backup.policies AS
  SELECT now() AS saved_at, schemaname::text, tablename::text, policyname::text,
         permissive::text, roles::text[], cmd::text, qual::text, with_check::text
  FROM pg_policies WHERE schemaname = 'public';

-- ── 2. Columns the rules rely on ────────────────────────────────────────────
ALTER TABLE public.companies ADD COLUMN IF NOT EXISTS created_by uuid;
ALTER TABLE public.companies ALTER COLUMN created_by SET DEFAULT auth.uid();
ALTER TABLE public.intake_requests ADD COLUMN IF NOT EXISTS user_id uuid;

-- ── 3. Who is asking? ───────────────────────────────────────────────────────
-- The caller's company, only if they are active staff (not a client, not pending/suspended)
CREATE OR REPLACE FUNCTION public.my_company_id() RETURNS uuid
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT company_id FROM public.profiles
  WHERE id = auth.uid() AND role <> 'client' AND coalesce(status, 'active') = 'active'
$$;

-- The caller's role, under the same conditions
CREATE OR REPLACE FUNCTION public.my_staff_role() RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT CASE WHEN is_super_admin THEN 'admin' ELSE role END FROM public.profiles
  WHERE id = auth.uid() AND role <> 'client' AND coalesce(status, 'active') = 'active'
$$;

CREATE OR REPLACE FUNCTION public.am_super_admin() RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT coalesce((SELECT is_super_admin FROM public.profiles
                   WHERE id = auth.uid() AND coalesce(status, 'active') = 'active'), false)
$$;

-- True while the caller is not linked to any company (used during signup)
CREATE OR REPLACE FUNCTION public.i_have_no_company() RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT NOT EXISTS (SELECT 1 FROM public.profiles WHERE id = auth.uid() AND company_id IS NOT NULL)
$$;

GRANT EXECUTE ON FUNCTION public.my_company_id(), public.my_staff_role(),
  public.am_super_admin(), public.i_have_no_company() TO anon, authenticated, service_role;

-- ── 4. Protect the sensitive profile fields ─────────────────────────────────
CREATE OR REPLACE FUNCTION public.guard_profile() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  actor uuid := auth.uid();
  actor_role text;
  actor_company uuid;
  claiming boolean;
BEGIN
  -- SQL Editor, server functions and the signup trigger have no logged-in user
  IF actor IS NULL THEN RETURN NEW; END IF;

  IF TG_OP = 'INSERT' THEN
    NEW.is_super_admin := false;
    NEW.company_id := NULL;
    NEW.allowed_modules := NULL;
    IF NEW.role IS DISTINCT FROM 'client' THEN NEW.role := 'office_staff'; END IF;
    RETURN NEW;
  END IF;

  IF NEW.id IS DISTINCT FROM OLD.id OR NEW.email IS DISTINCT FROM OLD.email
     OR NEW.is_super_admin IS DISTINCT FROM OLD.is_super_admin THEN
    RAISE EXCEPTION 'This field cannot be changed here';
  END IF;

  -- Signup: link yourself, once, to a company you just created, as its admin
  claiming := actor = OLD.id AND OLD.company_id IS NULL AND NEW.company_id IS NOT NULL
    AND EXISTS (SELECT 1 FROM public.companies c WHERE c.id = NEW.company_id AND c.created_by = actor);

  IF NEW.company_id IS DISTINCT FROM OLD.company_id AND NOT claiming THEN
    RAISE EXCEPTION 'You cannot change which company an account belongs to';
  END IF;

  IF claiming THEN
    IF NEW.status IS DISTINCT FROM OLD.status
       OR (NEW.role IS DISTINCT FROM OLD.role AND NEW.role <> 'admin') THEN
      RAISE EXCEPTION 'You cannot change your own access';
    END IF;
    RETURN NEW;
  END IF;

  IF NEW.role IS DISTINCT FROM OLD.role OR NEW.status IS DISTINCT FROM OLD.status
     OR NEW.allowed_modules IS DISTINCT FROM OLD.allowed_modules THEN
    actor_role := public.my_staff_role();
    actor_company := public.my_company_id();
    IF actor_company IS NULL OR actor_company IS DISTINCT FROM OLD.company_id THEN
      RAISE EXCEPTION 'You cannot change this account''s access';
    ELSIF actor_role = 'admin' THEN
      NULL;
    ELSIF actor_role = 'manager' AND actor <> OLD.id AND OLD.role <> 'admin' AND NEW.role <> 'admin'
          AND NEW.allowed_modules IS NOT DISTINCT FROM OLD.allowed_modules THEN
      NULL;
    ELSE
      RAISE EXCEPTION 'You cannot change this account''s access';
    END IF;
  END IF;
  RETURN NEW;
END $$;

DROP TRIGGER IF EXISTS guard_profile ON public.profiles;
CREATE TRIGGER guard_profile BEFORE INSERT OR UPDATE ON public.profiles
  FOR EACH ROW EXECUTE FUNCTION public.guard_profile();

-- ── 5. Give old rows a company, so they stay visible to you ─────────────────
DO $$
DECLARE cid uuid; t text;
BEGIN
  SELECT company_id INTO cid FROM public.profiles WHERE is_super_admin = true;

  -- The demo workers' password is public, so it is replaced with a random one
  UPDATE auth.users SET encrypted_password = crypt(gen_random_uuid()::text, gen_salt('bf'))
  WHERE email IN ('emeka.okonkwo@765realty.com', 'aisha.musa@765realty.com',
                  'tunde.adeleke@765realty.com', 'fatima.ibrahim@765realty.com');
  UPDATE public.profiles SET company_id = cid
  WHERE company_id IS NULL
    AND email IN ('emeka.okonkwo@765realty.com', 'aisha.musa@765realty.com',
                  'tunde.adeleke@765realty.com', 'fatima.ibrahim@765realty.com');

  -- Use the real owner where it is known
  UPDATE public.phases p SET company_id = pr.company_id FROM public.projects pr
    WHERE p.project_id = pr.id AND p.company_id IS NULL AND pr.company_id IS NOT NULL;
  UPDATE public.tasks k SET company_id = pr.company_id FROM public.projects pr
    WHERE k.project_id = pr.id AND k.company_id IS NULL AND pr.company_id IS NOT NULL;
  UPDATE public.weekly_reports w SET company_id = p.company_id FROM public.profiles p
    WHERE w.worker_id = p.id AND w.company_id IS NULL AND p.company_id IS NOT NULL;
  UPDATE public.deals d SET company_id = c.company_id FROM public.clients c
    WHERE d.client_id = c.id AND d.company_id IS NULL AND c.company_id IS NOT NULL;

  -- Everything else predates multi-company support.
  -- (Enquiries from the public form stay unassigned: see the rule below.)
  FOREACH t IN ARRAY ARRAY['clients','deals','broker_notes','listings','projects','phases','tasks',
    'weekly_reports','leads','sales_tasks','offer_letters','social_connections','social_posts',
    'social_leads','activity_log']
  LOOP
    IF t = 'social_connections' AND EXISTS (SELECT 1 FROM public.social_connections WHERE company_id = cid) THEN
      CONTINUE; -- one connection per company
    END IF;
    EXECUTE format('UPDATE public.%I SET company_id = $1 WHERE company_id IS NULL', t) USING cid;
  END LOOP;

  -- New rows get the creator's company automatically
  FOREACH t IN ARRAY ARRAY['clients','deals','broker_notes','listings','projects','phases','tasks',
    'weekly_reports','leads','sales_tasks','offer_letters','social_connections','social_posts',
    'social_leads','activity_log','intake_requests']
  LOOP
    EXECUTE format('ALTER TABLE public.%I ALTER COLUMN company_id SET DEFAULT public.my_company_id()', t);
  END LOOP;
END $$;

-- ── 6. Remove every old rule on these tables, and switch protection on ──────
DO $$
DECLARE r record; t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['profiles','companies','clients','deals','broker_notes','intake_requests',
    'listings','projects','phases','tasks','task_evidence','task_notes','weekly_reports','report_task_items',
    'leads','sales_tasks','offer_letters','social_connections','social_posts','social_leads','activity_log',
    'whatsapp_connections','whatsapp_leads']
  LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t);
    FOR r IN SELECT policyname FROM pg_policies WHERE schemaname = 'public' AND tablename = t LOOP
      EXECUTE format('DROP POLICY %I ON public.%I', r.policyname, t);
    END LOOP;
  END LOOP;

  -- ── 7. New rules: own company only ────────────────────────────────────────
  FOREACH t IN ARRAY ARRAY['clients','deals','projects','phases','tasks','weekly_reports','leads',
    'sales_tasks','offer_letters','social_connections','social_posts','social_leads','activity_log',
    'whatsapp_connections','whatsapp_leads']
  LOOP
    EXECUTE format('CREATE POLICY "Own company only" ON public.%I FOR ALL TO authenticated
      USING (company_id = (SELECT public.my_company_id()))
      WITH CHECK (company_id = (SELECT public.my_company_id()))', t);
  END LOOP;
END $$;

-- Records that belong to a parent record follow the parent's rule
CREATE POLICY "Own company only" ON public.task_evidence FOR ALL TO authenticated
  USING (EXISTS (SELECT 1 FROM public.tasks k WHERE k.id = task_id))
  WITH CHECK (EXISTS (SELECT 1 FROM public.tasks k WHERE k.id = task_id));
CREATE POLICY "Own company only" ON public.task_notes FOR ALL TO authenticated
  USING (EXISTS (SELECT 1 FROM public.tasks k WHERE k.id = task_id))
  WITH CHECK (EXISTS (SELECT 1 FROM public.tasks k WHERE k.id = task_id));
CREATE POLICY "Own company only" ON public.report_task_items FOR ALL TO authenticated
  USING (EXISTS (SELECT 1 FROM public.weekly_reports w WHERE w.id = report_id))
  WITH CHECK (EXISTS (SELECT 1 FROM public.weekly_reports w WHERE w.id = report_id));
CREATE POLICY "Own company only" ON public.broker_notes FOR ALL TO authenticated
  USING (company_id = (SELECT public.my_company_id()))
  WITH CHECK (company_id = (SELECT public.my_company_id())
    AND (deal_id IS NULL OR EXISTS (SELECT 1 FROM public.deals d WHERE d.id = deal_id)));

-- Listings: the public sees active ones; staff manage their own
CREATE POLICY "Public sees active listings" ON public.listings FOR SELECT USING (status = 'active');
CREATE POLICY "Own company only" ON public.listings FOR ALL TO authenticated
  USING (company_id = (SELECT public.my_company_id()))
  WITH CHECK (company_id = (SELECT public.my_company_id()));

-- Enquiries: anyone can send one, staff see their own, clients see what they sent.
-- Public-form enquiries have no company yet, so only the super admin sees those.
CREATE POLICY "Anyone can send an enquiry" ON public.intake_requests FOR INSERT TO anon, authenticated
  WITH CHECK (company_id IS NOT DISTINCT FROM (SELECT public.my_company_id())
    AND (user_id IS NULL OR user_id = auth.uid()));
CREATE POLICY "Own company only" ON public.intake_requests FOR ALL TO authenticated
  USING (company_id = (SELECT public.my_company_id()) OR (company_id IS NULL AND (SELECT public.am_super_admin())))
  WITH CHECK (company_id = (SELECT public.my_company_id()) OR (company_id IS NULL AND (SELECT public.am_super_admin())));
CREATE POLICY "Clients see their own enquiries" ON public.intake_requests FOR SELECT TO authenticated
  USING (user_id = auth.uid());

-- Profiles: yourself and your colleagues
CREATE POLICY "See self and colleagues" ON public.profiles FOR SELECT TO authenticated
  USING (id = auth.uid() OR company_id = (SELECT public.my_company_id()));
CREATE POLICY "Create own profile" ON public.profiles FOR INSERT TO authenticated
  WITH CHECK (id = auth.uid());
CREATE POLICY "Update own profile" ON public.profiles FOR UPDATE TO authenticated
  USING (id = auth.uid()) WITH CHECK (id = auth.uid());
CREATE POLICY "Admins and managers update colleagues" ON public.profiles FOR UPDATE TO authenticated
  USING (company_id = (SELECT public.my_company_id()) AND (SELECT public.my_staff_role()) IN ('admin', 'manager'))
  WITH CHECK (company_id = (SELECT public.my_company_id()));

-- Companies: your own; a new signup can create one
CREATE POLICY "See own company" ON public.companies FOR SELECT TO authenticated
  USING (id = (SELECT public.my_company_id())
    OR (created_by = auth.uid() AND (SELECT public.i_have_no_company())));
CREATE POLICY "New signup creates a company" ON public.companies FOR INSERT TO authenticated
  WITH CHECK (created_by = auth.uid() AND (SELECT public.i_have_no_company()));
CREATE POLICY "Admins update own company" ON public.companies FOR UPDATE TO authenticated
  USING (id = (SELECT public.my_company_id()) AND (SELECT public.my_staff_role()) = 'admin')
  WITH CHECK (id = (SELECT public.my_company_id()));

NOTIFY pgrst, 'reload schema';
COMMIT;

-- ── Result: staff accounts with no company. They now see no company data. ───
SELECT full_name, email, role, status, 'no company: cannot see any data' AS note
FROM public.profiles
WHERE company_id IS NULL AND role <> 'client'
ORDER BY created_at;
