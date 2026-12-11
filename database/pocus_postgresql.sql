-- =====================================================================
--  POCUS — Database sistem deteksi distraksi (PostgreSQL 13+)
--  Jalankan di pgAdmin 4: buat database "pocus", klik kanan > Query Tool,
--  buka file ini, lalu tekan F5 (Execute).
--
--  Prinsip privasi: TIDAK ADA tabel/kolom untuk gambar, video, atau data
--  wajah. Yang disimpan hanya hasil deteksi berupa angka & label.
-- =====================================================================

-- Jalankan ulang dengan aman: hapus skema lama beserta isinya.
DROP SCHEMA IF EXISTS pocus CASCADE;
CREATE SCHEMA pocus;
SET search_path TO pocus;

-- pgcrypto dipakai untuk hash kata sandi (bcrypt) dan token acak.
CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA public;

-- ---------------------------------------------------------------------
-- 1. Paket langganan (Personal / Pro / Tim)
-- ---------------------------------------------------------------------
CREATE TABLE plans (
    plan_code      VARCHAR(20) PRIMARY KEY,
    plan_name      VARCHAR(50)  NOT NULL,
    price_idr      INTEGER      NOT NULL CHECK (price_idr >= 0),
    billing_period VARCHAR(20)  NOT NULL CHECK (billing_period IN ('14_hari','bulanan','per_orang_bulanan')),
    max_devices    SMALLINT     NOT NULL CHECK (max_devices > 0),
    history_days   INTEGER               CHECK (history_days > 0),   -- NULL = tanpa batas
    is_active      BOOLEAN      NOT NULL DEFAULT TRUE
);

-- ---------------------------------------------------------------------
-- 2. Pengguna — login pakai nomor telepon + kata sandi
-- ---------------------------------------------------------------------
CREATE TABLE users (
    user_id        BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    phone_e164     VARCHAR(16)  NOT NULL UNIQUE
                   CHECK (phone_e164 ~ '^\+628[0-9]{7,11}$'),          -- contoh: +6281234567890
    password_hash  TEXT         NOT NULL,                               -- bcrypt, BUKAN teks asli
    full_name      VARCHAR(100),
    is_active      BOOLEAN      NOT NULL DEFAULT TRUE,
    failed_logins  SMALLINT     NOT NULL DEFAULT 0,
    locked_until   TIMESTAMPTZ,
    created_at     TIMESTAMPTZ  NOT NULL DEFAULT now(),
    last_login_at  TIMESTAMPTZ
);

-- ---------------------------------------------------------------------
-- 3. Langganan pengguna
-- ---------------------------------------------------------------------
CREATE TABLE subscriptions (
    subscription_id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    user_id         BIGINT      NOT NULL REFERENCES users(user_id) ON DELETE CASCADE,
    plan_code       VARCHAR(20) NOT NULL REFERENCES plans(plan_code),
    status          VARCHAR(15) NOT NULL DEFAULT 'aktif'
                    CHECK (status IN ('uji_coba','aktif','berakhir','dibatalkan')),
    starts_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
    ends_at         TIMESTAMPTZ,
    CHECK (ends_at IS NULL OR ends_at > starts_at)
);
-- Satu pengguna hanya boleh punya satu langganan yang berjalan.
CREATE UNIQUE INDEX uq_subscription_running
    ON subscriptions(user_id) WHERE status IN ('uji_coba','aktif');

