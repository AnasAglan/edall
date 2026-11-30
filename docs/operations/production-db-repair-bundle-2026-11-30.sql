-- ED-ALL Production DB repair bundle
-- Target: Production project 41c4997e-3169-4ff8-bf15-3da064df3594
-- Generated from the reviewed source migrations on 2026-11-30.
-- IMPORTANT: This script is for Production only. It is NOT applied automatically.
-- Run from Lovable Cloud SQL editor against the Production database after confirming
-- that a current recoverable backup exists. Do not run against Staging.
--
-- This is one SQL execution and one transaction. Any failed pre/post assertion
-- rolls back the entire batch. No migration-ledger rows are fabricated.
--
-- It does NOT:
--   * change user roles, credentials, wallets or existing wallet balances;
--   * delete or modify course, enrollment, lesson, exam, result or attempt data;
--   * enable Paymob or Fawry or alter provider settings;
--   * alter the public "Anyone can view courses" policy.
--
-- Existing wallet rows, transactions, role rows, course data, and provider
-- settings are fingerprinted before and checked again before COMMIT.

BEGIN;
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '10min';

DO $preflight$
BEGIN
  IF to_regprocedure('public.setup_new_user(uuid,text,text,text)') IS NULL THEN
    RAISE EXCEPTION 'Preflight failed: secure setup_new_user(uuid,text,text,text) is missing.';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM auth.users AS u
    LEFT JOIN public.profiles AS p ON p.id = u.id
    WHERE p.id IS NULL
      AND NOT EXISTS (
        SELECT 1 FROM public.user_roles AS r WHERE r.user_id = u.id
      )
  ) THEN
    RAISE EXCEPTION 'Preflight failed: an Auth account lacks both a profile and a role. Manual review is required; no role will be guessed.';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM pg_catalog.pg_policies AS p
    WHERE p.schemaname = 'public'
      AND p.tablename = 'courses'
      AND p.policyname = 'Anyone can view courses'
      AND p.cmd = 'SELECT'
      AND 'public' = ANY (p.roles)
      AND COALESCE(p.qual, '') = 'true'
  ) THEN
    RAISE EXCEPTION 'Preflight failed: the public course SELECT policy is not in its expected state. The script will not recreate or weaken it.';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM information_schema.columns
    WHERE table_schema = 'public'
      AND table_name = 'lessons'
      AND column_name = 'is_final'
  ) THEN
    -- Use dynamic SQL because this column is absent in the audited Production schema.
    IF EXISTS (
      SELECT 1
      FROM public.lessons
      WHERE is_final IS TRUE
      GROUP BY course_id
      HAVING count(*) > 1
    ) THEN
      RAISE EXCEPTION 'Preflight failed: a course already has multiple final lessons.';
    END IF;
  END IF;
END;
$preflight$;

-- Preserve existing rows and values for critical business data.
CREATE TEMP TABLE edall_db_guard ON COMMIT DROP AS
SELECT
  (SELECT count(*) FROM public.user_roles) AS role_rows,
  (SELECT md5(COALESCE(string_agg(user_id::text || ':' || role::text, '|' ORDER BY user_id::text, role::text), '')) FROM public.user_roles) AS role_fingerprint,
  (SELECT count(*) FROM public.wallet_transactions) AS wallet_transaction_rows,
  (SELECT md5(COALESCE(string_agg(id::text || ':' || user_id::text || ':' || amount::text || ':' || type || ':' || COALESCE(note,'') || ':' || COALESCE(created_by::text,''), '|' ORDER BY id::text), '')) FROM public.wallet_transactions) AS wallet_transaction_fingerprint,
  (SELECT count(*) FROM public.courses) AS course_rows,
  (SELECT md5(COALESCE(string_agg(id::text || ':' || title || ':' || COALESCE(description,'') || ':' || COALESCE(image_url,'') || ':' || price::text || ':' || created_by::text, '|' ORDER BY id::text), '')) FROM public.courses) AS course_fingerprint,
  (SELECT count(*) FROM public.enrollments) AS enrollment_rows,
  (SELECT count(*) FROM public.exam_attempts) AS exam_attempt_rows,
  (SELECT count(*) FROM public.exam_results) AS exam_result_rows,
  (SELECT count(*) FROM public.course_certificates) AS certificate_rows,
  (SELECT count(*) FROM public.payment_provider_settings) AS provider_setting_rows,
  (SELECT md5(COALESCE(string_agg(id::text || ':' || provider_code || ':' || enabled::text || ':' || currency || ':' || COALESCE(display_name,'') || ':' || COALESCE(secret_binding_name,''), '|' ORDER BY id::text), '')) FROM public.payment_provider_settings) AS provider_setting_fingerprint;

CREATE TEMP TABLE edall_wallet_guard ON COMMIT DROP AS
SELECT user_id, balance
FROM public.wallets;



-- ============================================================================
-- Source migration: 20261118193000_repair_orphaned_auth_profiles.sql
-- Repair only Auth accounts with an existing role but missing profile
-- ============================================================================

-- Repair legacy Auth accounts whose profile row was missed by the old browser bootstrap.
-- Only accounts that already have a persisted role are eligible. Existing roles,
-- credentials, balances, course data, and profile rows are never overwritten.

DO $repair$
DECLARE
    _account record;
BEGIN
    -- Serialize with the auth.users signup trigger so a concurrent signup cannot
    -- race this one-time repair.
    PERFORM pg_catalog.pg_advisory_xact_lock(
        pg_catalog.hashtextextended('edall-initial-admin-bootstrap', 0)
    );

    FOR _account IN
        SELECT
            u.id,
            COALESCE(
                NULLIF(pg_catalog.btrim(u.raw_user_meta_data->>'name'), ''),
                u.email
            ) AS account_name,
            u.email
        FROM auth.users AS u
        LEFT JOIN public.profiles AS p ON p.id = u.id
        WHERE p.id IS NULL
          AND EXISTS (
              SELECT 1
              FROM public.user_roles AS r
              WHERE r.user_id = u.id
          )
        ORDER BY u.created_at, u.id
    LOOP
        -- setup_new_user inserts the missing profile and wallet, then returns
        -- without changing roles because this account already has a role.
        PERFORM public.setup_new_user(
            _account.id,
            _account.account_name,
            _account.email,
            NULL
        );
    END LOOP;
END;
$repair$;

-- Also fill a missing zero-balance wallet for a user who already has both an
-- Auth account, a profile, and a role. Existing balances are untouched.
INSERT INTO public.wallets (user_id, balance)
SELECT DISTINCT u.id, 0
FROM auth.users AS u
JOIN public.profiles AS p ON p.id = u.id
JOIN public.user_roles AS r ON r.user_id = u.id
LEFT JOIN public.wallets AS w ON w.user_id = u.id
WHERE w.user_id IS NULL
ON CONFLICT (user_id) DO NOTHING;



-- ============================================================================
-- Source migration: 20261122123000_admin_user_directory_rpc.sql
-- AAL2-protected admin user directory
-- ============================================================================

-- AAL2-protected administrator directory.
-- Includes Auth users with missing profiles/roles so account-integrity issues are visible
-- instead of silently omitting accounts or assigning a guessed default role.

