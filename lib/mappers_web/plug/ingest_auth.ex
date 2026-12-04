defmodule MappersWeb.Plug.IngestAuth do
  @moduledoc """
  Trusted-forwarder authentication for the ingest endpoint.

  Only app.buoy.fish may publish (its payload forwarder, its admin "Test
  forward" button, and its `mix mappers.backfill_buoy` task): the request must carry `Authorization: Bearer <secret>` matching
  `Application.get_env(:mappers, :ingest_secret)` (`MAP_INGEST_SECRET`).
  Anything else gets a 401 and nothing is stored.

  Ingest used to be open to any sender, inherited from the public Helium
  mappers. Our validation is relaxed for our own devices (an uplink with
  GPS and no gateways still paints a `device_only` hex), so an open door let
  anyone draw coverage: app CI's test fixtures painted fake hexes near
  Bahía Asunción for two months (Sep 30 to Dec 3, 2026). Fails closed: with
  no secret configured on the server, every request is refused.

  An accepted request is marked `:trusted_ingest`, which
  `MappersWeb.Plug.RateLimit` honors by skipping the per-IP limit.
  """

  import Plug.Conn

  def init(opts), do: opts

  def call(conn, _opts) do
    expected = Application.get_env(:mappers, :ingest_secret)
    provided = bearer_token(conn)

    if is_binary(expected) and expected != "" and is_binary(provided) and
         Plug.Crypto.secure_compare(provided, expected) do
      assign(conn, :trusted_ingest, true)
    else
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(401, ~s({"error":"unauthorized"}))
      |> halt()
    end
  end

  # The auth scheme is case-insensitive (RFC 7235).
  defp bearer_token(conn) do
    with [header | _] <- get_req_header(conn, "authorization"),
         [scheme, token] <- String.split(header, " ", parts: 2),
         "bearer" <- String.downcase(scheme) do
      String.trim(token)
    else
      _ -> nil
    end
  end
end
