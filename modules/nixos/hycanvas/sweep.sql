-- Housekeeping of ./default.nix (hycanvas-sweep). Nothing a guest made by
-- hand goes: only surplus autosaves, idle edit journals, empty accounts.

-- Autosaves (one every few seconds of editing): the newest 30 of a design.
DELETE FROM design_snapshots s USING (
  SELECT id, row_number() OVER (PARTITION BY design_id ORDER BY created_at DESC) AS n
  FROM design_snapshots WHERE kind = 'AUTO'
) old
WHERE s.id = old.id AND old.n > 30
  AND NOT EXISTS (SELECT 1 FROM designs d WHERE d.current_snapshot_id = s.id);

-- The edit journal of designs untouched for a week; the saved versions stay.
DELETE FROM design_update_logs l
WHERE NOT EXISTS (SELECT 1 FROM design_branches b WHERE b.design_id = l.design_id)
  AND NOT EXISTS (SELECT 1 FROM design_update_logs n
    WHERE n.design_id = l.design_id AND n.created_at > now() - interval '7 days');

-- Guests who never made anything (bots, one-time visits), idle for a month.
CREATE TEMP TABLE idle AS SELECT u.id FROM users u
WHERE u.email LIKE 'guest-%@guest.invalid'
  AND u.created_at < now() - interval '30 days'
  AND NOT EXISTS (SELECT 1 FROM sessions s
    WHERE s.user_id = u.id AND s.last_seen_at > now() - interval '30 days')
  AND NOT EXISTS (SELECT 1 FROM workspaces w WHERE w.owner_id = u.id AND (
    EXISTS (SELECT 1 FROM designs d WHERE d.workspace_id = w.id)
    OR EXISTS (SELECT 1 FROM assets a WHERE a.workspace_id = w.id)
    OR EXISTS (SELECT 1 FROM brand_kits k WHERE k.workspace_id = w.id)
    OR EXISTS (SELECT 1 FROM templates t WHERE t.workspace_id = w.id)
    OR EXISTS (SELECT 1 FROM workspace_members m WHERE m.workspace_id = w.id AND m.user_id <> u.id)))
LIMIT 5000;
DELETE FROM invitations WHERE invited_by_id IN (SELECT id FROM idle);
DELETE FROM workspaces WHERE owner_id IN (SELECT id FROM idle);
DELETE FROM users WHERE id IN (SELECT id FROM idle);

DELETE FROM guard.gap g WHERE NOT EXISTS (SELECT 1 FROM designs d WHERE d.id = g.design_id);
DELETE FROM guard.spent WHERE day < current_date;