CREATE OR REPLACE FUNCTION public.admin_list_users(
  _term text DEFAULT '',
  _limit integer DEFAULT 100,
  _offset integer DEFAULT 0
)
RETURNS TABLE (
  id uuid,
  email text,
  name text,
  phone text,
  avatar_url text,
  bio text,
  banned boolean,
  roles public.app_role[],
  last_active timestamptz,
  joined_at timestamptz,
  public_id text,
  profile_state text,
  role_state text
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  _admin_id uuid := auth.uid();
  _needle text := left(btrim(COALESCE(_term, '')), 100);
BEGIN
  IF _admin_id IS NULL
     OR NOT public.has_role(_admin_id, 'admin'::public.app_role)
     OR NOT public.admin_mfa_verified() THEN
    RAISE EXCEPTION 'ADMIN_MFA_REQUIRED';
  END IF;

  RETURN QUERY
  SELECT
    u.id,
    COALESCE(p.email, u.email, ''),
    COALESCE(NULLIF(p.name, ''), NULLIF(u.raw_user_meta_data ->> 'name', ''), u.email, ''),
    p.phone,
    p.avatar_url,
    p.bio,
    COALESCE(p.banned, false),
    COALESCE(role_data.roles, ARRAY[]::public.app_role[]),
    p.last_active,
    COALESCE(p.joined_at, u.created_at),
    p.public_id,
    CASE WHEN p.id IS NULL THEN 'missing' ELSE 'ready' END,
    CASE
      WHEN COALESCE(cardinality(role_data.roles), 0) = 0 THEN 'missing'
      ELSE 'ready'
    END
  FROM auth.users AS u
  LEFT JOIN public.profiles AS p ON p.id = u.id
  LEFT JOIN LATERAL (
    SELECT array_agg(DISTINCT ur.role ORDER BY ur.role) AS roles
    FROM public.user_roles AS ur
    WHERE ur.user_id = u.id
  ) AS role_data ON true
  WHERE
    _needle = ''
    OR COALESCE(p.name, u.raw_user_meta_data ->> 'name', '') ILIKE '%' || _needle || '%'
    OR COALESCE(p.email, u.email, '') ILIKE '%' || _needle || '%'
    OR COALESCE(p.public_id, '') ILIKE '%' || _needle || '%'
  ORDER BY COALESCE(NULLIF(p.name, ''), u.email, ''), u.created_at DESC
  LIMIT LEAST(GREATEST(COALESCE(_limit, 100), 1), 100)
  OFFSET GREATEST(COALESCE(_offset, 0), 0);
END;
$function$;

REVOKE ALL ON FUNCTION public.admin_list_users(text, integer, integer)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_list_users(text, integer, integer)
  TO authenticated;

COMMENT ON FUNCTION public.admin_list_users(text, integer, integer)
  IS 'AAL2-gated admin user directory. Includes Auth users with missing profile/role state; never exposes credentials or raw Auth metadata.';



-- ============================================================================
-- Source migration: 20261122130000_pin_discussion_answers.sql
-- Pin discussion answers with audited capability checks
-- ============================================================================

-- Support pinning important answers independently from discussion topics.
-- All writes pass through a course-capability checked, audited RPC.

ALTER TABLE public.discussion_posts
  ADD COLUMN IF NOT EXISTS is_pinned boolean NOT NULL DEFAULT false;

CREATE INDEX IF NOT EXISTS discussion_posts_pinned_idx
  ON public.discussion_posts(topic_id,is_pinned DESC,created_at ASC);

CREATE OR REPLACE FUNCTION public.set_discussion_post_pinned(
  _post_id uuid,
  _pinned boolean
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  _course_id uuid;
  _actor_id uuid := auth.uid();
BEGIN
  IF _actor_id IS NULL THEN
    RAISE EXCEPTION 'AUTH_REQUIRED';
  END IF;
  IF _post_id IS NULL OR _pinned IS NULL THEN
    RAISE EXCEPTION 'INVALID_DISCUSSION_PIN';
  END IF;

  SELECT topic.course_id
  INTO _course_id
  FROM public.discussion_posts AS post
  JOIN public.discussion_topics AS topic ON topic.id = post.topic_id
  WHERE post.id = _post_id;

  IF NOT FOUND
     OR NOT public.has_course_capability(_course_id,'discussions') THEN
    RAISE EXCEPTION 'NOT_ALLOWED';
  END IF;

  IF public.has_role(_actor_id,'admin'::public.app_role)
     AND NOT public.admin_mfa_verified() THEN
    RAISE EXCEPTION 'ADMIN_MFA_REQUIRED';
  END IF;

  UPDATE public.discussion_posts
  SET is_pinned = _pinned,
      updated_at = now()
  WHERE id = _post_id;

  PERFORM public.write_platform_audit_event(
    CASE WHEN _pinned THEN 'discussion_answer_pinned' ELSE 'discussion_answer_unpinned' END,
    'discussion_posts',
    _post_id,
    _course_id,
    jsonb_build_object('is_pinned',_pinned)
  );

  RETURN true;
END;
$function$;

REVOKE ALL ON FUNCTION public.set_discussion_post_pinned(uuid,boolean) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.set_discussion_post_pinned(uuid,boolean)
  TO authenticated;

COMMENT ON COLUMN public.discussion_posts.is_pinned
  IS 'Marks an important answer within its topic; updates are restricted to the audited pin RPC.';

-- Keep the feed scoped to enrolled learners and course-capable staff, and expose
-- only the public answer fields plus the pin state required by the UI.
CREATE OR REPLACE FUNCTION public.get_course_discussion_feed(_course_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  _feed jsonb;
BEGIN
  IF auth.uid() IS NULL OR NOT (
    public.has_course_capability(_course_id,'discussions')
    OR EXISTS (
      SELECT 1
      FROM public.enrollments AS enrollment
      WHERE enrollment.course_id = _course_id
        AND enrollment.user_id = auth.uid()
    )
  ) THEN
    RAISE EXCEPTION 'NOT_ALLOWED';
  END IF;

  SELECT COALESCE(
    jsonb_agg(
      jsonb_build_object(
        'id',topic.id,
        'course_id',topic.course_id,
        'lesson_id',topic.lesson_id,
        'author_id',topic.author_id,
        'author_name',profile.name,
        'title',topic.title,
        'is_pinned',topic.is_pinned,
        'is_locked',topic.is_locked,
        'is_hidden',topic.is_hidden,
        'created_at',topic.created_at,
        'posts',COALESCE((
          SELECT jsonb_agg(
            jsonb_build_object(
              'id',post.id,
              'author_id',post.author_id,
              'author_name',author_profile.name,
              'content',post.content,
              'created_at',post.created_at,
              'is_hidden',post.is_hidden,
              'is_pinned',post.is_pinned
            )
            ORDER BY post.is_pinned DESC,post.created_at ASC
          )
          FROM public.discussion_posts AS post
          JOIN public.profiles AS author_profile ON author_profile.id = post.author_id
          WHERE post.topic_id = topic.id
            AND (
              NOT post.is_hidden
              OR public.has_course_capability(_course_id,'discussions')
            )
        ),'[]'::jsonb)
      )
      ORDER BY topic.is_pinned DESC,topic.created_at DESC
    ),
    '[]'::jsonb
  )
  INTO _feed
  FROM public.discussion_topics AS topic
  JOIN public.profiles AS profile ON profile.id = topic.author_id
  WHERE topic.course_id = _course_id
    AND (
      NOT topic.is_hidden
      OR public.has_course_capability(_course_id,'discussions')
    );

  RETURN _feed;
END;
$function$;

REVOKE ALL ON FUNCTION public.get_course_discussion_feed(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_course_discussion_feed(uuid)
  TO authenticated;



-- ============================================================================
-- Source migration: 20261122140000_attendance_reports_alerts.sql
-- Attendance lesson links, reports and absence alerts
-- ============================================================================

-- Attendance reporting, optional lesson links, and configurable idempotent absence alerts.
-- No direct client writes to alert tables: all mutations go through audited RPCs.

ALTER TABLE public.attendance_sessions
  ADD COLUMN IF NOT EXISTS lesson_id uuid
  REFERENCES public.lessons(id) ON DELETE SET NULL;

CREATE INDEX IF NOT EXISTS attendance_sessions_lesson_idx
  ON public.attendance_sessions(lesson_id,starts_at DESC)
  WHERE lesson_id IS NOT NULL;

CREATE TABLE IF NOT EXISTS public.attendance_alert_settings (
  course_id uuid PRIMARY KEY REFERENCES public.courses(id) ON DELETE CASCADE,
  threshold_percent numeric(5,2) NOT NULL
    CHECK (threshold_percent > 0 AND threshold_percent <= 100),
  updated_by uuid NOT NULL REFERENCES auth.users(id) ON DELETE RESTRICT,
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.attendance_alert_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  course_id uuid NOT NULL REFERENCES public.courses(id) ON DELETE CASCADE,
  student_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  threshold_percent numeric(5,2) NOT NULL
    CHECK (threshold_percent > 0 AND threshold_percent <= 100),
  absent_count integer NOT NULL CHECK (absent_count >= 0),
  tracked_count integer NOT NULL CHECK (tracked_count > 0),
  absence_rate_percent numeric(5,2) NOT NULL
    CHECK (absence_rate_percent >= 0 AND absence_rate_percent <= 100),
  notification_id uuid REFERENCES public.notifications(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE(course_id,student_id,threshold_percent)
);

CREATE INDEX IF NOT EXISTS attendance_alert_events_course_created_idx
  ON public.attendance_alert_events(course_id,created_at DESC);

ALTER TABLE public.attendance_alert_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.attendance_alert_events ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON public.attendance_alert_settings FROM PUBLIC,anon,authenticated;
REVOKE ALL ON public.attendance_alert_events FROM PUBLIC,anon,authenticated;

DROP FUNCTION IF EXISTS public.create_attendance_session(uuid,text,timestamptz);

CREATE OR REPLACE FUNCTION public.create_attendance_session(
  _course_id uuid,
  _title text,
  _starts_at timestamptz DEFAULT now(),
  _lesson_id uuid DEFAULT NULL
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  _id uuid;
BEGIN
  IF auth.uid() IS NULL
     OR NOT public.has_course_capability(_course_id,'attendance') THEN
    RAISE EXCEPTION 'NOT_ALLOWED';
  END IF;
  IF public.has_role(auth.uid(),'admin'::public.app_role)
     AND NOT public.admin_mfa_verified() THEN
    RAISE EXCEPTION 'ADMIN_MFA_REQUIRED';
  END IF;
  IF length(btrim(COALESCE(_title,''))) NOT BETWEEN 1 AND 180
     OR _starts_at IS NULL THEN
    RAISE EXCEPTION 'INVALID_ATTENDANCE_SESSION';
  END IF;
  IF _lesson_id IS NOT NULL AND NOT EXISTS (
    SELECT 1
    FROM public.lessons AS lesson
    WHERE lesson.id = _lesson_id
      AND lesson.course_id = _course_id
  ) THEN
    RAISE EXCEPTION 'LESSON_NOT_IN_COURSE';
  END IF;

  INSERT INTO public.attendance_sessions(course_id,lesson_id,title,starts_at,created_by)
  VALUES (_course_id,_lesson_id,btrim(_title),_starts_at,auth.uid())
  RETURNING id INTO _id;

  PERFORM public.write_platform_audit_event(
    'attendance_session_created',
    'attendance_sessions',
    _id,
    _course_id,
    jsonb_build_object('title',btrim(_title),'starts_at',_starts_at,'lesson_id',_lesson_id)
  );
  RETURN _id;
END;
$function$;

REVOKE ALL ON FUNCTION public.create_attendance_session(uuid,text,timestamptz,uuid)
  FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.create_attendance_session(uuid,text,timestamptz,uuid)
  TO authenticated;

CREATE OR REPLACE FUNCTION public.set_course_absence_threshold(
  _course_id uuid,
  _threshold_percent numeric
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
BEGIN
  IF auth.uid() IS NULL
     OR NOT public.has_course_capability(_course_id,'attendance') THEN
    RAISE EXCEPTION 'NOT_ALLOWED';
  END IF;
  IF public.has_role(auth.uid(),'admin'::public.app_role)
     AND NOT public.admin_mfa_verified() THEN
    RAISE EXCEPTION 'ADMIN_MFA_REQUIRED';
  END IF;
  IF _threshold_percent IS NOT NULL
     AND (_threshold_percent <= 0 OR _threshold_percent > 100) THEN
    RAISE EXCEPTION 'INVALID_ABSENCE_THRESHOLD';
  END IF;

  IF _threshold_percent IS NULL THEN
    DELETE FROM public.attendance_alert_settings
    WHERE course_id = _course_id;
  ELSE
    INSERT INTO public.attendance_alert_settings(
      course_id,threshold_percent,updated_by,updated_at
    )
    VALUES (_course_id,_threshold_percent,auth.uid(),now())
    ON CONFLICT (course_id)
    DO UPDATE SET
      threshold_percent = EXCLUDED.threshold_percent,
      updated_by = EXCLUDED.updated_by,
      updated_at = EXCLUDED.updated_at;
  END IF;

  PERFORM public.write_platform_audit_event(
    'attendance_absence_threshold_updated',
    'attendance_alert_settings',
    NULL,
    _course_id,
    jsonb_build_object('threshold_percent',_threshold_percent)
  );
  RETURN true;
END;
$function$;

REVOKE ALL ON FUNCTION public.set_course_absence_threshold(uuid,numeric) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.set_course_absence_threshold(uuid,numeric)
  TO authenticated;

CREATE OR REPLACE FUNCTION public.mark_attendance(
  _session_id uuid,
  _student_id uuid,
  _status text,
  _note text DEFAULT ''
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  _course_id uuid;
  _session_starts_at timestamptz;
  _course_owner uuid;
  _course_title text;
  _student_name text;
  _record_id uuid;
  _notification_id uuid;
  _alert_id uuid;
  _threshold numeric(5,2);
  _absent_count integer;
  _tracked_count integer;
  _absence_rate numeric(5,2);
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'AUTH_REQUIRED';
  END IF;

  SELECT session.course_id,session.starts_at
  INTO _course_id,_session_starts_at
  FROM public.attendance_sessions AS session
  WHERE session.id = _session_id;

  IF NOT FOUND OR NOT public.has_course_capability(_course_id,'attendance') THEN
    RAISE EXCEPTION 'NOT_ALLOWED';
  END IF;
  IF public.has_role(auth.uid(),'admin'::public.app_role)
     AND NOT public.admin_mfa_verified() THEN
    RAISE EXCEPTION 'ADMIN_MFA_REQUIRED';
  END IF;
  IF _status NOT IN ('present','absent','late','excused')
     OR length(COALESCE(_note,'')) > 500 THEN
    RAISE EXCEPTION 'INVALID_ATTENDANCE';
  END IF;
  IF NOT EXISTS (
    SELECT 1
    FROM public.enrollments AS enrollment
    WHERE enrollment.course_id = _course_id
      AND enrollment.user_id = _student_id
      AND enrollment.enrolled_at <= _session_starts_at
  ) THEN
    RAISE EXCEPTION 'STUDENT_NOT_ENROLLED';
  END IF;

  INSERT INTO public.attendance_records(session_id,student_id,status,note,marked_by)
  VALUES (_session_id,_student_id,_status,COALESCE(_note,''),auth.uid())
  ON CONFLICT (session_id,student_id)
  DO UPDATE SET
    status = EXCLUDED.status,
    note = EXCLUDED.note,
    marked_by = EXCLUDED.marked_by,
    marked_at = now()
  RETURNING id INTO _record_id;

  PERFORM public.write_platform_audit_event(
    'attendance_marked',
    'attendance_records',
    _record_id,
    _course_id,
    jsonb_build_object('session_id',_session_id,'student_id',_student_id,'status',_status)
  );

  SELECT setting.threshold_percent
  INTO _threshold
  FROM public.attendance_alert_settings AS setting
  WHERE setting.course_id = _course_id;

  IF _threshold IS NOT NULL THEN
    SELECT
      count(*) FILTER (WHERE record.status = 'absent')::integer,
      count(*) FILTER (WHERE record.status IN ('present','late','absent'))::integer
    INTO _absent_count,_tracked_count
    FROM public.attendance_records AS record
    JOIN public.attendance_sessions AS session ON session.id = record.session_id
    WHERE session.course_id = _course_id
      AND record.student_id = _student_id;

    IF COALESCE(_tracked_count,0) > 0 THEN
      _absence_rate := round(_absent_count::numeric * 100 / _tracked_count,2);
      IF _absence_rate >= _threshold THEN
        INSERT INTO public.attendance_alert_events(
          course_id,student_id,threshold_percent,absent_count,tracked_count,absence_rate_percent
        )
        VALUES (
          _course_id,_student_id,_threshold,_absent_count,_tracked_count,_absence_rate
        )
        ON CONFLICT (course_id,student_id,threshold_percent) DO NOTHING
        RETURNING id INTO _alert_id;

        IF _alert_id IS NOT NULL THEN
          SELECT course.created_by,course.title
          INTO _course_owner,_course_title
          FROM public.courses AS course
          WHERE course.id = _course_id;

          SELECT COALESCE(profile.name,'طالب')
          INTO _student_name
          FROM public.profiles AS profile
          WHERE profile.id = _student_id;
          _student_name := COALESCE(_student_name,'طالب');

          IF _course_owner IS NOT NULL THEN
            INSERT INTO public.notifications(user_id,title,message,type)
            VALUES (
              _course_owner,
              'تنبيه ارتفاع نسبة الغياب',
              'تجاوز غياب ' || _student_name || ' نسبة ' ||
                _absence_rate::text || '% في دورة ' || COALESCE(_course_title,''),
              'warning'
            )
            RETURNING id INTO _notification_id;

            UPDATE public.attendance_alert_events
            SET notification_id = _notification_id
            WHERE id = _alert_id;
          END IF;

          PERFORM public.write_platform_audit_event(
            'attendance_absence_threshold_reached',
            'attendance_alert_events',
            _alert_id,
            _course_id,
            jsonb_build_object(
              'student_id',_student_id,
              'threshold_percent',_threshold,
              'absence_rate_percent',_absence_rate,
              'absent_count',_absent_count,
              'tracked_count',_tracked_count
            )
          );
        END IF;
      END IF;
    END IF;
  END IF;

  RETURN _record_id;
END;
$function$;

REVOKE ALL ON FUNCTION public.mark_attendance(uuid,uuid,text,text)
  FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.mark_attendance(uuid,uuid,text,text)
  TO authenticated;

CREATE OR REPLACE FUNCTION public.get_attendance_report(
  _course_id uuid,
  _from timestamptz DEFAULT NULL,
  _to timestamptz DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  _sessions integer;
  _enrolled integer;
  _expected_slots integer;
  _records integer;
  _present integer;
  _late integer;
  _absent integer;
  _excused integer;
  _tracked integer;
  _threshold numeric(5,2);
  _students jsonb;
BEGIN
  IF auth.uid() IS NULL
     OR NOT public.has_course_capability(_course_id,'attendance') THEN
    RAISE EXCEPTION 'NOT_ALLOWED';
  END IF;
  IF public.has_role(auth.uid(),'admin'::public.app_role)
     AND NOT public.admin_mfa_verified() THEN
    RAISE EXCEPTION 'ADMIN_MFA_REQUIRED';
  END IF;
  IF _from IS NOT NULL AND _to IS NOT NULL AND _to < _from THEN
    RAISE EXCEPTION 'INVALID_ATTENDANCE_DATE_RANGE';
  END IF;

  SELECT count(*)::integer
  INTO _sessions
  FROM public.attendance_sessions AS session
  WHERE session.course_id = _course_id
    AND (_from IS NULL OR session.starts_at >= _from)
    AND (_to IS NULL OR session.starts_at <= _to);

  SELECT count(*)::integer
  INTO _enrolled
  FROM public.enrollments AS enrollment
  WHERE enrollment.course_id = _course_id;

  SELECT count(*)::integer
  INTO _expected_slots
  FROM public.attendance_sessions AS session
  JOIN public.enrollments AS enrollment
    ON enrollment.course_id = session.course_id
   AND enrollment.enrolled_at <= session.starts_at
  WHERE session.course_id = _course_id
    AND (_from IS NULL OR session.starts_at >= _from)
    AND (_to IS NULL OR session.starts_at <= _to);

  SELECT
    count(record.id)::integer,
    count(record.id) FILTER (WHERE record.status = 'present')::integer,
    count(record.id) FILTER (WHERE record.status = 'late')::integer,
    count(record.id) FILTER (WHERE record.status = 'absent')::integer,
    count(record.id) FILTER (WHERE record.status = 'excused')::integer
  INTO _records,_present,_late,_absent,_excused
  FROM public.attendance_sessions AS session
  JOIN public.attendance_records AS record ON record.session_id = session.id
  JOIN public.enrollments AS enrollment
    ON enrollment.course_id = session.course_id
   AND enrollment.user_id = record.student_id
   AND enrollment.enrolled_at <= session.starts_at
  WHERE session.course_id = _course_id
    AND (_from IS NULL OR session.starts_at >= _from)
    AND (_to IS NULL OR session.starts_at <= _to);

  _tracked := COALESCE(_present,0) + COALESCE(_late,0) + COALESCE(_absent,0);

  SELECT setting.threshold_percent
  INTO _threshold
  FROM public.attendance_alert_settings AS setting
  WHERE setting.course_id = _course_id;

  SELECT COALESCE(
    jsonb_agg(
      jsonb_build_object(
        'student_id',student_stats.student_id,
        'student_name',student_stats.student_name,
        'public_id',student_stats.public_id,
        'present',student_stats.present_count,
        'late',student_stats.late_count,
        'absent',student_stats.absent_count,
        'excused',student_stats.excused_count,
        'absence_denominator',student_stats.absence_denominator,
        'absence_rate_percent',CASE
          WHEN student_stats.absence_denominator = 0 THEN NULL
          ELSE round(student_stats.absent_count::numeric * 100 / student_stats.absence_denominator,2)
        END
      )
      ORDER BY
        CASE WHEN student_stats.absence_denominator = 0 THEN -1
             ELSE student_stats.absent_count::numeric / student_stats.absence_denominator END DESC,
        student_stats.student_name
    ),
    '[]'::jsonb
  )
  INTO _students
  FROM (
    SELECT
      enrollment.user_id AS student_id,
      COALESCE(profile.name,'') AS student_name,
      profile.public_id,
      count(record.id) FILTER (WHERE record.status = 'present')::integer AS present_count,
      count(record.id) FILTER (WHERE record.status = 'late')::integer AS late_count,
      count(record.id) FILTER (WHERE record.status = 'absent')::integer AS absent_count,
      count(record.id) FILTER (WHERE record.status = 'excused')::integer AS excused_count,
      count(record.id) FILTER (WHERE record.status IN ('present','late','absent'))::integer AS absence_denominator
    FROM public.enrollments AS enrollment
    LEFT JOIN public.profiles AS profile ON profile.id = enrollment.user_id
    LEFT JOIN public.attendance_sessions AS session
      ON session.course_id = enrollment.course_id
     AND session.starts_at >= enrollment.enrolled_at
     AND (_from IS NULL OR session.starts_at >= _from)
     AND (_to IS NULL OR session.starts_at <= _to)
    LEFT JOIN public.attendance_records AS record
      ON record.session_id = session.id
     AND record.student_id = enrollment.user_id
    WHERE enrollment.course_id = _course_id
    GROUP BY enrollment.user_id,profile.name,profile.public_id
  ) AS student_stats;

  RETURN jsonb_build_object(
    'course_id',_course_id,
    'sessions',COALESCE(_sessions,0),
    'enrolled_students',COALESCE(_enrolled,0),
    'expected_attendance_slots',COALESCE(_expected_slots,0),
    'records',COALESCE(_records,0),
    'unmarked',GREATEST(COALESCE(_expected_slots,0)-COALESCE(_records,0),0),
    'present',COALESCE(_present,0),
    'late',COALESCE(_late,0),
    'absent',COALESCE(_absent,0),
    'excused',COALESCE(_excused,0),
    'absence_denominator',COALESCE(_tracked,0),
    'absence_rate_percent',CASE
      WHEN COALESCE(_tracked,0) = 0 THEN NULL
      ELSE round(COALESCE(_absent,0)::numeric * 100 / _tracked,2)
    END,
    'absence_threshold_percent',_threshold,
    'students',COALESCE(_students,'[]'::jsonb)
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.get_attendance_report(uuid,timestamptz,timestamptz) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_attendance_report(uuid,timestamptz,timestamptz)
  TO authenticated;

NOTIFY pgrst, 'reload schema';



-- ============================================================================
-- Source migration: 20261122150000_automatic_course_certificates.sql
-- Final lesson designation and automatic certificate issuance
-- ============================================================================

-- Final lesson designation and automatic, idempotent certificate issuance.
-- Reuses the existing certificate table and verification API.

ALTER TABLE public.lessons
  ADD COLUMN IF NOT EXISTS is_final boolean NOT NULL DEFAULT false;

CREATE UNIQUE INDEX IF NOT EXISTS lessons_one_final_per_course_idx
  ON public.lessons(course_id)
  WHERE is_final = true;


CREATE OR REPLACE FUNCTION public.audit_course_final_lesson_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  _event_type text;
  _course_id uuid;
  _lesson_id uuid;
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF NEW.is_final IS NOT TRUE THEN
      RETURN NEW;
    END IF;
    _event_type := 'course_final_lesson_set';
    _course_id := NEW.course_id;
    _lesson_id := NEW.id;
  ELSE
    IF NEW.is_final IS NOT DISTINCT FROM OLD.is_final THEN
      RETURN NEW;
    END IF;
    _course_id := NEW.course_id;
    _lesson_id := NEW.id;
    _event_type := CASE
      WHEN NEW.is_final THEN 'course_final_lesson_set'
      ELSE 'course_final_lesson_cleared'
    END;
  END IF;

  PERFORM public.write_platform_audit_event(
    _event_type,
    'lessons',
    _lesson_id,
    _course_id,
    jsonb_build_object('is_final',NEW.is_final)
  );
  RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION public.audit_course_final_lesson_change()
  FROM PUBLIC,anon,authenticated;

DROP TRIGGER IF EXISTS audit_course_final_lesson_change ON public.lessons;
CREATE TRIGGER audit_course_final_lesson_change
AFTER INSERT OR UPDATE OF is_final
ON public.lessons
FOR EACH ROW
EXECUTE FUNCTION public.audit_course_final_lesson_change();

CREATE OR REPLACE FUNCTION public.issue_course_certificate_internal(
  _course_id uuid,
  _student_id uuid,
  _issued_by uuid,
  _automatic boolean DEFAULT true
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  _total integer;
  _completed integer;
  _existing public.course_certificates%ROWTYPE;
  _certificate_id uuid;
  _number text;
  _token text;
  _issuer uuid := COALESCE(_issued_by,_student_id);
BEGIN
  IF _course_id IS NULL OR _student_id IS NULL THEN
    RAISE EXCEPTION 'STUDENT_REQUIRED';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.enrollments AS enrollment
    WHERE enrollment.course_id = _course_id
      AND enrollment.user_id = _student_id
  ) THEN
    RAISE EXCEPTION 'STUDENT_NOT_ENROLLED';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.lessons AS lesson
    WHERE lesson.course_id = _course_id
      AND lesson.is_final = true
  ) THEN
    RAISE EXCEPTION 'COURSE_FINAL_LESSON_NOT_SET';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM auth.users AS actor
    WHERE actor.id = _issuer
  ) THEN
    RAISE EXCEPTION 'CERTIFICATE_ISSUER_NOT_FOUND';
  END IF;

  -- Serialize concurrent completion events for the same student/course.
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(_course_id::text || ':' || _student_id::text,0)
  );

  SELECT *
  INTO _existing
  FROM public.course_certificates AS certificate
  WHERE certificate.course_id = _course_id
    AND certificate.student_id = _student_id;

  IF FOUND AND _existing.revoked_at IS NULL THEN
    RETURN jsonb_build_object(
      'id',_existing.id,
      'certificate_number',_existing.certificate_number,
      'verification_token',_existing.verification_token,
      'existing',true
    );
  ELSIF FOUND THEN
    RAISE EXCEPTION 'CERTIFICATE_REVOKED';
  END IF;

  -- Keep the existing course-completion contract:
  -- every required video/PDF is completed, and every exam has a passing result
  -- with all essay questions graded.
  SELECT count(*),
         count(*) FILTER (
           WHERE
             (NOT EXISTS (
               SELECT 1 FROM public.lesson_videos AS video
               WHERE video.lesson_id = lesson.id
             ) OR COALESCE(progress.video_watched,false))
             AND
             (NOT EXISTS (
               SELECT 1 FROM public.lesson_files AS file
               WHERE file.lesson_id = lesson.id
             ) OR COALESCE(progress.pdf_opened,false))
             AND
             NOT EXISTS (
               SELECT 1
               FROM public.exams AS exam
               WHERE exam.lesson_id = lesson.id
                 AND NOT EXISTS (
                   SELECT 1
                   FROM public.exam_results AS result
                   WHERE result.user_id = _student_id
                     AND result.exam_id = exam.id
                     AND result.passed = true
                     AND (NOT result.has_essay OR result.essay_graded)
                 )
             )
         )
  INTO _total,_completed
  FROM public.lessons AS lesson
  LEFT JOIN public.lesson_progress AS progress
    ON progress.lesson_id = lesson.id
   AND progress.user_id = _student_id
  WHERE lesson.course_id = _course_id;

  IF _total = 0 OR _completed <> _total THEN
    RAISE EXCEPTION 'COURSE_NOT_COMPLETED';
  END IF;

  _number := 'ED-' || upper(substr(replace(gen_random_uuid()::text,'-',''),1,12));
  _token := encode(
    extensions.digest(
      convert_to(gen_random_uuid()::text || gen_random_uuid()::text,'UTF8'),
      'sha256'
    ),
    'hex'
  );

  INSERT INTO public.course_certificates(
    course_id,student_id,certificate_number,verification_token,issued_by
  )
  VALUES (_course_id,_student_id,_number,_token,_issuer)
  RETURNING id INTO _certificate_id;

  PERFORM public.write_platform_audit_event(
    'certificate_issued',
    'course_certificates',
    _certificate_id,
    _course_id,
    jsonb_build_object(
      'student_id',_student_id,
      'certificate_number',_number,
      'automatic',COALESCE(_automatic,true)
    )
  );

  RETURN jsonb_build_object(
    'id',_certificate_id,
    'certificate_number',_number,
    'verification_token',_token,
    'existing',false
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.issue_course_certificate_internal(uuid,uuid,uuid,boolean) FROM PUBLIC,anon,authenticated;

CREATE OR REPLACE FUNCTION public.try_auto_issue_course_certificate(
  _course_id uuid,
  _student_id uuid
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  _message text;
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.lessons AS lesson
    WHERE lesson.course_id = _course_id
      AND lesson.is_final = true
  ) THEN
    RETURN false;
  END IF;

  PERFORM public.issue_course_certificate_internal(
    _course_id,
    _student_id,
    COALESCE(auth.uid(),_student_id)
  );
  RETURN true;
EXCEPTION
  WHEN SQLSTATE 'P0001' THEN
    GET STACKED DIAGNOSTICS _message = MESSAGE_TEXT;
    IF _message IN (
      'COURSE_NOT_COMPLETED',
      'COURSE_FINAL_LESSON_NOT_SET',
      'CERTIFICATE_REVOKED',
      'STUDENT_NOT_ENROLLED'
    ) THEN
      RETURN false;
    END IF;
    RAISE;
END;
$function$;

REVOKE ALL ON FUNCTION public.try_auto_issue_course_certificate(uuid,uuid)
  FROM PUBLIC,anon,authenticated;

CREATE OR REPLACE FUNCTION public.issue_course_certificate(
  _course_id uuid,
  _student_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'AUTH_REQUIRED';
  END IF;
  IF _student_id IS NULL THEN
    RAISE EXCEPTION 'STUDENT_REQUIRED';
  END IF;
  IF _student_id <> auth.uid()
     AND NOT public.has_course_capability(_course_id,'certificates') THEN
    RAISE EXCEPTION 'NOT_ALLOWED';
  END IF;
  IF public.has_role(auth.uid(),'admin'::public.app_role)
     AND NOT public.admin_mfa_verified() THEN
    RAISE EXCEPTION 'ADMIN_MFA_REQUIRED';
  END IF;

  RETURN public.issue_course_certificate_internal(_course_id,_student_id,auth.uid(),false);
END;
$function$;

REVOKE ALL ON FUNCTION public.issue_course_certificate(uuid,uuid)
  FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.issue_course_certificate(uuid,uuid)
  TO authenticated;

CREATE OR REPLACE FUNCTION public.set_course_final_lesson(
  _course_id uuid,
  _lesson_id uuid
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  _student_id uuid;
BEGIN
  IF auth.uid() IS NULL
     OR NOT public.has_course_capability(_course_id,'certificates') THEN
    RAISE EXCEPTION 'NOT_ALLOWED';
  END IF;
  IF public.has_role(auth.uid(),'admin'::public.app_role)
     AND NOT public.admin_mfa_verified() THEN
    RAISE EXCEPTION 'ADMIN_MFA_REQUIRED';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.courses AS course WHERE course.id = _course_id
  ) THEN
    RAISE EXCEPTION 'COURSE_NOT_FOUND';
  END IF;
  IF _lesson_id IS NOT NULL AND NOT EXISTS (
    SELECT 1
    FROM public.lessons AS lesson
    WHERE lesson.id = _lesson_id
      AND lesson.course_id = _course_id
  ) THEN
    RAISE EXCEPTION 'LESSON_NOT_IN_COURSE';
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended('edall-final-lesson:' || _course_id::text,0)
  );

  UPDATE public.lessons
  SET is_final = false
  WHERE course_id = _course_id
    AND is_final = true
    AND (_lesson_id IS NULL OR id <> _lesson_id);

  IF _lesson_id IS NOT NULL THEN
    UPDATE public.lessons
    SET is_final = true
    WHERE id = _lesson_id
      AND course_id = _course_id;
  END IF;

  -- If the final lesson is designated after students already completed the
  -- course, evaluate those students immediately rather than waiting for a new event.
  FOR _student_id IN
    SELECT enrollment.user_id
    FROM public.enrollments AS enrollment
    WHERE enrollment.course_id = _course_id
  LOOP
    PERFORM public.try_auto_issue_course_certificate(_course_id,_student_id);
  END LOOP;

  RETURN true;
END;
$function$;

REVOKE ALL ON FUNCTION public.set_course_final_lesson(uuid,uuid)
  FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.set_course_final_lesson(uuid,uuid)
  TO authenticated;

CREATE OR REPLACE FUNCTION public.auto_issue_course_certificate_from_lesson_progress()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  _course_id uuid;
BEGIN
  SELECT lesson.course_id
  INTO _course_id
  FROM public.lessons AS lesson
  WHERE lesson.id = NEW.lesson_id;

  IF _course_id IS NOT NULL THEN
    PERFORM public.try_auto_issue_course_certificate(_course_id,NEW.user_id);
  END IF;
  RETURN NEW;
END;
$function$;

CREATE OR REPLACE FUNCTION public.auto_issue_course_certificate_from_exam_result()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  _course_id uuid;
  _lesson_id uuid;
BEGIN
  SELECT lesson.course_id,lesson.id
  INTO _course_id,_lesson_id
  FROM public.exams AS exam
  JOIN public.lessons AS lesson ON lesson.id = exam.lesson_id
  WHERE exam.id = NEW.exam_id;

  IF _course_id IS NOT NULL THEN
    PERFORM public.try_auto_issue_course_certificate(_course_id,NEW.user_id);
  END IF;
  RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION public.auto_issue_course_certificate_from_lesson_progress()
  FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.auto_issue_course_certificate_from_exam_result()
  FROM PUBLIC,anon,authenticated;

DROP TRIGGER IF EXISTS auto_issue_course_certificate_lesson_progress ON public.lesson_progress;
CREATE TRIGGER auto_issue_course_certificate_lesson_progress
AFTER INSERT OR UPDATE OF video_watched,pdf_opened,exam_completed
ON public.lesson_progress
FOR EACH ROW
EXECUTE FUNCTION public.auto_issue_course_certificate_from_lesson_progress();

DROP TRIGGER IF EXISTS auto_issue_course_certificate_exam_results ON public.exam_results;
CREATE TRIGGER auto_issue_course_certificate_exam_results
AFTER INSERT OR UPDATE OF passed,has_essay,essay_graded
ON public.exam_results
FOR EACH ROW
EXECUTE FUNCTION public.auto_issue_course_certificate_from_exam_result();

NOTIFY pgrst, 'reload schema';



-- ============================================================================
-- Source migration: 20261122160000_student_history_wallet_ledger.sql
-- Student history, attempt question snapshots and admin wallet ledger
-- ============================================================================

-- Student learning history and administrator-only wallet ledger.
-- All user-owned learning history is scoped to auth.uid(); no answer keys are returned.

-- Preserve the number of questions at the start of each attempt. Older attempts
-- remain readable and use their current exam question count as a fallback.
ALTER TABLE public.exam_attempts
  ADD COLUMN IF NOT EXISTS question_count integer
  CHECK (question_count IS NULL OR question_count >= 0);

CREATE OR REPLACE FUNCTION public.snapshot_exam_attempt_question_count()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
BEGIN
  -- Never trust a client-supplied question count. Capture the actual number of
  -- questions for a new attempt, or when its exam is changed.
  IF TG_OP = 'INSERT'
     OR NEW.exam_id IS DISTINCT FROM OLD.exam_id
     OR NEW.question_count IS DISTINCT FROM OLD.question_count THEN
    SELECT count(*)::integer
    INTO NEW.question_count
    FROM public.exam_questions AS question
    WHERE question.exam_id = NEW.exam_id;
  END IF;
  RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION public.snapshot_exam_attempt_question_count()
  FROM PUBLIC,anon,authenticated;

DROP TRIGGER IF EXISTS snapshot_exam_attempt_question_count ON public.exam_attempts;
CREATE TRIGGER snapshot_exam_attempt_question_count
BEFORE INSERT OR UPDATE OF exam_id,question_count
ON public.exam_attempts
FOR EACH ROW
EXECUTE FUNCTION public.snapshot_exam_attempt_question_count();

CREATE OR REPLACE FUNCTION public.get_my_learning_history()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  _student_id uuid := auth.uid();
  _courses jsonb;
BEGIN
  IF _student_id IS NULL THEN
    RAISE EXCEPTION 'AUTH_REQUIRED';
  END IF;

  SELECT COALESCE(
    jsonb_agg(
      jsonb_build_object(
        'course_id',course.id,
        'course_title',course.title,
        'enrolled_at',enrollment.enrolled_at,
        'exams',COALESCE((
          SELECT jsonb_agg(
            jsonb_build_object(
              'exam_id',exam.id,
              'title',COALESCE(NULLIF(exam.title,''),lesson.title),
              'lesson_id',lesson.id,
              'lesson_title',lesson.title,
              'question_count',(
                SELECT count(*)::integer
                FROM public.exam_questions AS question
                WHERE question.exam_id = exam.id
              ),
              'attempts',COALESCE((
                SELECT jsonb_agg(
                  jsonb_build_object(
                    'attempt_id',attempt_row.attempt_id,
                    'started_at',attempt_row.started_at,
                    'question_count',attempt_row.question_count,
                    'submitted_at',attempt_row.completed_at,
                    'score',attempt_row.score,
                    'passed',attempt_row.passed,
                    'has_essay',attempt_row.has_essay,
                    'essay_graded',attempt_row.essay_graded,
                    'essay_pending',COALESCE(attempt_row.has_essay,false)
                      AND NOT COALESCE(attempt_row.essay_graded,false),
                    'status',CASE
                      WHEN attempt_row.completed_at IS NULL THEN 'in_progress'
                      WHEN COALESCE(attempt_row.has_essay,false)
                           AND NOT COALESCE(attempt_row.essay_graded,false) THEN 'essay_pending'
                      WHEN COALESCE(attempt_row.passed,false) THEN 'passed'
                      ELSE 'completed'
                    END
                  )
                  ORDER BY attempt_row.started_at DESC NULLS LAST,
                           attempt_row.completed_at DESC NULLS LAST
                )
                FROM (
                  SELECT
                    attempt.id AS attempt_id,
                    attempt.started_at,
                    COALESCE(attempt.submitted_at,result.submitted_at) AS completed_at,
                    result.score,
                    result.passed,
                    result.has_essay,
                    result.essay_graded,
                    COALESCE(attempt.question_count,(SELECT count(*)::integer FROM public.exam_questions AS question WHERE question.exam_id=exam.id)) AS question_count
                  FROM public.exam_attempts AS attempt
                  LEFT JOIN public.exam_results AS result
                    ON result.id = attempt.result_id
                  WHERE attempt.exam_id = exam.id
                    AND attempt.user_id = _student_id

                  UNION ALL

                  SELECT
                    NULL::uuid AS attempt_id,
                    NULL::timestamptz AS started_at,
                    result.submitted_at AS completed_at,
                    result.score,
                    result.passed,
                    result.has_essay,
                    result.essay_graded,
                    (SELECT count(*)::integer FROM public.exam_questions AS question WHERE question.exam_id=exam.id) AS question_count
                  FROM public.exam_results AS result
                  WHERE result.exam_id = exam.id
                    AND result.user_id = _student_id
                    AND NOT EXISTS (
                      SELECT 1
                      FROM public.exam_attempts AS attempt
                      WHERE attempt.result_id = result.id
                    )
                ) AS attempt_row
              ),'[]'::jsonb)
            )
            ORDER BY lesson.sort_order,COALESCE(exam.title,lesson.title)
          )
          FROM public.exams AS exam
          JOIN public.lessons AS lesson ON lesson.id = exam.lesson_id
          WHERE lesson.course_id = course.id
        ),'[]'::jsonb),
        'assignments',COALESCE((
          SELECT jsonb_agg(
            jsonb_build_object(
              'assignment_id',assignment.id,
              'title',assignment.title,
              'description',assignment.description,
              'lesson_id',assignment.lesson_id,
              'lesson_title',lesson.title,
              'due_at',assignment.due_at,
              'max_score',assignment.max_score,
              'is_published',assignment.is_published,
              'submission_id',submission.id,
              'submitted_at',submission.submitted_at,
              'is_late',submission.is_late,
              'score',submission.score,
              'feedback',submission.feedback,
              'graded_at',submission.graded_at,
              'status',CASE
                WHEN submission.id IS NULL THEN 'not_submitted'
                WHEN submission.graded_at IS NULL THEN 'submitted_pending_grade'
                ELSE 'graded'
              END
            )
            ORDER BY assignment.due_at NULLS LAST,assignment.created_at DESC
          )
          FROM public.assignments AS assignment
          LEFT JOIN public.lessons AS lesson ON lesson.id = assignment.lesson_id
          LEFT JOIN public.assignment_submissions AS submission
            ON submission.assignment_id = assignment.id
           AND submission.student_id = _student_id
          WHERE assignment.course_id = course.id
            AND assignment.is_published = true
        ),'[]'::jsonb),
        'certificates',COALESCE((
          SELECT jsonb_agg(
            jsonb_build_object(
              'id',certificate.id,
              'certificate_number',certificate.certificate_number,
              'verification_token',certificate.verification_token,
              'issued_at',certificate.issued_at,
              'revoked_at',certificate.revoked_at,
              'is_valid',certificate.revoked_at IS NULL
            )
            ORDER BY certificate.issued_at DESC
          )
          FROM public.course_certificates AS certificate
          WHERE certificate.course_id = course.id
            AND certificate.student_id = _student_id
        ),'[]'::jsonb)
      )
      ORDER BY course.title
    ),
    '[]'::jsonb
  )
  INTO _courses
  FROM public.enrollments AS enrollment
  JOIN public.courses AS course ON course.id = enrollment.course_id
  WHERE enrollment.user_id = _student_id;

  RETURN jsonb_build_object(
    'student_id',_student_id,
    'courses',COALESCE(_courses,'[]'::jsonb)
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.get_my_learning_history() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_my_learning_history() TO authenticated;

COMMENT ON FUNCTION public.get_my_learning_history()
  IS 'Returns only the authenticated student enrollment-scoped exam/assignment/certificate history. Never returns exam answers or answer keys.';

CREATE OR REPLACE FUNCTION public.wallet_user_ledger(
  _user_id uuid,
  _limit integer DEFAULT 50,
  _offset integer DEFAULT 0
)
RETURNS TABLE (
  id uuid,
  amount numeric,
  type text,
  note text,
  created_at timestamptz
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  _admin_id uuid := auth.uid();
BEGIN
  IF _admin_id IS NULL
     OR _user_id IS NULL
     OR NOT public.has_role(_admin_id,'admin'::public.app_role)
     OR NOT public.admin_mfa_verified() THEN
    RAISE EXCEPTION 'ADMIN_MFA_REQUIRED';
  END IF;

  RETURN QUERY
  SELECT transaction.id,
         transaction.amount,
         transaction.type,
         transaction.note,
         transaction.created_at
  FROM public.wallet_transactions AS transaction
  WHERE transaction.user_id = _user_id
  ORDER BY transaction.created_at DESC,transaction.id DESC
  LIMIT LEAST(GREATEST(COALESCE(_limit,50),1),100)
  OFFSET GREATEST(COALESCE(_offset,0),0);
END;
$function$;

REVOKE ALL ON FUNCTION public.wallet_user_ledger(uuid,integer,integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.wallet_user_ledger(uuid,integer,integer) TO authenticated;

COMMENT ON FUNCTION public.wallet_user_ledger(uuid,integer,integer)
  IS 'Read-only, paginated wallet transactions for a selected user. Requires administrator role and AAL2.';

NOTIFY pgrst, 'reload schema';



-- ============================================================================
-- Source migration: 20261122170000_teacher_wide_learning_analytics.sql
-- Course-scoped teacher analytics
-- ============================================================================

-- Aggregate Learning Space analytics across only the courses the caller can analyze.
-- Administrators use the existing global platform analytics RPC.

CREATE OR REPLACE FUNCTION public.get_teacher_analytics()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  _actor uuid := auth.uid();
  _is_admin boolean;
  _course record;
  _course_data jsonb;
  _course_rows jsonb := '[]'::jsonb;
  _totals jsonb := jsonb_build_object(
    'courses',0,
    'enrolled',0,
    'assignments',0,
    'submissions',0,
    'graded_submissions',0,
    'attendance_sessions',0,
    'attendance_records',0,
    'present',0,
    'late',0,
    'absent',0,
    'excused',0,
    'valid_certificates',0,
    'exams',0,
    'exam_results',0
  );
  _enrolled integer;
  _assignments integer;
  _submissions integer;
  _graded integer;
  _sessions integer;
  _records integer;
  _present integer;
  _late integer;
  _absent integer;
  _excused integer;
  _certificates integer;
  _exams integer;
  _exam_results integer;
BEGIN
  IF _actor IS NULL THEN
    RAISE EXCEPTION 'AUTH_REQUIRED';
  END IF;

  _is_admin := public.has_role(_actor,'admin'::public.app_role);
  IF _is_admin AND NOT public.admin_mfa_verified() THEN
    RAISE EXCEPTION 'ADMIN_MFA_REQUIRED';
  END IF;

  -- Global administrators must use get_platform_analytics() from the admin UI.
  -- Do not let this teacher-scoped RPC bypass get_course_analytics() capabilities.
  IF _is_admin THEN
    RAISE EXCEPTION 'ADMIN_USE_PLATFORM_ANALYTICS';
  END IF;

  FOR _course IN
    SELECT course.id,course.title
    FROM public.courses AS course
    WHERE public.has_course_capability(course.id,'analytics')
    ORDER BY course.title,course.id
  LOOP
    _course_data := public.get_course_analytics(_course.id);

    SELECT count(*)::integer INTO _exams
    FROM public.exams AS exam
    JOIN public.lessons AS lesson ON lesson.id = exam.lesson_id
    WHERE lesson.course_id = _course.id;

    SELECT count(*)::integer INTO _exam_results
    FROM public.exam_results AS result
    JOIN public.exams AS exam ON exam.id = result.exam_id
    JOIN public.lessons AS lesson ON lesson.id = exam.lesson_id
    WHERE lesson.course_id = _course.id;

    SELECT
      count(*) FILTER (WHERE record.status = 'present')::integer,
      count(*) FILTER (WHERE record.status = 'late')::integer,
      count(*) FILTER (WHERE record.status = 'absent')::integer,
      count(*) FILTER (WHERE record.status = 'excused')::integer
    INTO _present,_late,_absent,_excused
    FROM public.attendance_records AS record
    JOIN public.attendance_sessions AS session ON session.id = record.session_id
    WHERE session.course_id = _course.id;

    _enrolled := COALESCE((_course_data->>'enrolled')::integer,0);
    _assignments := COALESCE((_course_data->>'assignments')::integer,0);
    _submissions := COALESCE((_course_data->>'submissions')::integer,0);
    _graded := COALESCE((_course_data->>'graded_submissions')::integer,0);
    _sessions := COALESCE((_course_data->>'attendance_sessions')::integer,0);
    _records := COALESCE(_present,0)+COALESCE(_late,0)+COALESCE(_absent,0)+COALESCE(_excused,0);
    _certificates := COALESCE((_course_data->>'valid_certificates')::integer,0);

    _course_data := _course_data || jsonb_build_object(
      'course_title',_course.title,
      'exams',COALESCE(_exams,0),
      'exam_results',COALESCE(_exam_results,0),
      'attendance_records',_records,
      'present',COALESCE(_present,0),
      'late',COALESCE(_late,0),
      'absent',COALESCE(_absent,0),
      'excused',COALESCE(_excused,0)
    );

    _course_rows := _course_rows || jsonb_build_array(_course_data);
    _totals := jsonb_build_object(
      'courses',COALESCE((_totals->>'courses')::integer,0)+1,
      'enrolled',COALESCE((_totals->>'enrolled')::integer,0)+_enrolled,
      'assignments',COALESCE((_totals->>'assignments')::integer,0)+_assignments,
      'submissions',COALESCE((_totals->>'submissions')::integer,0)+_submissions,
      'graded_submissions',COALESCE((_totals->>'graded_submissions')::integer,0)+_graded,
      'attendance_sessions',COALESCE((_totals->>'attendance_sessions')::integer,0)+_sessions,
      'attendance_records',COALESCE((_totals->>'attendance_records')::integer,0)+_records,
      'present',COALESCE((_totals->>'present')::integer,0)+COALESCE(_present,0),
      'late',COALESCE((_totals->>'late')::integer,0)+COALESCE(_late,0),
      'absent',COALESCE((_totals->>'absent')::integer,0)+COALESCE(_absent,0),
      'excused',COALESCE((_totals->>'excused')::integer,0)+COALESCE(_excused,0),
      'valid_certificates',COALESCE((_totals->>'valid_certificates')::integer,0)+_certificates,
      'exams',COALESCE((_totals->>'exams')::integer,0)+COALESCE(_exams,0),
      'exam_results',COALESCE((_totals->>'exam_results')::integer,0)+COALESCE(_exam_results,0)
    );
  END LOOP;

  RETURN jsonb_build_object(
    'scope','assigned_courses',
    'totals',_totals,
    'courses',_course_rows
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.get_teacher_analytics() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_teacher_analytics() TO authenticated;

COMMENT ON FUNCTION public.get_teacher_analytics()
  IS 'Aggregates Learning Space metrics over only courses the caller can analyze. Global administrator reports remain on get_platform_analytics and require AAL2.';

NOTIFY pgrst, 'reload schema';



-- ============================================================================
-- Source migration: 20261122180000_correct_platform_statistics_counts.sql
-- Correct Auth and exam-attempt platform statistics
-- ============================================================================

-- Correct platform-wide statistics to count Auth accounts and actual in-progress attempts.
-- Keep the function deployable on clean environments where the manually introduced
-- exam_attempts table does not yet exist; report its tracking availability explicitly.

CREATE OR REPLACE FUNCTION public.get_platform_analytics()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  _users integer;
  _profiles integer;
  _unlinked_profiles integer;
  _students integer;
  _teachers integer;
  _admins integer;
  _courses integer;
  _lessons integer;
  _lesson_videos integer;
  _lesson_files integer;
  _enrollments integer;
  _exams integer;
  _exam_attempts integer := 0;
  _exam_attempts_tracked boolean := false;
  _assignments integer;
  _submissions integer;
  _live_classes integer;
  _certificates integer;
  _payment_orders integer;
BEGIN
  IF auth.uid() IS NULL
     OR NOT public.has_role(auth.uid(),'admin'::public.app_role)
     OR NOT public.admin_mfa_verified() THEN
    RAISE EXCEPTION 'ADMIN_MFA_REQUIRED';
  END IF;

  -- Count actual Auth accounts, including accounts with missing profiles.
  SELECT count(*)::integer INTO _users FROM auth.users;
  SELECT count(*)::integer INTO _profiles FROM public.profiles;
  -- Count missing profiles directly; subtraction can hide orphan profile rows.
  SELECT count(*)::integer
  INTO _unlinked_profiles
  FROM auth.users AS user_account
  WHERE NOT EXISTS (
    SELECT 1
    FROM public.profiles AS profile
    WHERE profile.id = user_account.id
  );

  SELECT count(DISTINCT user_id)::integer INTO _students
  FROM public.user_roles WHERE role='student'::public.app_role;
  SELECT count(DISTINCT user_id)::integer INTO _teachers
  FROM public.user_roles WHERE role='teacher'::public.app_role;
  SELECT count(DISTINCT user_id)::integer INTO _admins
  FROM public.user_roles WHERE role='admin'::public.app_role;

  SELECT count(*)::integer INTO _courses FROM public.courses;
  SELECT count(*)::integer INTO _lessons FROM public.lessons;
  SELECT count(*)::integer INTO _lesson_videos FROM public.lesson_videos;
  SELECT count(*)::integer INTO _lesson_files FROM public.lesson_files;
  SELECT count(*)::integer INTO _enrollments FROM public.enrollments;
  SELECT count(*)::integer INTO _exams FROM public.exams;

  -- exam_attempts was created outside the original migration chain in some
  -- environments. Probe it safely and never substitute submitted results for attempts.
  IF pg_catalog.to_regclass('public.exam_attempts') IS NOT NULL THEN
    EXECUTE 'SELECT count(*)::integer FROM public.exam_attempts'
      INTO _exam_attempts;
    _exam_attempts_tracked := true;
  END IF;

  SELECT count(*)::integer INTO _assignments FROM public.assignments;
  SELECT count(*)::integer INTO _submissions FROM public.assignment_submissions;
  SELECT count(*)::integer INTO _live_classes FROM public.live_classes;
  SELECT count(*)::integer INTO _certificates
  FROM public.course_certificates WHERE revoked_at IS NULL;
  SELECT count(*)::integer INTO _payment_orders FROM public.payment_orders;

  RETURN jsonb_build_object(
    'users',_users,
    'profiles',_profiles,
    'unlinked_profiles',_unlinked_profiles,
    'students',_students,
    'teachers',_teachers,
    'admins',_admins,
    'courses',_courses,
    'lessons',_lessons,
    'lesson_video_links',_lesson_videos,
    'lesson_pdf_links',_lesson_files,
    'enrollments',_enrollments,
    'exams',_exams,
    'exam_attempts',_exam_attempts,
    'exam_attempts_tracked',_exam_attempts_tracked,
    'assignments',_assignments,
    'submissions',_submissions,
    'live_classes',_live_classes,
    'certificates',_certificates,
    'payment_orders',_payment_orders
  );
END;
$function$;

COMMENT ON FUNCTION public.get_platform_analytics()
  IS 'AAL2-protected platform statistics. Counts Auth accounts and distinguishes real exam_attempts tracking from submitted exam_results.';

NOTIFY pgrst, 'reload schema';



-- ============================================================================
-- Source migration: 20261123130000_audit_wallet_and_provider_changes.sql
-- Audit wallet and payment-provider setting mutations without changing values
-- ============================================================================

-- Audit every wallet balance/ledger mutation and payment provider configuration change.
-- This is additive and does not alter balances, transactions, or provider activation.

CREATE OR REPLACE FUNCTION public.audit_wallet_transaction_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  _row jsonb;
  _entity_id uuid;
  _event text;
  _details jsonb;
BEGIN
  _row := CASE WHEN TG_OP = 'DELETE' THEN to_jsonb(OLD) ELSE to_jsonb(NEW) END;
  _entity_id := (_row ->> 'id')::uuid;
  _event := 'wallet_transaction_' || lower(TG_OP);
  _details := jsonb_build_object(
    'user_id', _row ->> 'user_id',
    'amount', _row ->> 'amount',
    'type', _row ->> 'type',
    'created_by', _row ->> 'created_by',
    'operation', lower(TG_OP)
  );

  PERFORM public.write_platform_audit_event(
    _event, 'wallet_transactions', _entity_id, NULL, _details
  );

  IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
  RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION public.audit_wallet_transaction_change()
  FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS audit_wallet_transaction_mutations ON public.wallet_transactions;
CREATE TRIGGER audit_wallet_transaction_mutations
AFTER INSERT OR UPDATE OR DELETE ON public.wallet_transactions
FOR EACH ROW EXECUTE FUNCTION public.audit_wallet_transaction_change();


CREATE OR REPLACE FUNCTION public.audit_wallet_balance_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  _user_id uuid;
  _old_balance numeric;
  _new_balance numeric;
  _event text;
BEGIN
  IF TG_OP = 'UPDATE' AND NEW.balance IS NOT DISTINCT FROM OLD.balance THEN
    RETURN NEW;
  END IF;
  IF TG_OP = 'INSERT' AND COALESCE(NEW.balance,0) = 0 THEN
    RETURN NEW;
  END IF;

  IF TG_OP = 'DELETE' THEN
    _user_id := OLD.user_id;
    _old_balance := OLD.balance;
    _new_balance := NULL;
  ELSE
    _user_id := NEW.user_id;
    _old_balance := CASE WHEN TG_OP = 'INSERT' THEN NULL ELSE OLD.balance END;
    _new_balance := NEW.balance;
  END IF;
  _event := 'wallet_balance_' || lower(TG_OP);

  PERFORM public.write_platform_audit_event(
    _event,
    'wallets',
    _user_id,
    NULL,
    jsonb_build_object(
      'user_id', _user_id,
      'previous_balance', _old_balance,
      'new_balance', _new_balance,
      'operation', lower(TG_OP)
    )
  );

  IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
  RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION public.audit_wallet_balance_change()
  FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS audit_wallet_balance_mutations ON public.wallets;
CREATE TRIGGER audit_wallet_balance_mutations
AFTER INSERT OR UPDATE OR DELETE ON public.wallets
FOR EACH ROW EXECUTE FUNCTION public.audit_wallet_balance_change();


CREATE OR REPLACE FUNCTION public.audit_payment_provider_setting_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  _row jsonb;
  _old jsonb;
  _entity_id uuid;
  _event text;
BEGIN
  _row := CASE WHEN TG_OP = 'DELETE' THEN to_jsonb(OLD) ELSE to_jsonb(NEW) END;
  IF TG_OP = 'UPDATE' THEN
    _old := to_jsonb(OLD);
    IF (_row -> 'provider_code') IS NOT DISTINCT FROM (_old -> 'provider_code')
       AND (_row -> 'enabled') IS NOT DISTINCT FROM (_old -> 'enabled')
       AND (_row -> 'secret_binding_name') IS NOT DISTINCT FROM (_old -> 'secret_binding_name')
       AND (_row -> 'currency') IS NOT DISTINCT FROM (_old -> 'currency')
       AND (_row -> 'display_name') IS NOT DISTINCT FROM (_old -> 'display_name') THEN
      RETURN NEW;
    END IF;
  END IF;

  _entity_id := (_row ->> 'id')::uuid;
  _event := 'payment_provider_setting_' || lower(TG_OP);

  -- Record only the binding NAME. Never log a credential value or provider payload.
  PERFORM public.write_platform_audit_event(
    _event,
    'payment_provider_settings',
    _entity_id,
    NULL,
    jsonb_build_object(
      'provider_code', _row ->> 'provider_code',
      'enabled', _row ->> 'enabled',
      'currency', _row ->> 'currency',
      'secret_binding_name', _row ->> 'secret_binding_name',
      'operation', lower(TG_OP)
    )
  );

  IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
  RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION public.audit_payment_provider_setting_change()
  FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS audit_payment_provider_setting_mutations ON public.payment_provider_settings;
CREATE TRIGGER audit_payment_provider_setting_mutations
AFTER INSERT OR UPDATE OR DELETE ON public.payment_provider_settings
FOR EACH ROW EXECUTE FUNCTION public.audit_payment_provider_setting_change();


-- Final integrity assertions: abort and roll back if any protected state changed.
DO $postflight$
DECLARE
  _orphan_profiles bigint;
  _profiles_without_auth bigint;
BEGIN
  SELECT count(*) INTO _orphan_profiles
  FROM auth.users AS u
  WHERE NOT EXISTS (SELECT 1 FROM public.profiles AS p WHERE p.id = u.id);

  SELECT count(*) INTO _profiles_without_auth
  FROM public.profiles AS p
  WHERE NOT EXISTS (SELECT 1 FROM auth.users AS u WHERE u.id = p.id);

  IF _orphan_profiles <> 0 OR _profiles_without_auth <> 0 THEN
    RAISE EXCEPTION 'Postflight failed: profile/Auth mismatch remains (missing profiles %, profiles without Auth %).', _orphan_profiles, _profiles_without_auth;
  END IF;

  IF EXISTS (
    SELECT 1 FROM auth.users AS u
    WHERE NOT EXISTS (SELECT 1 FROM public.user_roles AS r WHERE r.user_id = u.id)
  ) THEN
    RAISE EXCEPTION 'Postflight failed: at least one Auth user has no role. No role was assigned automatically.';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM edall_wallet_guard AS old_wallet
    LEFT JOIN public.wallets AS current_wallet ON current_wallet.user_id = old_wallet.user_id
    WHERE current_wallet.user_id IS NULL
       OR current_wallet.balance IS DISTINCT FROM old_wallet.balance
  ) THEN
    RAISE EXCEPTION 'Postflight failed: an existing wallet row or balance changed.';
  END IF;

  IF (SELECT count(*) FROM public.user_roles) IS DISTINCT FROM (SELECT role_rows FROM edall_db_guard)
     OR (SELECT md5(COALESCE(string_agg(user_id::text || ':' || role::text, '|' ORDER BY user_id::text, role::text), '')) FROM public.user_roles)
        IS DISTINCT FROM (SELECT role_fingerprint FROM edall_db_guard) THEN
    RAISE EXCEPTION 'Postflight failed: user roles changed.';
  END IF;

  IF (SELECT count(*) FROM public.wallet_transactions) IS DISTINCT FROM (SELECT wallet_transaction_rows FROM edall_db_guard)
     OR (SELECT md5(COALESCE(string_agg(id::text || ':' || user_id::text || ':' || amount::text || ':' || type || ':' || COALESCE(note,'') || ':' || COALESCE(created_by::text,''), '|' ORDER BY id::text), '')) FROM public.wallet_transactions)
        IS DISTINCT FROM (SELECT wallet_transaction_fingerprint FROM edall_db_guard) THEN
    RAISE EXCEPTION 'Postflight failed: wallet transactions changed.';
  END IF;

  IF (SELECT count(*) FROM public.courses) IS DISTINCT FROM (SELECT course_rows FROM edall_db_guard)
     OR (SELECT md5(COALESCE(string_agg(id::text || ':' || title || ':' || COALESCE(description,'') || ':' || COALESCE(image_url,'') || ':' || price::text || ':' || created_by::text, '|' ORDER BY id::text), '')) FROM public.courses)
        IS DISTINCT FROM (SELECT course_fingerprint FROM edall_db_guard) THEN
    RAISE EXCEPTION 'Postflight failed: course data changed.';
  END IF;

  IF (SELECT count(*) FROM public.enrollments) IS DISTINCT FROM (SELECT enrollment_rows FROM edall_db_guard)
     OR (SELECT count(*) FROM public.exam_attempts) IS DISTINCT FROM (SELECT exam_attempt_rows FROM edall_db_guard)
     OR (SELECT count(*) FROM public.exam_results) IS DISTINCT FROM (SELECT exam_result_rows FROM edall_db_guard)
     OR (SELECT count(*) FROM public.course_certificates) IS DISTINCT FROM (SELECT certificate_rows FROM edall_db_guard) THEN
    RAISE EXCEPTION 'Postflight failed: enrollment, exam, or certificate records changed.';
  END IF;

  IF (SELECT count(*) FROM public.payment_provider_settings) IS DISTINCT FROM (SELECT provider_setting_rows FROM edall_db_guard)
     OR (SELECT md5(COALESCE(string_agg(id::text || ':' || provider_code || ':' || enabled::text || ':' || currency || ':' || COALESCE(display_name,'') || ':' || COALESCE(secret_binding_name,''), '|' ORDER BY id::text), '')) FROM public.payment_provider_settings)
        IS DISTINCT FROM (SELECT provider_setting_fingerprint FROM edall_db_guard) THEN
    RAISE EXCEPTION 'Postflight failed: payment-provider settings changed.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_policies AS p
    WHERE p.schemaname='public'
      AND p.tablename='courses'
      AND p.policyname='Anyone can view courses'
      AND p.cmd='SELECT'
      AND 'public'=ANY(p.roles)
      AND COALESCE(p.qual,'')='true'
  ) THEN
    RAISE EXCEPTION 'Postflight failed: public course visibility policy changed.';
  END IF;

  IF to_regclass('public.attendance_alert_settings') IS NULL
     OR to_regclass('public.attendance_alert_events') IS NULL
     OR to_regprocedure('public.admin_list_users(text,integer,integer)') IS NULL
     OR to_regprocedure('public.set_discussion_post_pinned(uuid,boolean)') IS NULL
     OR to_regprocedure('public.get_course_discussion_feed(uuid)') IS NULL
     OR to_regprocedure('public.create_attendance_session(uuid,text,timestamp with time zone,uuid)') IS NULL
     OR to_regprocedure('public.set_course_absence_threshold(uuid,numeric)') IS NULL
     OR to_regprocedure('public.get_attendance_report(uuid,timestamp with time zone,timestamp with time zone)') IS NULL
     OR to_regprocedure('public.set_course_final_lesson(uuid,uuid)') IS NULL
     OR to_regprocedure('public.get_my_learning_history()') IS NULL
     OR to_regprocedure('public.wallet_user_ledger(uuid,integer,integer)') IS NULL
     OR to_regprocedure('public.get_teacher_analytics()') IS NULL
     OR to_regprocedure('public.get_platform_analytics()') IS NULL THEN
    RAISE EXCEPTION 'Postflight failed: one or more expected feature objects/functions are missing.';
  END IF;

  IF NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='attendance_sessions' AND column_name='lesson_id')
     OR NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='discussion_posts' AND column_name='is_pinned')
     OR NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='exam_attempts' AND column_name='question_count')
     OR NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='lessons' AND column_name='is_final') THEN
    RAISE EXCEPTION 'Postflight failed: one or more expected schema columns are missing.';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM auth.users AS u
    JOIN public.user_roles AS r ON r.user_id = u.id
    LEFT JOIN public.wallets AS w ON w.user_id = u.id
    WHERE w.user_id IS NULL
  ) THEN
    RAISE EXCEPTION 'Postflight failed: a user with a role has no wallet.';
  END IF;
END;
$postflight$;

NOTIFY pgrst, 'reload schema';
COMMIT;
