defmodule Mappers.Repo.Migrations.PurgeCiFixtureUplinks do
  @moduledoc """
  Removes the fake uplinks app.buoy.fish's CI posted to the live map
  (Sep 30 - Dec 4, 2026), keeping a copy so `down` can put them back.

  Every fixture device in app's test suite got a default map destination and
  CI had no BUOY_MAPPERS_INGEST_URL, so tests that ingest a GPS uplink posted
  here (stopped by app#1292; ingest now needs our token, mappers#41). On prod
  that was 33,841 uplinks, each heard only by the `device_only` placeholder,
  on 7 hexes near Bahia Asuncion: 4 hexes held nothing else, and one real hex
  showed the fixtures' earlier first_seen.

  An uplink is purged only when ALL of these hold, so a real device can't be
  caught by a look-alike name:
    * `device_type` is a model name with a numeric suffix (`buoy-183122`,
      `buoy-8676`; app's `test/support/fixtures/restart_fixtures.ex`). Real
      types carry no digits (`buoy`, `mapper`, `field-test`).
    * it sits on one of the 7 hexes the fixtures painted (read off prod
      2026-12-04; every fixture is on one of them);
    * its first_timestamp falls in the leak window, Sep 30 - Dec 4, 2026.
  Guards then abort the migration, and so the deploy, before anything changes:
  a match count outside 33,000-35,000 (0, a fresh database, is a no-op),
  or any match heard by a real gateway.

  Tables: h3_links references uplinks and h3_res9 (foreign keys), so rows go
  links first on the way out and hexes first on the way back. The archive
  lives in its own schema, `ci_fixture_purge`, so nothing that publishes
  `public` geometry (Martin) can serve the purged hexes.

  Up: copy the matched uplinks, their heard rows and links, and every hex they
  touched into `ci_fixture_purge`; delete the rows; delete the hexes left with
  no links. On the hexes that keep real uplinks, undo only what a fixture set:
  first_seen when it equals a fixture's timestamp, best RSSI when it equals a
  fixture's reading and beats every real one. Hexes are upserted per uplink
  (Mappers.H3.create keeps max RSSI and min first_seen) and never recomputed,
  which is why the migration fixes them itself.

  Down: put the archived hexes and rows back and drop the schema.

  Corners: the old release keeps ingesting while this runs. A real uplink
  landing on one of the 3 shared hexes can lose its best-RSSI/first_seen
  update (H3.create reads, then writes). The 4 fixture-only hexes get no real
  traffic, so the delete can't race an update there. `down` restores hexes as
  archived, dropping updates made after `up`. The archive stays until a later
  migration drops the schema.
  """
  use Ecto.Migration

  @prod_hexes ~w(894870713b3ffff 8948714a093ffff 8948714a463ffff 8948714a467ffff
                 8948715a30bffff 89487396d73ffff 896d6945e67ffff)
  @prod_expected {33_000, 35_000}

  def up, do: Enum.each(up_statements(), &execute/1)
  def down, do: Enum.each(down_statements(), &execute/1)

  @doc "The test passes its own hexes and expected count; the deploy uses prod's."
  def up_statements(hexes \\ @prod_hexes, {min, max} \\ @prod_expected) do
    hex_list = Enum.map_join(hexes, ",", &"'#{&1}'")

    fixture = """
    u.device_type ~ '^[a-z-]+-[0-9]+$'
      AND u.first_timestamp >= '2026-09-30' AND u.first_timestamp < '2026-12-05'
      AND EXISTS (SELECT 1 FROM h3_links l WHERE l.uplink_id = u.id AND l.h3_res9_id IN (#{hex_list}))
    """

    [
      """
      DO $$
      DECLARE matched int; heard_by_gateway int;
      BEGIN
        SELECT count(*) INTO matched FROM uplinks u WHERE #{fixture};
        -- 0 is a fresh database (dev, test): nothing to purge.
        IF matched > 0 AND (matched < #{min} OR matched > #{max}) THEN
          RAISE EXCEPTION 'ci fixture purge: % uplinks match, expected #{min}-#{max}; refusing', matched;
        END IF;
        SELECT count(*) INTO heard_by_gateway
          FROM uplinks u JOIN uplinks_heard h ON h.uplink_id = u.id
          WHERE #{fixture} AND h.hotspot_name IS DISTINCT FROM 'device_only';
        IF heard_by_gateway > 0 THEN
          RAISE EXCEPTION 'ci fixture purge: % matched uplinks were heard by a gateway; refusing', heard_by_gateway;
        END IF;
      END $$
      """,
      "CREATE SCHEMA ci_fixture_purge",
      "CREATE TABLE ci_fixture_purge.uplinks AS SELECT u.* FROM uplinks u WHERE #{fixture}",
      """
      CREATE TABLE ci_fixture_purge.uplinks_heard AS
        SELECT h.* FROM uplinks_heard h JOIN ci_fixture_purge.uplinks u ON u.id = h.uplink_id
      """,
      """
      CREATE TABLE ci_fixture_purge.h3_links AS
        SELECT l.* FROM h3_links l JOIN ci_fixture_purge.uplinks u ON u.id = l.uplink_id
      """,
      """
      CREATE TABLE ci_fixture_purge.h3_res9 AS
        SELECT r.* FROM h3_res9 r WHERE r.id IN (SELECT h3_res9_id FROM ci_fixture_purge.h3_links)
      """,
      "DELETE FROM h3_links l USING ci_fixture_purge.h3_links a WHERE l.id = a.id",
      "DELETE FROM uplinks_heard h USING ci_fixture_purge.uplinks_heard a WHERE h.id = a.id",
      "DELETE FROM uplinks u USING ci_fixture_purge.uplinks a WHERE u.id = a.id",
      """
      DELETE FROM h3_res9 r USING ci_fixture_purge.h3_res9 a
        WHERE r.id = a.id AND NOT EXISTS (SELECT 1 FROM h3_links l WHERE l.h3_res9_id = r.id)
      """,
      # first_seen: only where a fixture set it (it equals the hex's earliest
      # fixture timestamp), back to the earliest real uplink.
      """
      UPDATE h3_res9 r SET first_seen = s.first_seen, updated_at = now() at time zone 'utc'
        FROM (
          SELECT l.h3_res9_id AS id, min(u.first_timestamp) AS first_seen
            FROM h3_links l JOIN uplinks u ON u.id = l.uplink_id
            WHERE l.h3_res9_id IN (SELECT id FROM ci_fixture_purge.h3_res9)
            GROUP BY l.h3_res9_id
        ) s,
        (
          SELECT l.h3_res9_id AS id, min(u.first_timestamp) AS first_seen
            FROM ci_fixture_purge.h3_links l JOIN ci_fixture_purge.uplinks u ON u.id = l.uplink_id
            GROUP BY l.h3_res9_id
        ) f
        WHERE r.id = s.id AND r.id = f.id AND r.first_seen = f.first_seen
          AND s.first_seen > r.first_seen
      """,
      # best RSSI: only where a fixture's reading set it and beats every real one.
      """
      UPDATE h3_res9 r SET best_rssi = b.rssi, snr = b.snr, updated_at = now() at time zone 'utc'
        FROM (
          SELECT DISTINCT ON (l.h3_res9_id) l.h3_res9_id AS id, h.rssi, h.snr
            FROM h3_links l JOIN uplinks_heard h ON h.uplink_id = l.uplink_id
            WHERE l.h3_res9_id IN (SELECT id FROM ci_fixture_purge.h3_res9) AND h.rssi IS NOT NULL
            ORDER BY l.h3_res9_id, h.rssi DESC NULLS LAST
        ) b
        WHERE r.id = b.id AND r.best_rssi > b.rssi
          AND EXISTS (
            SELECT 1 FROM ci_fixture_purge.h3_links l
              JOIN ci_fixture_purge.uplinks_heard h ON h.uplink_id = l.uplink_id
              WHERE l.h3_res9_id = r.id AND h.rssi = r.best_rssi
          )
      """
    ]
  end

  def down_statements do
    [
      # A hex that kept real links is updated in place (h3_links references
      # it); only the deleted ones are inserted.
      """
      UPDATE h3_res9 r
        SET best_rssi = a.best_rssi, snr = a.snr, first_seen = a.first_seen, updated_at = a.updated_at
        FROM ci_fixture_purge.h3_res9 a WHERE r.id = a.id
      """,
      """
      INSERT INTO h3_res9
        SELECT * FROM ci_fixture_purge.h3_res9 a WHERE NOT EXISTS (SELECT 1 FROM h3_res9 r WHERE r.id = a.id)
      """,
      "INSERT INTO uplinks SELECT * FROM ci_fixture_purge.uplinks",
      "INSERT INTO uplinks_heard SELECT * FROM ci_fixture_purge.uplinks_heard",
      "INSERT INTO h3_links SELECT * FROM ci_fixture_purge.h3_links",
      "DROP SCHEMA ci_fixture_purge CASCADE"
    ]
  end
end
