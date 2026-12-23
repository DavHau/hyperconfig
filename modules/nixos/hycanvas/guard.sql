-- Storage limits the server does not have itself, as triggers in its own
-- database (./default.nix applies this after its migrations, at every start).
-- A refused row fails that one request. Upstream counts only finished uploads.

-- The database as a whole: at the limit nothing new is stored, while reading,
-- signing in and deleting go on. Far below the dataset's quota, which would
-- stop PostgreSQL itself.
CREATE OR REPLACE FUNCTION guard_database() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF pg_database_size(current_database()) > @databaseLimit@ THEN
    RAISE EXCEPTION 'guard: database is full';
  END IF;
  RETURN NULL;
END $$;

-- Everything else an account writes (comments, AI chats, brand kits, names):
-- @dailyRows@ bytes a day, counted here, and every changed value over 1000 bytes: a
-- rewrite costs space even at the same length.
CREATE SCHEMA IF NOT EXISTS guard;
CREATE TABLE IF NOT EXISTS guard.spent (
  owner uuid, day date, bytes bigint NOT NULL, PRIMARY KEY (owner, day));

-- BEFORE triggers: a row refused after it was written would still take space.
CREATE OR REPLACE FUNCTION guard_rows() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE r jsonb := to_jsonb(NEW); o jsonb := to_jsonb(OLD); who uuid; total bigint; n int := octet_length(to_jsonb(NEW)::text);
BEGIN
  IF TG_OP = 'UPDATE' THEN
    SELECT coalesce(sum(octet_length(c.value)), 0) INTO n FROM jsonb_each_text(r) c
      WHERE c.value IS DISTINCT FROM o->>c.key;
    IF n <= 1000 THEN RETURN NEW; END IF;
    IF pg_database_size(current_database()) > @databaseLimit@ THEN
      RAISE EXCEPTION 'guard: database is full';
    END IF;
  END IF;
  who := coalesce(
    (SELECT w.owner_id FROM designs d JOIN workspaces w ON w.id = d.workspace_id
      WHERE d.id::text = r->>'design_id'),
    (SELECT owner_id FROM workspaces WHERE id::text = r->>'workspace_id'),
    (SELECT w.owner_id FROM ai_sessions a JOIN workspaces w ON w.id = a.workspace_id
      WHERE TG_TABLE_NAME = 'ai_turns' AND a.id::text = r->>'session_id'),
    (SELECT w.owner_id FROM brand_kits k JOIN workspaces w ON w.id = k.workspace_id
      WHERE k.id::text = r->>'brand_kit_id'),
    (r->>'user_id')::uuid, (r->>'owner_id')::uuid,
    CASE WHEN TG_TABLE_NAME = 'users' THEN (r->>'id')::uuid END);
  IF who IS NULL THEN RETURN NEW; END IF;
  INSERT INTO guard.spent AS s VALUES (who, current_date, n)
    ON CONFLICT (owner, day) DO UPDATE SET bytes = s.bytes + excluded.bytes
    RETURNING bytes INTO total;
  IF total > @dailyRows@ THEN
    RAISE EXCEPTION 'guard: this account stored too much today';
  END IF;
  RETURN NEW;
END $$;

