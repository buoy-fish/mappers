defmodule MappersWeb.Plug.IngestAuthTest do
  # async: false -- tests set the global :ingest_secret app env.
  use MappersWeb.ConnCase, async: false

  @secret "test-ingest-secret"

  setup do
    prev = Application.get_env(:mappers, :ingest_secret)
    Application.put_env(:mappers, :ingest_secret, @secret)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:mappers, :ingest_secret, prev),
        else: Application.delete_env(:mappers, :ingest_secret)
    end)

    :ok
  end

  # A valid ChirpStack-shaped uplink: GPS, no gateways. The validator turns
  # that into a device_only hex, which is exactly what a stray sender could
  # paint on the map when ingest was open.
  defp uplink do
    %{
      "deviceInfo" => %{"devEui" => "FE4A3E4DA3349A77"},
      "deduplicationId" => Ecto.UUID.generate(),
      "device_type" => "buoy-183122",
      "fCnt" => 1,
      "time" => "2026-12-04T00:00:00Z",
      "object" => %{"latitude" => 26.74, "longitude" => -113.64},
      "rxInfo" => []
    }
  end

  defp post_uplink(conn), do: post(conn, "/api/v1/ingest/uplink", uplink())

  defp uplink_count, do: Mappers.Repo.aggregate(Mappers.Uplinks.Uplink, :count)

  test "rejects an uplink with no token and stores nothing", %{conn: conn} do
    before = uplink_count()
    conn = post_uplink(conn)

    assert conn.status == 401
    assert uplink_count() == before
  end

  test "rejects an uplink with the wrong token", %{conn: conn} do
    conn = conn |> put_req_header("authorization", "Bearer nope") |> post_uplink()

    assert conn.status == 401
  end

  test "rejects everyone when the server has no secret configured", %{conn: conn} do
    Application.delete_env(:mappers, :ingest_secret)

    conn = conn |> put_req_header("authorization", "Bearer ") |> post_uplink()

    assert conn.status == 401
  end

  test "rejects an empty token when the server's secret is blank", %{conn: conn} do
    # MAP_INGEST_SECRET= left empty in .env reads as "", which an empty
    # Bearer would otherwise match.
    Application.put_env(:mappers, :ingest_secret, "")

    conn = conn |> put_req_header("authorization", "Bearer ") |> post_uplink()

    assert conn.status == 401
  end

  test "the scheme is case-insensitive", %{conn: conn} do
    conn = conn |> put_req_header("authorization", "BEARER #{@secret}") |> post_uplink()

    assert conn.status in 200..299
  end

  test "accepts our forwarder's token", %{conn: conn} do
    before = uplink_count()
    conn = conn |> put_req_header("authorization", "Bearer #{@secret}") |> post_uplink()

    assert conn.status in 200..299
    assert uplink_count() == before + 1
  end
end
