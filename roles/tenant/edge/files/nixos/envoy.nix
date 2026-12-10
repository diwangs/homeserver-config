# The Envoy configuration of the edge, as plain data: no pkgs, no derivations, so the
# offline tests can evaluate it (and validate it with an envoy binary) without building
# the system. configuration.nix hands it to services.envoy.settings.
{
  lib,
  # templates/site.nix.j2: hostnames, origins' ULAs, the staging toggle.
  site,
  # The SDS file naming the wildcard certificate (a store path written by configuration.nix).
  sdsPath,
  # Read by CrowdSec (nginx "combined" format, so the hub's nginx parsers apply).
  accessLogPath,
  # The CrowdSec ext_authz bouncer (envoy-proxy-bouncer), on loopback.
  bouncerPort,
}:

let
  mib = n: n * 1024 * 1024;
  seconds = n: "${toString n}s";

  # ── Per-site policy ──────────────────────────────────────────────────────────
  # Carried over from the BunkerWeb settings this replaces. idleTimeout is nginx's
  # proxy_read_timeout (time without a byte either way); there is no overall route
  # timeout, so long downloads, long-polls and websockets are bounded by it alone.
  # rate is the per-client sustained request rate (burst is twice that); maxBody null
  # means no limit at the edge. http1 = false makes TCP 443 HTTP/2-only for the site (see
  # httpsTcp); HTTP/3 is unaffected. Only for sites whose clients all speak HTTP/2:
  # HTTP/1.1-only clients (OkHttp websockets, aiohttp, node:https, Synapse federation,
  # Android's HttpURLConnection) can't connect at all.
  baseMethods = [
    "GET"
    "POST"
    "HEAD"
    "PUT"
    "DELETE"
    "OPTIONS"
  ];
  sites = {
    # Client-server and federation API. tuwunel's max_request_size is 20 MB; /sync
    # long-polls for up to 30 s by default.
    matrix = {
      host = site.matrixHostName;
      upstream = site.matrixUpstream;
      port = 80;
      methods = baseMethods;
      maxBody = mib 20;
      rate = 20;
      idleTimeout = 120;
      websockets = false;
    };

    # Hermes dashboard (via hermes-gateway's nginx). Websockets, long-lived sessions.
    hermes = {
      host = site.hermesHostName;
      upstream = site.hermesUpstream;
      port = 80;
      methods = baseMethods ++ [ "PATCH" ];
      maxBody = mib 20;
      rate = 20;
      idleTimeout = 3600;
      websockets = true;
    };

    # Seafile: seahub on /, the file server on /seafhttp. No upload limit. Sync clients
    # burst block checks and PUTs in parallel, hence the high rate. File transfers skip
    # the WAF (it cannot usefully inspect encrypted blocks) and are streamed: Envoy does
    # not buffer bodies unless a filter asks it to. X-Forwarded-Protocol is stripped:
    # seahub's gunicorn rejects it next to X-Forwarded-Proto ("Contradictory scheme
    # headers"); Envoy never sends it, but a client could.
    seafile = {
      host = site.seafileHostName;
      upstream = site.seafileUpstream;
      port = 80;
      # SeaDrive (libcurl with nghttp2), SeaDrive GUI (Qt 6), browsers and the Android
      # app's OkHttp calls speak HTTP/2. Watch the Android app's Dalvik/HttpURLConnection
      # requests (HTTP/1.1 only, e.g. some downloads) after this change.
      http1 = false;
      methods = baseMethods ++ [ "PATCH" ];
      maxBody = null;
      rate = 200;
      idleTimeout = 1200;
      websockets = false;
      stripRequestHeaders = [ "x-forwarded-protocol" ];
      wafBypassPrefixes = [ "/seafhttp" ];
      # The Seafile Sync Obsidian plugin with "Use fetch" calls Seafile from Obsidian's
      # web view, so each request needs a CORS preflight, which seahub (403) and the file
      # server (400, which CrowdSec counts) both refuse. Without "Use fetch", Obsidian on
      # Android sends the plugin's requests through Android's HttpURLConnection, which is
      # HTTP/1.1-only and so cannot reach this HTTP/2-only site. http://localhost is
      # Obsidian's origin on Android (Capacitor). No credentials: the plugin sends its
      # token in Authorization, and no cookie is ever sent cross-origin.
      cors = {
        origins = [ "http://localhost" ];
        headers = [
          "authorization"
          "content-type"
          "seafile-repo-token"
          "x-seafile-otp"
        ];
      };
    };

    # Radicale (CalDAV/CardDAV): WebDAV methods, small bodies. 401s are routine (clients
    # probe unauthenticated first) and are not counted as bad behavior.
    dav = {
      host = site.davHostName;
      upstream = site.davUpstream;
      port = 80;
      # Evolution (libsoup 3), DAVx5 (OkHttp) and browsers speak HTTP/2.
      http1 = false;
      methods = baseMethods ++ [
        "PROPFIND"
        "PROPPATCH"
        "REPORT"
        "MKCOL"
        "MKCALENDAR"
        "COPY"
        "MOVE"
      ];
      maxBody = mib 50;
      rate = 30;
      idleTimeout = 60;
      websockets = false;
    };

    # Home Assistant, on its backend ULA and HA's own port (dmz -> backend forwarding).
    # HA trusts X-Forwarded-For from this guest only, so its login ban sees the real
    # client. One websocket (/api/websocket) held open for hours. Backup uploads (up to
    # 1 GB) are not buffered for the WAF. The companion apps' webhooks burst when an app
    # flushes its queue, so they get their own limit; each webhook id is an unguessable
    # secret checked by HA itself. So do the frontend's static files: its service worker
    # precaches every chunk at once on install (~1,200 files in sw-modern.js), on top of
    # the page's own loads. Envoy rejects over the burst (429) where nginx's limit_req
    # queued, and one rejected chunk keeps the frontend from starting (no /auth/token, no
    # websocket) and fails the install, which then repeats on every load. They are
    # content-hashed files, cheap to serve.
    hass = {
      host = site.hassHostName;
      upstream = site.hassUpstream;
      port = 8123;
      methods = baseMethods ++ [ "PATCH" ];
      maxBody = 1024 * mib 1;
      rate = 50;
      idleTimeout = 3600;
      websockets = true;
      permissionsPolicy = hassPermissionsPolicy;
      rateOverrides = [
        {
          prefix = "/api/webhook/";
          rate = 200;
        }
      ]
      ++
        map
          (prefix: {
            inherit prefix;
            rate = 1000;
          })
          [
            "/frontend_latest/"
            "/frontend_es5/"
            "/static/"
            "/local/"
          ];
      noBodyInspectionPrefixes = [ "/api/backup/upload" ];
    };
  };

  # ── Permissions-Policy ───────────────────────────────────────────────────────
  # BunkerWeb's default (1.6.17) denied every feature with `=()`; that stays the
  # default here. Home Assistant needs a few for itself: Chromium enforces the header,
  # and with autoplay denied the camera card's go2rtc player never starts its <video>
  # (media-playback-while-not-visible denied also leaves play() pending), and with the
  # microphone denied there is no two-way audio.
  hassAllowSelf = [
    "autoplay"
    "fullscreen"
    "media-playback-while-not-visible"
    "microphone"
    "picture-in-picture"
  ];
  deniedFeatures = [
    "accelerometer"
    "ambient-light-sensor"
    "aria-notify"
    "attribution-reporting"
    "bluetooth"
    "browsing-topics"
    "camera"
    "captured-surface-control"
    "ch-device-memory"
    "ch-downlink"
    "ch-dpr"
    "ch-ect"
    "ch-prefers-color-scheme"
    "ch-prefers-reduced-motion"
    "ch-prefers-reduced-transparency"
    "ch-rtt"
    "ch-save-data"
    "ch-ua-arch"
    "ch-ua-bitness"
    "ch-ua-form-factors"
    "ch-ua-full-version-list"
    "ch-ua-full-version"
    "ch-ua-high-entropy-values"
    "ch-ua-mobile"
    "ch-ua-model"
    "ch-ua-platform-version"
    "ch-ua-platform"
    "ch-ua-wow64"
    "ch-ua"
    "ch-viewport-height"
    "ch-viewport-width"
    "ch-width"
    "compute-pressure"
    "cross-origin-isolated"
    "deferred-fetch-minimal"
    "deferred-fetch"
    "device-attributes"
    "digital-credentials-create"
    "digital-credentials-get"
    "display-capture"
    "encrypted-media"
    "execution-while-not-rendered"
    "execution-while-out-of-viewport"
    "focus-without-user-activation"
    "gamepad"
    "geolocation"
    "gyroscope"
    "haptics"
    "hid"
    "identity-credentials-get"
    "idle-detection"
    "interest-cohort"
    "keyboard-map"
    "language-detector"
    "language-model"
    "local-fonts"
    "local-network-access"
    "local-network"
    "loopback-network"
    "magnetometer"
    "manual-text"
    "midi"
    "on-device-speech-recognition"
    "otp-credentials"
    "payment"
    "private-state-token-issuance"
    "private-state-token-redemption"
    "proofreader"
    "publickey-credentials-create"
    "publickey-credentials-get"
    "publickey-credentials-remote-client-data-json"
    "rewriter"
    "screen-wake-lock"
    "serial"
    "speaker-selection"
    "storage-access"
    "summarizer"
    "tools"
    "translator"
    "unbounded-element"
    "unload"
    "usb"
    "vertical-scroll"
    "web-app-installation"
    "web-share"
    "webnn"
    "window-management"
    "writer"
    "xr-spatial-tracking"
  ];
  # The default (everything denied) in BunkerWeb's order, so headers diff cleanly against
  # its baseline. Same set as hassAllowSelf ++ deniedFeatures (tests check it).
  allFeaturesInOrder = [
    "accelerometer"
    "ambient-light-sensor"
    "aria-notify"
    "attribution-reporting"
    "autoplay"
    "bluetooth"
    "browsing-topics"
    "camera"
    "captured-surface-control"
    "ch-device-memory"
    "ch-downlink"
    "ch-dpr"
    "ch-ect"
    "ch-prefers-color-scheme"
    "ch-prefers-reduced-motion"
    "ch-prefers-reduced-transparency"
    "ch-rtt"
    "ch-save-data"
    "ch-ua-arch"
    "ch-ua-bitness"
    "ch-ua-form-factors"
    "ch-ua-full-version-list"
    "ch-ua-full-version"
    "ch-ua-high-entropy-values"
    "ch-ua-mobile"
    "ch-ua-model"
    "ch-ua-platform-version"
    "ch-ua-platform"
    "ch-ua-wow64"
    "ch-ua"
    "ch-viewport-height"
    "ch-viewport-width"
    "ch-width"
    "compute-pressure"
    "cross-origin-isolated"
    "deferred-fetch-minimal"
    "deferred-fetch"
    "device-attributes"
    "digital-credentials-create"
    "digital-credentials-get"
    "display-capture"
    "encrypted-media"
    "execution-while-not-rendered"
    "execution-while-out-of-viewport"
    "focus-without-user-activation"
    "fullscreen"
    "gamepad"
    "geolocation"
    "gyroscope"
    "haptics"
    "hid"
    "identity-credentials-get"
    "idle-detection"
    "interest-cohort"
    "keyboard-map"
    "language-detector"
    "language-model"
    "local-fonts"
    "local-network-access"
    "local-network"
    "loopback-network"
    "magnetometer"
    "manual-text"
    "media-playback-while-not-visible"
    "microphone"
    "midi"
    "on-device-speech-recognition"
    "otp-credentials"
    "payment"
    "picture-in-picture"
    "private-state-token-issuance"
    "private-state-token-redemption"
    "proofreader"
    "publickey-credentials-create"
    "publickey-credentials-get"
    "publickey-credentials-remote-client-data-json"
    "rewriter"
    "screen-wake-lock"
    "serial"
    "speaker-selection"
    "storage-access"
    "summarizer"
    "tools"
    "translator"
    "unbounded-element"
    "unload"
    "usb"
    "vertical-scroll"
    "web-app-installation"
    "web-share"
    "webnn"
    "window-management"
    "writer"
    "xr-spatial-tracking"
  ];
  policy = allow: deny: lib.concatStringsSep ", " (map (f: "${f}=(self)") allow ++ map (f: "${f}=()") deny);
  defaultPermissionsPolicy = policy [ ] allFeaturesInOrder;
  hassPermissionsPolicy = policy hassAllowSelf deniedFeatures;

  # ── Building blocks ──────────────────────────────────────────────────────────
  socketAddress = address: port: {
    socket_address = {
      inherit address;
      port_value = port;
    };
  };

  staticCluster =
    {
      name,
      address,
      port,
      http2 ? false,
    }:
    {
      inherit name;
      type = "STATIC";
      connect_timeout = "5s";
      load_assignment = {
        cluster_name = name;
        endpoints = [ { lb_endpoints = [ { endpoint.address = socketAddress address port; } ]; } ];
      };
    }
    // lib.optionalAttrs http2 {
      typed_extension_protocol_options."envoy.extensions.upstreams.http.v3.HttpProtocolOptions" = {
        "@type" = "type.googleapis.com/envoy.extensions.upstreams.http.v3.HttpProtocolOptions";
        explicit_http_config.http2_protocol_options = { };
      };
    };

  # TLS 1.3 only, hybrid post-quantum key exchange with a P-384 fallback, one wildcard
  # certificate delivered by file-based SDS (reloaded when the certificate directory sees
  # a move; see security.acme postRun in configuration.nix).
  commonTlsContext = alpn: {
    tls_params = {
      tls_minimum_protocol_version = "TLSv1_3";
      tls_maximum_protocol_version = "TLSv1_3";
      ecdh_curves = [
        "X25519MLKEM768"
        "P-384"
      ];
    };
    alpn_protocols = alpn;
    tls_certificate_sds_secret_configs = [
      {
        name = "wildcard";
        sds_config = {
          path_config_source.path = sdsPath;
          resource_api_version = "V3";
        };
      }
    ];
  };

  # nginx "combined": what crowdsecurity/nginx-logs parses.
  accessLog = {
    name = "envoy.access_loggers.file";
    typed_config = {
      "@type" = "type.googleapis.com/envoy.extensions.access_loggers.file.v3.FileAccessLog";
      path = accessLogPath;
      log_format.text_format_source.inline_string = lib.concatStrings [
        "%DOWNSTREAM_REMOTE_ADDRESS_WITHOUT_PORT% - - [%START_TIME(%d/%b/%Y:%H:%M:%S %z)%] "
        "\"%REQ(:METHOD)% %REQ(X-ENVOY-ORIGINAL-PATH?:PATH)% %PROTOCOL%\" "
        "%RESPONSE_CODE% %BYTES_SENT% \"%REQ(REFERER)%\" \"%REQ(USER-AGENT)%\"\n"
      ];
    };
  };

  # Per-client token bucket: a wildcard descriptor keyed on the client address (the
  # connection's peer: use_remote_address, no trusted hops). The filter-wide bucket is
  # effectively unlimited; only the per-address ones bite. Exceeding it answers 429.
  rateLimit = name: rate: {
    "@type" = "type.googleapis.com/envoy.extensions.filters.http.local_ratelimit.v3.LocalRateLimit";
    stat_prefix = "ratelimit_${name}";
    token_bucket = {
      max_tokens = 1000000;
      tokens_per_fill = 1000000;
      fill_interval = "1s";
    };
    filter_enabled = {
      runtime_key = "ratelimit_enabled";
      default_value = {
        numerator = 100;
        denominator = "HUNDRED";
      };
    };
    filter_enforced = {
      runtime_key = "ratelimit_enforced";
      default_value = {
        numerator = 100;
        denominator = "HUNDRED";
      };
    };
    rate_limits = [ { actions = [ { remote_address = { }; } ]; } ];
    descriptors = [
      {
        entries = [ { key = "remote_address"; } ];
        token_bucket = {
          max_tokens = 2 * rate;
          tokens_per_fill = rate;
          fill_interval = "1s";
        };
      }
    ];
    max_dynamic_descriptors = 20000;
  };

  # Request bodies over the site's limit are refused (413) on Content-Length. Chunked
  # uploads have none and fall through to the origin's own limit. Without the header,
  # get() returns no value at all (not nil), and tonumber() with no argument raises
  # (Envoy logs the error and lets the request through), hence the `or ""`.
  maxBodyLua = limit: ''
    function envoy_on_request(handle)
      local length = tonumber(handle:headers():get("content-length") or "")
      if length ~= nil and length > ${toString limit} then
        handle:respond({[":status"] = "413"}, "Request body too large")
      end
    end
  '';

  # WebSockets over HTTP/2 and HTTP/3 (extended CONNECT, RFC 8441/9220) carry no
  # Sec-WebSocket-Key: those RFCs drop it. Envoy forwards them to the HTTP/1.1 origins as
  # an ordinary Upgrade, whose handshake needs one (HA's aiohttp and Hermes' uvicorn answer
  # 400 without it). So an upgrade that arrives without a key gets a fixed, well-formed one,
  # and the Sec-WebSocket-Accept the origin derives from it is dropped from the answer: an
  # HTTP/2 or HTTP/3 client neither expects nor checks it. HTTP/1.1 clients send their own
  # key (and check the accept), so they are left alone.
  websocketKeyLua = ''
    -- 16 fixed bytes, base64; any well-formed key will do on the edge -> origin hop.
    local KEY = "0RCdPmA+apQFg2aLBW7phw=="
    -- What an origin answers for KEY: base64(sha1(KEY .. the RFC 6455 GUID)).
    local ACCEPT = "rFv6HTnF+/ie3T/Y5yyve02UpzE="

    function envoy_on_request(handle)
      local headers = handle:headers()
      local upgrade = headers:get("upgrade")
      if upgrade ~= nil and string.lower(upgrade) == "websocket"
          and headers:get("sec-websocket-key") == nil then
        headers:add("sec-websocket-key", KEY)
      end
    end

    function envoy_on_response(handle)
      if handle:headers():get("sec-websocket-accept") == ACCEPT then
        handle:headers():remove("sec-websocket-accept")
      end
    end
  '';

  luaPerRoute = name: s: {
    "@type" = "type.googleapis.com/envoy.extensions.filters.http.lua.v3.LuaPerRoute";
  }
  // (if s.maxBody == null then { disabled = true; } else { name = "maxbody_${name}"; });

  # Whether the site still accepts HTTP/1.1 on TCP 443 (the default).
  http1 = s: s.http1 or true;

  methodRegex = methods: "^(${lib.concatStringsSep "|" methods})$";

  routeAction = name: s: {
    cluster = "origin_${name}";
    timeout = "0s";
    idle_timeout = seconds s.idleTimeout;
  }
  // lib.optionalAttrs (!s.websockets) {
    upgrade_configs = [
      {
        upgrade_type = "websocket";
        enabled = false;
      }
    ];
  };

  # Routes for one site: special prefixes first, then everything else; requests with a
  # method outside the site's list end at the catch-all 405.
  siteRoutes =
    name: s:
    let
      methodMatch = [
        {
          name = ":method";
          string_match.safe_regex.regex = methodRegex s.methods;
        }
      ];
      route =
        prefix: extra:
        {
          match = {
            inherit prefix;
            headers = methodMatch;
          };
          route = routeAction name s;
        }
        // extra;
      perFilter = attrs: { typed_per_filter_config = attrs; };
    in
    map (p: route p (perFilter { "envoy.filters.http.ext_authz" = extAuthzDisabled; })) (
      s.wafBypassPrefixes or [ ]
    )
    ++ map (
      p:
      route p (perFilter {
        "envoy.filters.http.ext_authz" = extAuthzNoBody;
      })
    ) (s.noBodyInspectionPrefixes or [ ])
    ++ map (
      o:
      route o.prefix (perFilter {
        "envoy.filters.http.local_ratelimit" = rateLimit "${name}_${lib.strings.sanitizeDerivationName o.prefix}" o.rate;
      })
    ) (s.rateOverrides or [ ])
    ++ [
      (route "/" { })
      {
        match.prefix = "/";
        direct_response.status = 405;
      }
    ];

  # Envoy answers a matching preflight itself (it never reaches the origin) and sets
  # Access-Control-Allow-Origin on the actual responses, replacing an origin's own.
  corsPolicy = s: {
    "@type" = "type.googleapis.com/envoy.extensions.filters.http.cors.v3.CorsPolicy";
    allow_origin_string_match = map (o: { exact = o; }) s.cors.origins;
    allow_methods = lib.concatStringsSep ", " s.methods;
    allow_headers = lib.concatStringsSep ", " s.cors.headers;
    allow_credentials = false;
    max_age = "86400";
  };

  extAuthzDisabled = {
    "@type" = "type.googleapis.com/envoy.extensions.filters.http.ext_authz.v3.ExtAuthzPerRoute";
    disabled = true;
  };
  extAuthzNoBody = {
    "@type" = "type.googleapis.com/envoy.extensions.filters.http.ext_authz.v3.ExtAuthzPerRoute";
    check_settings.disable_request_body_buffering = true;
  };

  # Defaults BunkerWeb added to every response. Added only when the origin set none, except
  # Permissions-Policy, which is the edge's call (Home Assistant's differs).
  securityHeaders = s: [
    {
      header = {
        key = "strict-transport-security";
        value = "max-age=63072000; includeSubDomains; preload";
      };
      append_action = "ADD_IF_ABSENT";
    }
    {
      header = {
        key = "x-content-type-options";
        value = "nosniff";
      };
      append_action = "ADD_IF_ABSENT";
    }
    {
      header = {
        key = "x-frame-options";
        value = "SAMEORIGIN";
      };
      append_action = "ADD_IF_ABSENT";
    }
    {
      header = {
        key = "referrer-policy";
        value = "strict-origin-when-cross-origin";
      };
      append_action = "ADD_IF_ABSENT";
    }
    {
      header = {
        key = "x-dns-prefetch-control";
        value = "off";
      };
      append_action = "ADD_IF_ABSENT";
    }
    {
      header = {
        key = "content-security-policy";
        value = "object-src 'none'; form-action 'self'; frame-ancestors 'self';";
      };
      append_action = "ADD_IF_ABSENT";
    }
    {
      header = {
        key = "permissions-policy";
        value = s.permissionsPolicy or defaultPermissionsPolicy;
      };
      append_action = "OVERWRITE_IF_EXISTS_OR_ADD";
    }
    # Advertise HTTP/3 to TCP clients (first visits find it through the DNS HTTPS record).
    {
      header = {
        key = "alt-svc";
        value = "h3=\":443\"; ma=86400";
      };
      append_action = "OVERWRITE_IF_EXISTS_OR_ADD";
    }
  ];

  virtualHost = name: s: {
    inherit name;
    domains = [
      s.host
      "${s.host}:443"
    ];
    routes = siteRoutes name s;
    request_headers_to_add = [
      {
        header = {
          key = "x-real-ip";
          value = "%DOWNSTREAM_REMOTE_ADDRESS_WITHOUT_PORT%";
        };
        append_action = "OVERWRITE_IF_EXISTS_OR_ADD";
      }
    ];
    request_headers_to_remove = s.stripRequestHeaders or [ ];
    response_headers_to_add = securityHeaders s;
    response_headers_to_remove = [
      "server"
      "x-powered-by"
    ];
    typed_per_filter_config = {
      "envoy.filters.http.local_ratelimit" = rateLimit name s.rate;
      "envoy.filters.http.lua" = luaPerRoute name s;
    }
    // lib.optionalAttrs (s ? cors) { "envoy.filters.http.cors" = corsPolicy s; };
  };

  # Any other authority on a connection: 421, so a client reusing a TCP connection for
  # another name retries on its own connection (replaces BunkerWeb's $reject_misdirected_tcp).
  misdirected = {
    name = "misdirected";
    domains = [ "*" ];
    routes = [
      {
        match.prefix = "/";
        direct_response.status = 421;
      }
    ];
  };

  httpFilters = [
    {
      name = "envoy.filters.http.local_ratelimit";
      typed_config = {
        "@type" = "type.googleapis.com/envoy.extensions.filters.http.local_ratelimit.v3.LocalRateLimit";
        stat_prefix = "ratelimit";
      };
    }
    # CORS for sites with a `cors` policy (corsPolicy); a no-op elsewhere. After the rate
    # limit, so preflights still count; before Lua and ext_authz, since a preflight is
    # answered here and never reaches the origin.
    {
      name = "envoy.filters.http.cors";
      typed_config."@type" = "type.googleapis.com/envoy.extensions.filters.http.cors.v3.Cors";
    }
    {
      name = "envoy.filters.http.lua";
      typed_config = {
        "@type" = "type.googleapis.com/envoy.extensions.filters.http.lua.v3.Lua";
        source_codes = lib.mapAttrs' (
          name: s: lib.nameValuePair "maxbody_${name}" { inline_string = maxBodyLua s.maxBody; }
        ) (lib.filterAttrs (_: s: s.maxBody != null) sites);
      };
    }
    # CrowdSec: LAPI decisions and the AppSec WAF, through envoy-proxy-bouncer. Fail closed:
    # if the bouncer is down, requests get 503 rather than skipping the checks. Bodies are
    # sent to AppSec up to 1 MiB; a longer body is sent truncated rather than refused.
    {
      name = "envoy.filters.http.ext_authz";
      typed_config = {
        "@type" = "type.googleapis.com/envoy.extensions.filters.http.ext_authz.v3.ExtAuthz";
        grpc_service = {
          envoy_grpc.cluster_name = "crowdsec_bouncer";
          timeout = "6s";
        };
        transport_api_version = "V3";
        failure_mode_allow = false;
        status_on_error.code = "ServiceUnavailable";
        with_request_body = {
          max_request_bytes = mib 1;
          allow_partial_message = true;
          pack_as_bytes = true;
        };
      };
    }
    # Supplies the Sec-WebSocket-Key that HTTP/2 and HTTP/3 websockets lack (websocketKeyLua).
    # After ext_authz, so CrowdSec sees the request as the client sent it.
    {
      name = "websocket_key";
      typed_config = {
        "@type" = "type.googleapis.com/envoy.extensions.filters.http.lua.v3.Lua";
        default_source_code.inline_string = websocketKeyLua;
      };
    }
    {
      name = "envoy.filters.http.router";
      typed_config = {
        "@type" = "type.googleapis.com/envoy.extensions.filters.http.router.v3.Router";
        suppress_envoy_headers = true;
      };
    }
  ];

  httpConnectionManager =
    {
      statPrefix,
      virtualHosts,
      extra ? { },
    }:
    {
      name = "envoy.filters.network.http_connection_manager";
      typed_config = {
        "@type" =
          "type.googleapis.com/envoy.extensions.filters.network.http_connection_manager.v3.HttpConnectionManager";
        stat_prefix = statPrefix;
        codec_type = "AUTO";
        # The edge is the first hop: the client is the connection's peer (IPv4 clients
        # arrive through the router's Jool NAT64 as 64:ff9b::<IPv4>, one per client).
        use_remote_address = true;
        xff_num_trusted_hops = 0;
        server_header_transformation = "PASS_THROUGH";
        normalize_path = true;
        request_headers_timeout = "10s";
        upgrade_configs = [ { upgrade_type = "websocket"; } ];
        access_log = [ accessLog ];
        route_config = {
          name = statPrefix;
          virtual_hosts = virtualHosts ++ [ misdirected ];
        };
        http_filters = httpFilters;
      }
      // extra;
    };

  # ── Listeners ────────────────────────────────────────────────────────────────
  # TCP 443: one filter chain per site, chosen by SNI, serving only that site; any other
  # authority on the connection gets 421. No default chain, so an unknown or missing SNI
  # gets no certificate and no page (BunkerWeb's DISABLE_DEFAULT_SERVER).
  httpsTcp = {
    name = "https_tcp";
    address = socketAddress "::" 443;
    listener_filters = [
      {
        name = "envoy.filters.listener.tls_inspector";
        typed_config."@type" = "type.googleapis.com/envoy.extensions.filters.listener.tls_inspector.v3.TlsInspector";
      }
    ];
    # A site with http1 = false needs "h2" in the ClientHello's ALPN: a client that offers
    # only http/1.1, or no ALPN, matches no chain and the connection is closed before the
    # handshake, like an unknown SNI (counted as listener.[::]_443.no_filter_chain_match,
    # never in the access log). It advertises only h2, and its codec is HTTP/2-only, so
    # nothing on that chain can fall back to HTTP/1.1.
    filter_chains = lib.mapAttrsToList (name: s: {
      filter_chain_match = {
        server_names = [ s.host ];
      }
      // lib.optionalAttrs (!http1 s) { application_protocols = [ "h2" ]; };
      transport_socket = {
        name = "envoy.transport_sockets.tls";
        typed_config = {
          "@type" = "type.googleapis.com/envoy.extensions.transport_sockets.tls.v3.DownstreamTlsContext";
          common_tls_context = commonTlsContext (
            if http1 s then
              [
                "h2"
                "http/1.1"
              ]
            else
              [ "h2" ]
          );
        };
      };
      filters = [
        (httpConnectionManager {
          statPrefix = "https_${name}";
          virtualHosts = [ (virtualHost name s) ];
          # WebSockets over HTTP/2 (RFC 8441 extended CONNECT). Browsers use it only on an
          # HTTP/2 connection they already hold; otherwise they still open a separate
          # HTTP/1.1 connection. Envoy treats the CONNECT as a websocket upgrade (the
          # routes' websocket toggles apply) and sends the origin an HTTP/1.1 Upgrade,
          # with the Sec-WebSocket-Key the websocket_key filter supplies.
          extra = {
            http2_protocol_options.allow_connect = true;
          }
          // lib.optionalAttrs (!http1 s) { codec_type = "HTTP2"; };
        })
      ];
    }) sites;
  };

  # UDP 443 (HTTP/3): one chain serving every site by authority, so a browser may
  # coalesce the *.us names onto one QUIC connection (as BunkerWeb exempted h3 from the
  # SNI/authority check).
  httpsQuic = {
    name = "https_quic";
    address.socket_address = {
      address = "::";
      port_value = 443;
      protocol = "UDP";
    };
    udp_listener_config = {
      quic_options = { };
      downstream_socket_config.prefer_gro = true;
    };
    filter_chains = [
      {
        transport_socket = {
          name = "envoy.transport_sockets.quic";
          typed_config = {
            "@type" = "type.googleapis.com/envoy.extensions.transport_sockets.quic.v3.QuicDownstreamTransport";
            downstream_tls_context.common_tls_context = commonTlsContext [ "h3" ];
          };
        };
        filters = [
          (httpConnectionManager {
            statPrefix = "https_quic";
            virtualHosts = lib.mapAttrsToList virtualHost sites;
            extra = {
              codec_type = "HTTP3";
              # WebSockets over HTTP/3 (RFC 9220). Safari 26 uses it. Chrome and Firefox don't
              # yet, so from an HTTP/3 page they open the WebSocket on a separate HTTP/1.1
              # connection. Envoy marks this field work-in-progress: outside its threat model
              # and security support, may change, and it logs a warning about it at startup.
              http3_protocol_options.allow_extended_connect = true;
            };
          })
        ];
      }
    ];
  };

  # Port 80 only while staging (public_https_only=false): a redirect, nothing else.
  httpRedirect = {
    name = "http_redirect";
    address = socketAddress "::" 80;
    filter_chains = [
      {
        filters = [
          {
            name = "envoy.filters.network.http_connection_manager";
            typed_config = {
              "@type" =
                "type.googleapis.com/envoy.extensions.filters.network.http_connection_manager.v3.HttpConnectionManager";
              stat_prefix = "http_redirect";
              use_remote_address = true;
              access_log = [ accessLog ];
              route_config.virtual_hosts = [
                {
                  name = "redirect";
                  domains = lib.mapAttrsToList (_: s: s.host) sites;
                  routes = [
                    {
                      match.prefix = "/";
                      redirect.https_redirect = true;
                    }
                  ];
                }
              ];
              http_filters = [
                {
                  name = "envoy.filters.http.router";
                  typed_config."@type" = "type.googleapis.com/envoy.extensions.filters.http.router.v3.Router";
                }
              ];
            };
          }
        ];
      }
    ];
  };

  # Frigate's IPv4 WebRTC media (the router's WAN IPv4:8555 through Jool, TCP only),
  # relayed at L4 to go2rtc on Frigate's dmz ULA: a kernel DNAT cannot cross into
  # go2rtc's IPv6 listener on another guest.
  webrtcRelay = {
    name = "webrtc_relay";
    address = socketAddress "::" 8555;
    filter_chains = [
      {
        filters = [
          {
            name = "envoy.filters.network.tcp_proxy";
            typed_config = {
              "@type" = "type.googleapis.com/envoy.extensions.filters.network.tcp_proxy.v3.TcpProxy";
              stat_prefix = "webrtc_relay";
              cluster = "frigate_webrtc";
              idle_timeout = "3600s";
            };
          }
        ];
      }
    ];
  };
in
{
  inherit sites;

  settings = {
    # Required by SDS (the certificate comes from a file-based secret source).
    node = {
      id = "edge";
      cluster = "edge";
    };

    admin.address = socketAddress "::1" 9901;

    # Disable the runtime overrides layer except the defaults; the rate-limit runtime keys
    # above then always take their default_value.
    layered_runtime.layers = [
      {
        name = "static";
        static_layer = { };
      }
    ];

    static_resources = {
      listeners = [
        httpsTcp
        httpsQuic
        webrtcRelay
      ]
      ++ lib.optional (!site.httpsOnly) httpRedirect;

      clusters =
        lib.mapAttrsToList (
          name: s:
          staticCluster {
            name = "origin_${name}";
            address = s.upstream;
            inherit (s) port;
          }
        ) sites
        ++ [
          (staticCluster {
            name = "crowdsec_bouncer";
            address = "127.0.0.1";
            port = bouncerPort;
            http2 = true;
          })
          (staticCluster {
            name = "frigate_webrtc";
            address = site.frigateWebrtcUpstream;
            port = 8555;
          })
        ];
    };
  };
}