DO $$
DECLARE t text;
BEGIN
  FOR t IN SELECT tablename FROM pg_tables WHERE schemaname = 'public'
    AND tablename NOT IN ('sessions', '_oc_migrations', 'ai_configs', 'ai_image_configs') LOOP
    EXECUTE format('CREATE OR REPLACE TRIGGER guard_database BEFORE INSERT ON %I
      FOR EACH STATEMENT EXECUTE FUNCTION guard_database()', t);
    -- the others have limits of their own below
    IF t NOT IN ('users', 'designs', 'design_snapshots', 'design_versions',
        'design_update_logs', 'templates', 'assets', 'direct_uploads') THEN
      EXECUTE format('CREATE OR REPLACE TRIGGER guard_rows BEFORE INSERT ON %I
        FOR EACH ROW EXECUTE FUNCTION guard_rows()', t);
    END IF;
    IF t NOT IN ('design_snapshots', 'design_update_logs', 'direct_uploads') THEN
      EXECUTE format('CREATE OR REPLACE TRIGGER guard_growth BEFORE UPDATE ON %I
        FOR EACH ROW EXECUTE FUNCTION guard_rows()', t);
    END IF;
  END LOOP;
END $$;

-- Bytes of all saved design versions in the workspaces of one's owner.
CREATE OR REPLACE FUNCTION guard_design_bytes(ws uuid) RETURNS numeric LANGUAGE sql STABLE AS $$
  SELECT coalesce(sum(s.size_bytes), 0) FROM workspaces mine
    JOIN workspaces w ON w.owner_id = mine.owner_id
    JOIN designs d ON d.workspace_id = w.id
    JOIN design_snapshots s ON s.design_id = d.id
  WHERE mine.id = ws
$$;

-- A new design comes before its file (up to 32 MB) is written: refused while
-- one might not fit, so bulk creation can't write files no row counts.
CREATE OR REPLACE FUNCTION guard_design() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF guard_design_bytes(NEW.workspace_id) > @designQuota@ - 33554432 THEN
    RAISE EXCEPTION 'guard: design storage of this account is full';
  END IF;
  RETURN NEW;
END $$;
CREATE OR REPLACE TRIGGER guard_design BEFORE INSERT ON designs
  FOR EACH ROW EXECUTE FUNCTION guard_design();

CREATE OR REPLACE FUNCTION guard_snapshot() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF guard_design_bytes((SELECT workspace_id FROM designs WHERE id = NEW.design_id))
      + NEW.size_bytes > @designQuota@ THEN
    RAISE EXCEPTION 'guard: design storage of this account is full';
  END IF;
  RETURN NEW;
END $$;
CREATE OR REPLACE TRIGGER guard_snapshot BEFORE INSERT ON design_snapshots
  FOR EACH ROW EXECUTE FUNCTION guard_snapshot();

CREATE OR REPLACE FUNCTION guard_design_text() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  NEW.title := left(NEW.title, 1000);
  NEW.doc_kind := left(NEW.doc_kind, 100);
  RETURN NEW;
END $$;
CREATE OR REPLACE TRIGGER guard_design_text BEFORE INSERT OR UPDATE OF title, doc_kind ON designs
  FOR EACH ROW EXECUTE FUNCTION guard_design_text();

CREATE OR REPLACE FUNCTION guard_version() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  NEW.label := left(NEW.label, 1000);
  RETURN NEW;
END $$;
CREATE OR REPLACE TRIGGER guard_version BEFORE INSERT ON design_versions
  FOR EACH ROW EXECUTE FUNCTION guard_version();

-- The realtime journal, written by websocket frames no request limit sees.
-- A frame over the limit still reaches the other editors and the design is
-- saved as a version anyway. Later frames build on it, so from then on none
-- is kept (a marker, no error) until a checkpoint, the whole state, arrives;
-- that one gets twice the room, as it is what shrinks the journal.
CREATE TABLE IF NOT EXISTS guard.gap (design_id uuid PRIMARY KEY);
CREATE OR REPLACE FUNCTION guard_journal() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE used numeric;
BEGIN
  IF NOT NEW.is_checkpoint AND EXISTS (SELECT 1 FROM guard.gap g WHERE g.design_id = NEW.design_id) THEN
    RETURN NULL;
  END IF;
  SELECT coalesce(sum(octet_length(l.update) + 100), 0) INTO used FROM designs mine
    JOIN workspaces w0 ON w0.id = mine.workspace_id
    JOIN workspaces w ON w.owner_id = w0.owner_id
    JOIN designs d ON d.workspace_id = w.id
    JOIN design_update_logs l ON l.design_id = d.id
  WHERE mine.id = NEW.design_id;
  IF used + octet_length(NEW.update)
      > @journalQuota@::numeric * (CASE WHEN NEW.is_checkpoint THEN 2 ELSE 1 END) THEN
    IF NEW.is_checkpoint THEN
      RAISE EXCEPTION 'guard: edit journal of this account is full';
    END IF;
    INSERT INTO guard.gap VALUES (NEW.design_id) ON CONFLICT DO NOTHING;
    RETURN NULL;
  END IF;
  IF NEW.is_checkpoint THEN
    DELETE FROM guard.gap g WHERE g.design_id = NEW.design_id;
  END IF;
  RETURN NEW;
END $$;
CREATE OR REPLACE TRIGGER guard_journal BEFORE INSERT ON design_update_logs
  FOR EACH ROW EXECUTE FUNCTION guard_journal();

-- Upload grants not finished yet: per account and in total.
CREATE OR REPLACE FUNCTION guard_upload() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF (SELECT coalesce(sum(declared_bytes), 0) FROM direct_uploads WHERE user_id = NEW.user_id)
      + NEW.declared_bytes > @userQuota@
    OR (SELECT coalesce(sum(declared_bytes), 0) FROM direct_uploads)
      + NEW.declared_bytes > 4 * @userQuota@::numeric THEN
    RAISE EXCEPTION 'guard: too many unfinished uploads';
  END IF;
  NEW.filename := left(NEW.filename, 255);
  RETURN NEW;
END $$;
CREATE OR REPLACE TRIGGER guard_upload BEFORE INSERT ON direct_uploads
  FOR EACH ROW EXECUTE FUNCTION guard_upload();

-- Upstream keeps these two in the database itself: templates (whole designs)
-- and the small preview of an upload.
CREATE OR REPLACE FUNCTION guard_template() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF (SELECT coalesce(sum(pg_column_size(t.*)), 0) FROM workspaces mine
        JOIN workspaces w ON w.owner_id = mine.owner_id
        JOIN templates t ON t.workspace_id = w.id
      WHERE mine.id = NEW.workspace_id) + octet_length(to_jsonb(NEW)::text) > @journalQuota@ THEN
    RAISE EXCEPTION 'guard: template storage of this account is full';
  END IF;
  RETURN NEW;
END $$;
CREATE OR REPLACE TRIGGER guard_template BEFORE INSERT ON templates
  FOR EACH ROW EXECUTE FUNCTION guard_template();

CREATE OR REPLACE FUNCTION guard_asset() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF octet_length(NEW.thumbnail) > 1048576 THEN
    NEW.thumbnail := NULL;
  END IF;
  NEW.filename := left(NEW.filename, 255);
  -- a refused row's file goes with the next sweep
  IF TG_OP = 'INSERT' AND (SELECT coalesce(sum(octet_length(a.thumbnail) + 1000), 0) FROM workspaces mine
        JOIN workspaces w ON w.owner_id = mine.owner_id
        JOIN assets a ON a.workspace_id = w.id
      WHERE mine.id = NEW.workspace_id) + coalesce(octet_length(NEW.thumbnail), 0) > @journalQuota@ THEN
    RAISE EXCEPTION 'guard: too many uploads of this account';
  END IF;
  RETURN NEW;
END $$;
CREATE OR REPLACE TRIGGER guard_asset BEFORE INSERT OR UPDATE OF thumbnail, filename ON assets
  FOR EACH ROW EXECUTE FUNCTION guard_asset();

-- The instance's AI provider (./default.nix `ai`; ./ai-default.py fills it):
-- every workspace has it, and its row always reads so. A guest is admin of
-- their own workspace and could else keep the stored key and point the
-- address at a host of their own. ./front.nix closes the routes as well.
-- The same for the image provider (`ai.image`) in ai_image_configs.
-- No storage limit on these tables: their rows are ours, and a full database or
-- account must not keep the server from starting.
DROP TRIGGER IF EXISTS guard_database ON ai_configs;
DROP TRIGGER IF EXISTS guard_rows ON ai_configs;
DROP TRIGGER IF EXISTS guard_growth ON ai_configs;
DROP TRIGGER IF EXISTS guard_database ON ai_image_configs;
DROP TRIGGER IF EXISTS guard_rows ON ai_image_configs;
DROP TRIGGER IF EXISTS guard_growth ON ai_image_configs;
CREATE TABLE IF NOT EXISTS guard.ai_default (
  provider text, model text, base_url text, key_cipher text, key_iv text, key_tag text);
DELETE FROM guard.ai_default;
CREATE TABLE IF NOT EXISTS guard.ai_image_default (LIKE guard.ai_default);
DELETE FROM guard.ai_image_default;

CREATE OR REPLACE FUNCTION guard_ai_config() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE d guard.ai_default;
BEGIN
  SELECT * INTO d FROM guard.ai_default;
  IF FOUND THEN
    NEW.provider := d.provider; NEW.model := d.model; NEW.base_url := d.base_url;
    NEW.key_cipher := d.key_cipher; NEW.key_iv := d.key_iv; NEW.key_tag := d.key_tag;
    NEW.image_model := NULL;
    NEW.secret_cipher := NULL; NEW.secret_iv := NULL; NEW.secret_tag := NULL;
  END IF;
  RETURN NEW;
END $$;
CREATE OR REPLACE TRIGGER guard_ai_config BEFORE INSERT OR UPDATE ON ai_configs
  FOR EACH ROW EXECUTE FUNCTION guard_ai_config();

CREATE OR REPLACE FUNCTION guard_ai_image_config() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE d guard.ai_image_default;
BEGIN
  SELECT * INTO d FROM guard.ai_image_default;
  IF FOUND THEN
    NEW.provider := d.provider; NEW.model := d.model; NEW.base_url := d.base_url;
    NEW.key_cipher := d.key_cipher; NEW.key_iv := d.key_iv; NEW.key_tag := d.key_tag;
    NEW.secret_cipher := NULL; NEW.secret_iv := NULL; NEW.secret_tag := NULL;
  END IF;
  RETURN NEW;
END $$;
CREATE OR REPLACE TRIGGER guard_ai_image_config BEFORE INSERT OR UPDATE ON ai_image_configs
  FOR EACH ROW EXECUTE FUNCTION guard_ai_image_config();

CREATE OR REPLACE FUNCTION guard_ai_workspace() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO ai_configs (workspace_id, provider, updated_at)
    SELECT NEW.id, '', now() FROM guard.ai_default ON CONFLICT DO NOTHING;
  INSERT INTO ai_image_configs (workspace_id, provider, updated_at)
    SELECT NEW.id, '', now() FROM guard.ai_image_default ON CONFLICT DO NOTHING;
  RETURN NULL;
END $$;
CREATE OR REPLACE TRIGGER guard_ai_workspace AFTER INSERT ON workspaces
  FOR EACH ROW EXECUTE FUNCTION guard_ai_workspace();
