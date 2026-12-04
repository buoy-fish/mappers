defmodule MappersWeb.Router do
  use MappersWeb, :router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_flash
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    # After the secure headers: lets app.buoy.fish frame the map picker.
    plug MappersWeb.Plug.FrameAncestors
    plug MappersWeb.Plug.RateLimit, ["browser_actions", 60]
  end

  pipeline :api do
    plug :accepts, ["json"]
    plug MappersWeb.Plug.RateLimit, ["api_actions", 300]
  end

  # Ingest pipeline. `IngestAuth` admits only app.buoy.fish (its forwarder
  # and its `mix mappers.backfill_buoy` task) by their
  # `Authorization: Bearer <MAP_INGEST_SECRET>` and 401s everyone else, so
  # `RateLimit` only ever sees trusted callers and bypasses for them.
  pipeline :ingest_api do
    plug :accepts, ["json"]
    plug MappersWeb.Plug.IngestAuth
    plug MappersWeb.Plug.RateLimit, ["ingest_actions", 600]
  end

  pipeline :admin_api do
    plug :accepts, ["json"]
    plug MappersWeb.Plug.RateLimit, ["admin_actions", 60]
    plug MappersWeb.Plug.AdminAuth
  end

  pipeline :allow_cors do
    plug Corsica, origins: "*"
  end

  # Composed IN FRONT of :browser for the deep-link catch-all only (see the
  # bottom of this file). Kept as its own pipeline rather than folded into
  # :browser, which serves /uplinks/* — a reserved prefix that must still mount
  # the SPA via its own earlier route.
  pipeline :reject_reserved do
    plug MappersWeb.Plug.ReservedPaths
  end

  scope "/", MappersWeb do
    pipe_through :browser

    get "/", PageController, :index
    get "/uplinks/*path", PageController, :index
    get "/metrics", PrometheusController, :scrape
  end

  # Ingest endpoint: separate pipeline so only trusted forwarders get in,
  # and they bypass the per-IP rate limiter that protects browser reads.
  scope "/api/v1", MappersWeb do
    pipe_through :ingest_api

    post "/ingest/uplink", API.V1.IngestUplinkController, :create
  end

  scope "/api/v1", MappersWeb do
    pipe_through :api

    get "/uplinks/hex/:h3_index", API.V1.UplinkController, :get_uplinks
    get "/hexes", API.V1.HexController, :index
    get "/gateways", API.V1.GatewayController, :index
  end

  scope "/api/v1", MappersWeb do
    pipe_through :api
    pipe_through :allow_cors

    get "/coverage/geo/:coords", API.V1.CoverageController, :get_coverage_from_geo
    get "/coverage/count/:coords", API.V1.CoverageController, :count_pings_near
    get "/coverage/timeline", API.V1.TimelineController, :index
  end

  scope "/api/v1/admin", MappersWeb do
    pipe_through :admin_api

    delete "/gateways/:gateway_id/coverage",
           API.V1.Admin.GatewayCoverageController,
           :delete
  end

  # Enables LiveDashboard only for development
  #
  # If you want to use the LiveDashboard in production, you should put
  # it behind authentication and allow only admins to access it.
  # If your application does not have an admins-only section yet,
  # you can use Plug.BasicAuth to set up some basic authentication
  # as long as you are also using SSL (which you should anyway).
  if Mix.env() in [:dev, :test] do
    import Phoenix.LiveDashboard.Router

    scope "/" do
      pipe_through :browser
      live_dashboard "/dashboard", metrics: MappersWeb.Telemetry
    end
  end

  # Project / view deep-links: `/<project-slug>[/<display-flag>...]`, e.g.
  # `/gulf-of-nicoya/show-gateways/hide-coverage`. The URL contract lives in
  # assets/js/utils/projectLink.js; the server just mounts the SPA shell (with
  # project-aware link-preview metadata) and lets React apply the view.
  #
  # Declared LAST on purpose: Phoenix matches routes in definition order, so
  # every explicit route above — the API scopes, /metrics, the dev dashboard —
  # still wins. What falls through is anything they didn't match, including a
  # typo'd /api/... or /metrics/<anything>; `ReservedPaths` 404s those before
  # `:browser` negotiates a format, so a JSON caller gets a 404 rather than the
  # 406 that `accepts ["html"]` would raise first.
  scope "/", MappersWeb do
    pipe_through [:reject_reserved, :browser]

    get "/:project", PageController, :index
    get "/:project/*flags", PageController, :index
  end
end
