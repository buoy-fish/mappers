defmodule Mappers.Repo.Migrations.PurgeCiFixtureUplinks do
  @moduledoc """
  Removes the fake uplinks app.buoy.fish's CI posted to the live map
  (Sep 30 - Dec 3, 2026), keeping a copy so `down` can put them back.

  Every fixture device in app's test suite got a default map destination and
  CI had no BUOY_MAPPERS_INGEST_URL, so tests that ingest a GPS uplink posted
  here (stopped by app#1292; ingest now needs our token, mappers#41). On prod
  that was ~33.8k uplinks, each heard only by the `device_only` placeholder,
  on 7 hexes near Bahia Asuncion: 4 hexes held nothing else, and one real hex
  showed the fixtures' earlier first_seen.

  Fingerprint: `device_type` is an OEM model name with a numeric suffix
  (`buoy-183122`, `buoy-8676`; `test/support/fixtures/restart_fixtures.ex` in
  app). Real types carry no digits (`buoy`, `mapper`, `field-test`). Two
  guards abort the migration, and so the deploy, before anything changes: more
  than 40k matches, or any match heard by a real gateway.

  Tables: h3_links references uplinks and h3_res9 (foreign keys), so rows
  go links first on the way out and hexes first on the way back.

  Up: copy the matched uplinks, their heard rows and links, and every hex
  they touched into `ci_fixture_purge_*` tables; delete the rows; delete the
  hexes left with no links; on the rest, restore first_seen (and best RSSI,
  if a fixture had raised it) from the real uplinks that remain. Hexes are
  upserted per uplink (Mappers.H3.create keeps max RSSI and min first_seen)
  and never recomputed, which is why the migration fixes them itself.

  Down: put the archived rows and hexes back and drop the archive tables.

  Corners: a real uplink landing on one of the 3 shared hexes while this
  runs can lose its best-RSSI/first_seen update (H3.create reads, then
  writes). `down` restores the hexes as archived, dropping such updates
  made after `up`. The archive tables stay until a later migration drops
  them.
  """
  use Ecto.Migration

  @fixture ~S"device_type ~ '^[a-z-]+-[0-9]{4,}$'"

  def up, do: Enum.each(up_statements(), &execute/1)
  def down, do: Enum.each(down_statements(), &execute/1)

  def up_statements do
    [
      """
      DO $$
      DECLARE matched int; heard_by_gateway int;
      BEGIN
        SELECT count(*) INTO matched FROM uplinks WHERE #{@fixture};
        IF matched > 40000 THEN
          RAISE EXCEPTION 'ci fixture purge: % uplinks match, expected ~33.8k; refusing', matched;
        END IF;
        SELECT count(*) INTO heard_by_gateway
          FROM uplinks u JOIN uplinks_heard h ON h.uplink_id = u.id
          WHERE u.#{@fixture} AND h.hotspot_name IS DISTINCT FROM 'device_only';
        IF heard_by_gateway > 0 THEN
          RAISE EXCEPTION 'ci fixture purge: % matched uplinks were heard by a gateway; refusing', heard_by_gateway;
        END IF;
      END $$
      """,
      "CREATE TABLE ci_fixture_purge_uplinks AS SELECT * FROM uplinks WHERE #{@fixture}",
      """
      CREATE TABLE ci_fixture_purge_uplinks_heard AS
        SELECT h.* FROM uplinks_heard h JOIN ci_fixture_purge_uplinks u ON u.id = h.uplink_id
      """,
      """
      CREATE TABLE ci_fixture_purge_h3_links AS
        SELECT l.* FROM h3_links l JOIN ci_fixture_purge_uplinks u ON u.id = l.uplink_id
      """,
      """
      CREATE TABLE ci_fixture_purge_h3_res9 AS
        SELECT r.* FROM h3_res9 r
        WHERE r.id IN (SELECT h3_res9_id FROM ci_fixture_purge_h3_links)
      """,
      "DELETE FROM h3_links l USING ci_fixture_purge_h3_links a WHERE l.id = a.id",
      "DELETE FROM uplinks_heard h USING ci_fixture_purge_uplinks_heard a WHERE h.id = a.id",
      "DELETE FROM uplinks u USING ci_fixture_purge_uplinks a WHERE u.id = a.id",
      """
      DELETE FROM h3_res9 r USING ci_fixture_purge_h3_res9 a
        WHERE r.id = a.id AND NOT EXISTS (SELECT 1 FROM h3_links l WHERE l.h3_res9_id = r.id)
      """,
      """
      UPDATE h3_res9 r SET first_seen = s.first_seen, updated_at = now() at time zone 'utc'
        FROM (
          SELECT l.h3_res9_id AS id, min(u.first_timestamp) AS first_seen
            FROM h3_links l JOIN uplinks u ON u.id = l.uplink_id
            WHERE l.h3_res9_id IN (SELECT id FROM ci_fixture_purge_h3_res9)
            GROUP BY l.h3_res9_id
        ) s
        WHERE r.id = s.id AND r.first_seen IS DISTINCT FROM s.first_seen
      """,
      """
      UPDATE h3_res9 r SET best_rssi = b.rssi, snr = b.snr, updated_at = now() at time zone 'utc'
        FROM (
          SELECT DISTINCT ON (l.h3_res9_id) l.h3_res9_id AS id, h.rssi, h.snr
            FROM h3_links l JOIN uplinks_heard h ON h.uplink_id = l.uplink_id
            WHERE l.h3_res9_id IN (SELECT id FROM ci_fixture_purge_h3_res9)
            ORDER BY l.h3_res9_id, h.rssi DESC
        ) b
        WHERE r.id = b.id AND r.best_rssi > b.rssi
      """
    ]
  end

  def down_statements do
    [
      # h3_links references h3_res9, so a hex that kept real links is
      # updated in place; only the deleted ones are inserted.
      """
      UPDATE h3_res9 r
        SET best_rssi = a.best_rssi, snr = a.snr, first_seen = a.first_seen, updated_at = a.updated_at
        FROM ci_fixture_purge_h3_res9 a WHERE r.id = a.id
      """,
      """
      INSERT INTO h3_res9
        SELECT * FROM ci_fixture_purge_h3_res9 a WHERE NOT EXISTS (SELECT 1 FROM h3_res9 r WHERE r.id = a.id)
      """,
      "INSERT INTO uplinks SELECT * FROM ci_fixture_purge_uplinks",
      "INSERT INTO uplinks_heard SELECT * FROM ci_fixture_purge_uplinks_heard",
      "INSERT INTO h3_links SELECT * FROM ci_fixture_purge_h3_links",
      "DROP TABLE ci_fixture_purge_h3_links",
      "DROP TABLE ci_fixture_purge_uplinks_heard",
      "DROP TABLE ci_fixture_purge_uplinks",
      "DROP TABLE ci_fixture_purge_h3_res9"
    ]
  end
end