-- ---------------------------------------------------------------------
-- 4. Pengaturan per pengguna (ambang, pengingat, pomodoro)
-- ---------------------------------------------------------------------
CREATE TABLE user_settings (
    user_id              BIGINT   PRIMARY KEY REFERENCES users(user_id) ON DELETE CASCADE,
    away_threshold_sec   SMALLINT NOT NULL DEFAULT 5  CHECK (away_threshold_sec BETWEEN 1 AND 120),
    face_lost_threshold_sec SMALLINT NOT NULL DEFAULT 10 CHECK (face_lost_threshold_sec BETWEEN 1 AND 600),
    reminder_enabled     BOOLEAN  NOT NULL DEFAULT TRUE,
    pomodoro_focus_min   SMALLINT NOT NULL DEFAULT 25 CHECK (pomodoro_focus_min BETWEEN 5 AND 180),
    pomodoro_break_min   SMALLINT NOT NULL DEFAULT 5  CHECK (pomodoro_break_min BETWEEN 1 AND 60),
    analysis_fps         SMALLINT NOT NULL DEFAULT 15 CHECK (analysis_fps BETWEEN 1 AND 60),
    updated_at           TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ---------------------------------------------------------------------
-- 5. Perangkat milik pengguna (laptop, PC)
-- ---------------------------------------------------------------------
CREATE TABLE devices (
    device_id    BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    user_id      BIGINT       NOT NULL REFERENCES users(user_id) ON DELETE CASCADE,
    device_name  VARCHAR(60)  NOT NULL,
    platform     VARCHAR(20)  NOT NULL CHECK (platform IN ('windows','macos','linux','android','ios','web')),
    created_at   TIMESTAMPTZ  NOT NULL DEFAULT now(),
    last_seen_at TIMESTAMPTZ,
    UNIQUE (user_id, device_name)
);

-- ---------------------------------------------------------------------
-- 6. Sesi login (token disimpan dalam bentuk hash)
-- ---------------------------------------------------------------------
CREATE TABLE auth_sessions (
    auth_session_id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    user_id         BIGINT      NOT NULL REFERENCES users(user_id) ON DELETE CASCADE,
    device_id       BIGINT               REFERENCES devices(device_id) ON DELETE SET NULL,
    token_sha256    CHAR(64)    NOT NULL UNIQUE,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    expires_at      TIMESTAMPTZ NOT NULL,
    revoked_at      TIMESTAMPTZ,
    CHECK (expires_at > created_at)
);

-- ---------------------------------------------------------------------
-- 7. Versi model AI deteksi wajah & mata (mis. dataset_arahmata(N).pt)
-- ---------------------------------------------------------------------
CREATE TABLE model_versions (
    model_id     SMALLINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    model_kind   VARCHAR(10)  NOT NULL CHECK (model_kind IN ('wajah','mata')),
    file_name    VARCHAR(120) NOT NULL,
    notes        TEXT,
    released_at  TIMESTAMPTZ  NOT NULL DEFAULT now(),
    is_current   BOOLEAN      NOT NULL DEFAULT FALSE,
    UNIQUE (model_kind, file_name)
);
CREATE UNIQUE INDEX uq_model_current ON model_versions(model_kind) WHERE is_current;

-- ---------------------------------------------------------------------
-- 8. Label arah mata (kelas keluaran model mata)
--    Sesuaikan isinya dengan kelas di dataset Anda.
-- ---------------------------------------------------------------------
CREATE TABLE gaze_labels (
    gaze_code     VARCHAR(20) PRIMARY KEY,
    description   VARCHAR(80) NOT NULL,
    is_on_screen  BOOLEAN     NOT NULL      -- TRUE = dianggap fokus ke layar
);

-- ---------------------------------------------------------------------
-- 9. Sesi fokus (satu kali "mulai pemantauan" sampai selesai)
-- ---------------------------------------------------------------------
CREATE TABLE focus_sessions (
    session_id   BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    user_id      BIGINT      NOT NULL REFERENCES users(user_id) ON DELETE CASCADE,
    device_id    BIGINT               REFERENCES devices(device_id) ON DELETE SET NULL,
    mode         VARCHAR(10) NOT NULL DEFAULT 'bebas' CHECK (mode IN ('bebas','pomodoro')),
    title        VARCHAR(80),                                         -- mis. "Belajar Basis Data"
    started_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
    ended_at     TIMESTAMPTZ,
    status       VARCHAR(10) NOT NULL DEFAULT 'berjalan' CHECK (status IN ('berjalan','jeda','selesai')),
    CHECK (ended_at IS NULL OR ended_at >= started_at),
    CHECK ((status = 'selesai') = (ended_at IS NOT NULL))
);

-- ---------------------------------------------------------------------
-- 10. Hasil deteksi per sampel (wajah + arah mata). Tanpa gambar.
-- ---------------------------------------------------------------------
CREATE TABLE detections (
    detection_id   BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    session_id     BIGINT       NOT NULL REFERENCES focus_sessions(session_id) ON DELETE CASCADE,
    captured_at    TIMESTAMPTZ  NOT NULL,
    face_detected  BOOLEAN      NOT NULL,
    face_conf      NUMERIC(4,3) CHECK (face_conf BETWEEN 0 AND 1),
    gaze_code      VARCHAR(20)  REFERENCES gaze_labels(gaze_code),
    gaze_conf      NUMERIC(4,3) CHECK (gaze_conf BETWEEN 0 AND 1),
    model_id       SMALLINT     REFERENCES model_versions(model_id),
    -- Kalau wajah tidak terdeteksi, arah mata tidak boleh diisi.
    CHECK (face_detected OR gaze_code IS NULL)
);
CREATE INDEX ix_detections_session_time ON detections(session_id, captured_at);

-- ---------------------------------------------------------------------
-- 11. Kejadian distraksi (rentang waktu, hasil gabungan dari detections)
-- ---------------------------------------------------------------------
CREATE TABLE distraction_events (
    event_id      BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    session_id    BIGINT      NOT NULL REFERENCES focus_sessions(session_id) ON DELETE CASCADE,
    event_type    VARCHAR(25) NOT NULL CHECK (event_type IN ('mata_keluar_layar','wajah_tidak_terdeteksi')),
    started_at    TIMESTAMPTZ NOT NULL,
    ended_at      TIMESTAMPTZ,
    duration_sec  NUMERIC(10,1) GENERATED ALWAYS AS (EXTRACT(EPOCH FROM (ended_at - started_at))) STORED,
    CHECK (ended_at IS NULL OR ended_at >= started_at)
);
CREATE INDEX ix_events_session ON distraction_events(session_id, started_at);

-- ---------------------------------------------------------------------
-- 12. Pengingat yang dikirim ke pengguna
-- ---------------------------------------------------------------------
CREATE TABLE reminders (
    reminder_id  BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    session_id   BIGINT      NOT NULL REFERENCES focus_sessions(session_id) ON DELETE CASCADE,
    event_id     BIGINT               REFERENCES distraction_events(event_id) ON DELETE SET NULL,
    reminder_type VARCHAR(20) NOT NULL CHECK (reminder_type IN ('distraksi','istirahat_pomodoro','mulai_fokus')),
    sent_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    dismissed_at TIMESTAMPTZ
);

-- ---------------------------------------------------------------------
-- 13. Laporan harian (diisi oleh fungsi refresh_daily_report)
-- ---------------------------------------------------------------------
CREATE TABLE daily_reports (
    user_id             BIGINT  NOT NULL REFERENCES users(user_id) ON DELETE CASCADE,
    report_date         DATE    NOT NULL,
    sessions_count      INTEGER NOT NULL DEFAULT 0,
    total_seconds       INTEGER NOT NULL DEFAULT 0,
    away_seconds        INTEGER NOT NULL DEFAULT 0,
    face_lost_seconds   INTEGER NOT NULL DEFAULT 0,
    focus_pct           NUMERIC(5,2),
    best_hour           SMALLINT CHECK (best_hour BETWEEN 0 AND 23),
    generated_at        TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (user_id, report_date)
);

-- ---------------------------------------------------------------------
-- 14–15. Mode Tim (hanya statistik agregat, tanpa data per wajah)
-- ---------------------------------------------------------------------
CREATE TABLE teams (
    team_id     BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    team_name   VARCHAR(80) NOT NULL,
    owner_id    BIGINT      NOT NULL REFERENCES users(user_id),
    created_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE TABLE team_members (
    team_id   BIGINT      NOT NULL REFERENCES teams(team_id) ON DELETE CASCADE,
    user_id   BIGINT      NOT NULL REFERENCES users(user_id) ON DELETE CASCADE,
    role      VARCHAR(10) NOT NULL DEFAULT 'anggota' CHECK (role IN ('admin','anggota')),
    joined_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (team_id, user_id)
);

-- =====================================================================
--  FUNGSI
-- =====================================================================

-- Ubah 0812-3456-7890 / 62812... / +62 812... menjadi +6281234567890.
CREATE OR REPLACE FUNCTION normalize_phone(raw TEXT) RETURNS TEXT
LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE
        WHEN d LIKE '0%'  THEN '+62' || substr(d, 2)
        WHEN d LIKE '62%' THEN '+'   || d
        ELSE '+' || d END
    FROM (SELECT regexp_replace(raw, '[^0-9]', '', 'g') AS d) s;
$$;

-- Daftar akun baru. Kata sandi di-hash bcrypt di dalam database.
CREATE OR REPLACE FUNCTION register_user(p_phone TEXT, p_password TEXT, p_name TEXT DEFAULT NULL)
RETURNS BIGINT LANGUAGE plpgsql AS $$
DECLARE new_id BIGINT;
BEGIN
    IF length(p_password) < 8 THEN
        RAISE EXCEPTION 'Kata sandi minimal 8 karakter';
    END IF;
    INSERT INTO users(phone_e164, password_hash, full_name)
    VALUES (normalize_phone(p_phone), public.crypt(p_password, public.gen_salt('bf', 10)), p_name)
    RETURNING user_id INTO new_id;
    INSERT INTO user_settings(user_id) VALUES (new_id);
    INSERT INTO subscriptions(user_id, plan_code, status, ends_at)
    VALUES (new_id, 'personal', 'uji_coba', now() + interval '14 days');
    RETURN new_id;
END $$;

-- Cek login. Mengembalikan user_id kalau benar, NULL kalau salah.
-- Akun dikunci 15 menit setelah 5 kali salah.
CREATE OR REPLACE FUNCTION check_login(p_phone TEXT, p_password TEXT)
RETURNS BIGINT LANGUAGE plpgsql AS $$
DECLARE u users%ROWTYPE;
BEGIN
    SELECT * INTO u FROM users WHERE phone_e164 = normalize_phone(p_phone) AND is_active;
    IF NOT FOUND THEN RETURN NULL; END IF;
    IF u.locked_until IS NOT NULL AND u.locked_until > now() THEN RETURN NULL; END IF;
    IF u.password_hash = public.crypt(p_password, u.password_hash) THEN
        UPDATE users SET failed_logins = 0, locked_until = NULL, last_login_at = now() WHERE user_id = u.user_id;
        RETURN u.user_id;
    END IF;
    UPDATE users
       SET failed_logins = failed_logins + 1,
           locked_until  = CASE WHEN failed_logins + 1 >= 5 THEN now() + interval '15 minutes' END
     WHERE user_id = u.user_id;
    RETURN NULL;
END $$;

-- Hitung ulang laporan harian satu pengguna (waktu Asia/Jakarta).
CREATE OR REPLACE FUNCTION refresh_daily_report(p_user BIGINT, p_date DATE)
RETURNS VOID LANGUAGE sql AS $$
    INSERT INTO daily_reports AS r (user_id, report_date, sessions_count, total_seconds,
                                    away_seconds, face_lost_seconds, focus_pct, best_hour, generated_at)
    WITH s AS (
        SELECT * FROM focus_sessions
        WHERE user_id = p_user AND ended_at IS NOT NULL
          AND (started_at AT TIME ZONE 'Asia/Jakarta')::date = p_date
    ), e AS (
        SELECT e.* FROM distraction_events e JOIN s USING (session_id) WHERE e.ended_at IS NOT NULL
    ), t AS (
        SELECT COUNT(*) AS n, COALESCE(SUM(EXTRACT(EPOCH FROM ended_at - started_at)),0)::int AS total FROM s
    ), d AS (
        SELECT COALESCE(SUM(duration_sec) FILTER (WHERE event_type='mata_keluar_layar'),0)::int AS away,
               COALESCE(SUM(duration_sec) FILTER (WHERE event_type='wajah_tidak_terdeteksi'),0)::int AS lost
        FROM e
    ), h AS (
        SELECT EXTRACT(HOUR FROM x.captured_at AT TIME ZONE 'Asia/Jakarta')::smallint AS hr
        FROM detections x JOIN s USING (session_id) JOIN gaze_labels g USING (gaze_code)
        GROUP BY 1 ORDER BY AVG(g.is_on_screen::int) DESC, COUNT(*) DESC LIMIT 1
    )
    SELECT p_user, p_date, t.n, t.total, d.away, d.lost,
           CASE WHEN t.total > 0 THEN ROUND(100.0 * GREATEST(t.total - d.away - d.lost, 0) / t.total, 2) END,
           (SELECT hr FROM h), now()
    FROM t, d
    ON CONFLICT (user_id, report_date) DO UPDATE
       SET sessions_count = EXCLUDED.sessions_count, total_seconds = EXCLUDED.total_seconds,
           away_seconds = EXCLUDED.away_seconds, face_lost_seconds = EXCLUDED.face_lost_seconds,
           focus_pct = EXCLUDED.focus_pct, best_hour = EXCLUDED.best_hour, generated_at = now();
$$;

-- =====================================================================
--  VIEW: ringkasan per sesi (dipakai dashboard)
-- =====================================================================
CREATE OR REPLACE VIEW v_session_summary AS
SELECT s.session_id, s.user_id, s.title, s.mode, s.started_at, s.ended_at,
       EXTRACT(EPOCH FROM COALESCE(s.ended_at, now()) - s.started_at)::int AS total_sec,
       COUNT(e.event_id) FILTER (WHERE e.event_type = 'mata_keluar_layar')      AS away_count,
       COUNT(e.event_id) FILTER (WHERE e.event_type = 'wajah_tidak_terdeteksi') AS face_lost_count,
       COALESCE(SUM(e.duration_sec), 0)                                          AS distracted_sec,
       ROUND(100.0 * GREATEST(EXTRACT(EPOCH FROM COALESCE(s.ended_at, now()) - s.started_at)
                              - COALESCE(SUM(e.duration_sec), 0), 0)
             / NULLIF(EXTRACT(EPOCH FROM COALESCE(s.ended_at, now()) - s.started_at), 0), 1) AS focus_pct
FROM focus_sessions s
LEFT JOIN distraction_events e ON e.session_id = s.session_id
GROUP BY s.session_id;

-- =====================================================================
--  DATA AWAL
-- =====================================================================
INSERT INTO plans VALUES
 ('personal','Personal',     0,'14_hari',          1,    7, TRUE),
 ('pro',     'Pro',      49000,'bulanan',          3, NULL, TRUE),
 ('tim',     'Tim',      39000,'per_orang_bulanan',3, NULL, TRUE);

-- Contoh kelas arah mata — GANTI sesuai kelas di dataset_arahmata Anda.
INSERT INTO gaze_labels VALUES
 ('tengah',   'Menatap layar',          TRUE),
 ('kiri',     'Melirik ke kiri',        FALSE),
 ('kanan',    'Melirik ke kanan',       FALSE),
 ('atas',     'Melihat ke atas',        FALSE),
 ('bawah',    'Melihat ke bawah',       FALSE),
 ('tertutup', 'Mata tertutup',          FALSE);

INSERT INTO model_versions(model_kind, file_name, notes, is_current) VALUES
 ('mata',  'dataset_arahmata(1).pt', 'Contoh — ganti dengan checkpoint terbaru', TRUE),
 ('wajah', 'face_detector_v1',        'Contoh — detektor wajah',                  TRUE);
