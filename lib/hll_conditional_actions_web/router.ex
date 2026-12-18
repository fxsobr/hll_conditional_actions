defmodule HllConditionalActionsWeb.Router do
  use HllConditionalActionsWeb, :router

  import HllConditionalActionsWeb.UserAuth

  import HllConditionalActionsWeb.ShopAuth,
    only: [fetch_current_customer: 2, require_open_shop: 2]

  alias HllConditionalActionsWeb.Plugs
  alias HllConditionalActionsWeb.ShopAuth
  alias HllConditionalActionsWeb.UserAuth

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {HllConditionalActionsWeb.Layouts, :root}
    # Runs first so a sign in form that outlived its session is answered with a
    # fresh form instead of a CSRF error page. Everything else, including the
    # sign in form with a valid token, goes through :protect_from_forgery.
    plug Plugs.StaleLoginForm
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug Plugs.SecurityHeaders
    plug Plugs.Locale
    plug :fetch_current_user
  end

  pipeline :api do
    plug :accepts, ["json"]
  end

  # The public VIP shop: its own root layout and its own customer session,
  # and only while at least one server installed the module.
  pipeline :shop do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {HllConditionalActionsWeb.Layouts, :shop_root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug Plugs.SecurityHeaders, framed: :self
    plug Plugs.Locale
    plug :fetch_current_customer
    plug :require_open_shop
  end

  # Password guessing is the only attack this app exposes to the open internet,
  # so the sign in form gets a counter of its own. Caddy limits by address in
  # front; this one also limits by account.
  pipeline :throttle_login do
    plug Plugs.LoginRateLimit
  end

  # Payment providers call these server to server. There is no session and no
  # CSRF token; each provider module verifies the request itself.
  scope "/webhooks", HllConditionalActionsWeb do
    post "/:provider", ShopPaymentController, :webhook
  end

  scope "/shop", HllConditionalActionsWeb do
    pipe_through :shop

    get "/assets/:id", ShopAssetController, :show
    post "/login", ShopSessionController, :create
    delete "/logout", ShopSessionController, :delete
    get "/auth/discord", ShopDiscordController, :request
    get "/auth/discord/callback", ShopDiscordController, :callback
    get "/return/:provider", ShopPaymentController, :return

    live_session :shop, on_mount: [{Plugs.Locale, :default}, {ShopAuth, :mount_customer}] do
      live "/", ShopLive.Index, :index
      live "/login", ShopLive.Login, :new
      live "/register", ShopLive.Register, :new
      live "/reset", ShopLive.ForgotPassword, :new
      live "/reset/:token", ShopLive.ResetPassword, :edit
    end

    live_session :shop_customer,
      on_mount: [{Plugs.Locale, :default}, {ShopAuth, :require_customer}] do
      live "/account", ShopLive.Account, :show
      live "/buy/:id", ShopLive.Checkout, :new
      live "/orders/:id", ShopLive.Order, :show
    end
  end

  # Probes are unauthenticated on purpose: they run before anyone can sign in.
  scope "/health", HllConditionalActionsWeb do
    pipe_through :api

    get "/", HealthController, :index
    get "/ready", HealthController, :ready
  end

  # Everyone, signed in or not.
  scope "/", HllConditionalActionsWeb do
    pipe_through :browser

    get "/locale/:locale", LocaleController, :update
    delete "/logout", SessionController, :delete
  end

  scope "/", HllConditionalActionsWeb do
    # The rate limiter runs after :redirect_if_authenticated, so somebody who
    # is already signed in never spends a counter by reloading /login.
    pipe_through [:browser, :redirect_if_authenticated, :throttle_login]

    get "/login", SessionController, :new
    post "/login", SessionController, :create
  end

  # The second factor. Not behind :require_authenticated_user, because the
  # visitor deliberately is not authenticated yet — the controller's own plug
  # is what demands a session that has passed the password.
  scope "/", HllConditionalActionsWeb do
    pipe_through [:browser, :redirect_if_authenticated]

    get "/login/code", TwoFactorController, :new
    post "/login/code", TwoFactorController, :create
  end

  # The password form is reachable while `must_change_password?` is set, which
  # is exactly when every other authenticated page redirects away.
  scope "/", HllConditionalActionsWeb do
    pipe_through [:browser, :require_authenticated_user]

    get "/rules/export", RuleExportController, :export
  end

  scope "/", HllConditionalActionsWeb do
    pipe_through [:browser, :require_authenticated_user]

    live_session :password_change,
      on_mount: [
        {Plugs.Locale, :default},
        {UserAuth, :ensure_authenticated_allow_password_change}
      ] do
      live "/account/password", AccountLive.Password, :edit
    end
  end

  scope "/", HllConditionalActionsWeb do
    pipe_through [:browser, :require_authenticated_user]

    # One live_session for every authenticated page, because navigating across
    # live_sessions forces a full page reload - which would happen on every
    # click in the sidebar. Per-page permissions are declared by the LiveViews
    # themselves with `on_mount {UserAuth, {:ensure_permission, ...}}`, so they
    # are still enforced server side.
    live_session :authenticated,
      on_mount: [
        {Plugs.Locale, :default},
        {UserAuth, :ensure_authenticated},
        HllConditionalActionsWeb.FeatureGuard
      ] do
      live "/", DashboardLive, :index
      live "/account", AccountLive.Show, :show

      live "/servers", ServerLive.Index, :index
      live "/servers/new", ServerLive.Index, :new
      live "/servers/:id/edit", ServerLive.Index, :edit
      live "/servers/:id", ServerLive.Show, :show

      # Everything about one server lives under it: the sidebar switches to
      # that server's pages, and switching server keeps the page.
      live "/servers/:server_id/marketplace", MarketplaceLive, :index
      live "/servers/:server_id/feed", FeedLive, :index
      live "/servers/:server_id/leaderboard", LeaderboardLive, :index
      live "/servers/:server_id/matches", MatchLive.Index, :index
      live "/servers/:server_id/matches/:id", MatchLive.Show, :show
      live "/servers/:server_id/rules", RuleLive.Index, :index
      live "/servers/:server_id/history", ExecutionLive.Index, :index
      live "/servers/:server_id/geofences", GeofenceLive.Index, :index
      live "/servers/:server_id/geofences/new", GeofenceLive.Index, :new
      live "/servers/:server_id/geofences/:id/edit", GeofenceLive.Index, :edit
      live "/servers/:server_id/live-map", LiveMapLive, :show
      live "/servers/:server_id/replay", ReplayLive, :show
      live "/servers/:server_id/attention", AttentionLive, :index
      live "/servers/:server_id/tickets", TicketLive.Index, :index
      live "/servers/:server_id/tickets/settings", TicketLive.Settings, :edit
      live "/servers/:server_id/tickets/setup", TicketLive.Setup, :new
      live "/servers/:server_id/tickets/metrics", TicketLive.Metrics, :index
      live "/servers/:server_id/tickets/:id", TicketLive.Show, :show
      live "/servers/:server_id/seasons", SeasonLive.Index, :index
      live "/servers/:server_id/achievements", AchievementLive, :index
      live "/servers/:server_id/achievements/new", AchievementLive, :new
      live "/servers/:server_id/achievements/:id/edit", AchievementLive, :edit

      live "/rules", RuleLive.Index, :index
      live "/rules/new", RuleLive.Form, :new
      live "/rules/simulate", RuleLive.Simulate, :index
      live "/rules/:id", RuleLive.Show, :show
      live "/rules/:id/edit", RuleLive.Form, :edit

      live "/vip-shop", VipShopLive.Packages, :index
      live "/vip-shop/packages/new", VipShopLive.Packages, :new
      live "/vip-shop/packages/:id/edit", VipShopLive.Packages, :edit
      live "/vip-shop/purchases", VipShopLive.Purchases, :index
      live "/vip-shop/purchases/grant", VipShopLive.Purchases, :grant
      live "/vip-shop/coupons", VipShopLive.Coupons, :index
      live "/vip-shop/coupons/new", VipShopLive.Coupons, :new
      live "/vip-shop/coupons/:id/edit", VipShopLive.Coupons, :edit
      live "/vip-shop/settings", VipShopLive.Settings, :page
      live "/vip-shop/settings/:section", VipShopLive.Settings, :section

      live "/discord", DiscordLive.Index, :index
      live "/discord/new", DiscordLive.Index, :new
      live "/discord/:id/edit", DiscordLive.Index, :edit

      live "/feed", FeedLive, :index
      live "/leaderboard", LeaderboardLive, :index
      live "/attention", AttentionLive, :index
      live "/tickets", TicketLive.Index, :index
      live "/tickets/metrics", TicketLive.Metrics, :index
      live "/tickets/settings", TicketLive.Settings, :edit
      live "/tickets/setup", TicketLive.Setup, :new
      live "/tickets/:id", TicketLive.Show, :show
      live "/achievements", AchievementLive, :index
      live "/balance", BalanceLive.Index, :index
      live "/geofences", GeofenceLive.All, :index
      live "/seasons", SeasonLive.Index, :index
      live "/seasons/new", SeasonLive.Index, :new
      live "/seasons/:id", SeasonLive.Show, :show
      live "/seasons/:id/edit", SeasonLive.Show, :edit
      live "/matches", MatchLive.Index, :index
      live "/executions", ExecutionLive.Index, :index
      live "/inbox", InboxLive, :index
      live "/players", PlayerLive.Index, :index
      live "/players/:player_id", PlayerLive.Show, :show
      live "/settings", SettingsLive, :index
      live "/metrics", MetricsLive, :index

      live "/users", UserLive.Index, :index
      live "/users/new", UserLive.Index, :new
      live "/users/:id/edit", UserLive.Index, :edit

      live "/roles", RoleLive.Index, :index
      live "/roles/new", RoleLive.Index, :new
      live "/roles/:id/edit", RoleLive.Index, :edit
    end
  end

  # Enable LiveDashboard in development
  if Application.compile_env(:hll_conditional_actions, :dev_routes) do
    import Phoenix.LiveDashboard.Router

    scope "/dev" do
      pipe_through :browser

      live_dashboard "/dashboard", metrics: HllConditionalActionsWeb.Telemetry
    end
  end
end
