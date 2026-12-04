defmodule Mappers.PurgeCiFixtureUplinksTest do
  # Runs the migration's own SQL against uplinks ingested the real way.
  use Mappers.DataCase, async: false

  alias Mappers.Ingest
  alias Mappers.Repo

  alias Mappers.Repo.Migrations.PurgeCiFixtureUplinks, as: Purge

  # `mix test` migrates in this VM, which may already have loaded it.
  unless Code.ensure_loaded?(Purge),
    do: Code.require_file("priv/repo/migrations/20261204220927_purge_ci_fixture_uplinks.exs")

  # Fixtures carry earlier timestamps than the real uplink sharing their hex,
  # as on prod (hex 8948714a463ffff: fixture Sep 30, first real uplink Oct 21).
  # Both inside the leak window (Sep 30 - Dec 4, 2026).
  @fixture_at 1_791_000_000_000
  @real_at 1_793_400_000_000

  @shared {26.7400, -113.6400}
  @fixture_only {26.9000, -113.9000}
  @real_only {27.0143, -114.0426}

  defp ingest!({lat, lng}, device_type, reported_at, hotspots) do
    %Ingest.IngestUplinkResponse{} =
      Ingest.ingest_uplink(%{
        "app_eui" => "0000000000000000",
        "dev_eui" => Ecto.UUID.generate() |> binary_part(0, 16),
        "id" => Ecto.UUID.generate(),
        "device_type" => device_type,
        "fcnt" => 1,
        "reported_at" => reported_at,
        "decoded" => %{
          "payload" => %{
            "latitude" => lat,
            "longitude" => lng,
            "accuracy" => 1.0,
            "altitude" => 2.0
          },
          "status" => "success"
        },
        "hotspots" => hotspots
      })
  end

  defp gateway do
    [
      %{
        "id" => "11yjJpWxeS4Hz5bgZ7cPAPRdqR4WN1cKxGcJTDVVCGUBf8fcmkU",
        "name" => "Punta Prieta",
        "lat" => 27.0,
        "long" => -114.0,
        # Below the -100 dBm device_only placeholder the fixtures carry, so the
        # fixtures set the shared hex's best RSSI and the purge must undo it.
        "rssi" => -110.0,
        "snr" => 6.0,
        "frequency" => 915.2,
        "spreading" => "SF9BW125",
        "reported_at" => @real_at
      }
    ]
  end

  defp count(table), do: Repo.query!("SELECT count(*) FROM #{table}").rows |> hd() |> hd()
  defp hex(point), do: :h3.from_geo(point, 9) |> :h3.to_string() |> to_string()

  defp hex_row(point) do
    case Repo.query!("SELECT first_seen, best_rssi FROM h3_res9 WHERE id = $1", [hex(point)]).rows do
      [[first_seen, rssi]] -> {first_seen, rssi}
      [] -> nil
    end
  end

  defp run(statements), do: Enum.each(statements, &Repo.query!/1)

  defp purge(expected \\ {1, 10}),
    do: run(Purge.up_statements([hex(@shared), hex(@fixture_only)], expected))

  setup do
    # mix test already applied this migration: drop its (empty) archive tables.
    run(Purge.down_statements())

    for t <- ~w(buoy-183122 buoy-8676), do: ingest!(@shared, t, @fixture_at, [])
    ingest!(@fixture_only, "field-test-40210", @fixture_at, [])
    ingest!(@shared, "buoy", @real_at, gateway())
    ingest!(@real_only, "mapper", @real_at, [])
    :ok
  end

  test "up removes fixtures and their hexes, and fixes the shared hex" do
    real_shared_before = hex_row(@shared)
    real_only_before = hex_row(@real_only)
    {fixture_first_seen, _} = real_shared_before

    purge()

    assert count("uplinks") == 2
    assert count("uplinks_heard") == 2
    assert count("h3_links") == 2
    assert count("ci_fixture_purge.uplinks") == 3
    assert count("ci_fixture_purge.h3_res9") == 2

    assert hex_row(@fixture_only) == nil
    assert hex_row(@real_only) == real_only_before

    {first_seen, best_rssi} = hex_row(@shared)
    assert NaiveDateTime.compare(first_seen, fixture_first_seen) == :gt
    real_first_seen = DateTime.from_unix!(div(@real_at, 1000)) |> DateTime.to_naive()
    assert NaiveDateTime.compare(first_seen, real_first_seen) == :eq
    assert best_rssi == -110.0
  end

  test "leaves look-alike names off the fixture hexes, and outside the leak window" do
    ingest!(@real_only, "rak-4631", @fixture_at, [])
    ingest!(@shared, "buoy-777", 1_798_000_000_000, [])

    purge()

    assert count("uplinks") == 4
    assert count("ci_fixture_purge.uplinks") == 3
  end

  test "refuses when the match count is outside the expected range" do
    assert_raise Postgrex.Error, ~r/expected 100-200/, fn -> purge({100, 200}) end
  end

  test "down restores the rows and hexes exactly" do
    before =
      {count("uplinks"), count("uplinks_heard"), count("h3_links"), hex_row(@shared),
       hex_row(@fixture_only)}

    purge()
    run(Purge.down_statements())

    assert {count("uplinks"), count("uplinks_heard"), count("h3_links"), hex_row(@shared),
            hex_row(@fixture_only)} ==
             before
  end

  test "refuses when a matched uplink was heard by a real gateway" do
    ingest!(@shared, "buoy-99999", @real_at, gateway())

    assert_raise Postgrex.Error, ~r/heard by a gateway/, fn -> purge() end
  end
end
