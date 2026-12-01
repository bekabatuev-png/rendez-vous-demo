-- ════════════════════════════════════════════════════════════════════
-- Invisible Map · moderation cheat-sheet (run as needed, not as a migration)
-- The SQL Editor runs as an admin, so RLS does not block these.
-- ════════════════════════════════════════════════════════════════════

-- 1. See the moderation queue (oldest first)
select id, city, emotion, language, story, created_at
from public.map_pins
where not is_approved
order by created_at
limit 50;

-- 2. Approve one pin
--    (fires the Database Webhook → /api/analyze → AI columns get filled)
update public.map_pins set is_approved = true where id = '00000000-0000-0000-0000-000000000000';

-- 3. Reject / remove a pin (contains personal info, harmful content, spam…)
delete from public.map_pins where id = '00000000-0000-0000-0000-000000000000';

-- 4. Approved pins whose AI analysis failed or has not run yet
select id, city, ai_error, created_at
from public.map_pins
where is_approved and ai_analyzed_at is null;

-- 5. Force re-analysis of one pin (then call the backlog endpoint, see README)
update public.map_pins
set ai_analyzed_at = null, ai_error = null
where id = '00000000-0000-0000-0000-000000000000';
