###########################
##   Certificate Setup   ##
###########################

resource "google_project_service" "cert_manager_api" {
  project = var.project_id
  service = "certificatemanager.googleapis.com"

  timeouts {
    create = "30m"
    update = "40m"
  }

  disable_on_destroy = false
  # disable_dependent_services = true
}

resource "time_sleep" "wait_30_seconds_cert" {
  depends_on = [google_project_service.cert_manager_api]

  create_duration = "30s"
}

# Only the domain's authorization is used: it covers the wildcard. The others
# are kept because deleting them while the certificate is replaced creates a
# Terraform cycle when upgrading from 3.0.
# TODO: remove them in the next major version.
resource "google_certificate_manager_dns_authorization" "default" {
  for_each   = local.domains
  project    = var.project_id
  name       = "${var.name_prefix}-${each.key}-dns-auth"
  domain     = each.value
  depends_on = [time_sleep.wait_30_seconds_cert]
}

# The wildcard covers every branch and www, so changing them doesn't replace
# the certificate. Certificate Manager can't delete a certificate while the map
# entry uses it, so a replacement must create the new one first.
resource "google_certificate_manager_certificate" "default" {
  project = var.project_id
  name    = "${var.name_prefix}-wildcard-cert"

  managed {
    domains            = [local.domain_name, "*.${local.domain_name}"]
    dns_authorizations = [google_certificate_manager_dns_authorization.default[var.default_branch_name].id]
  }

  lifecycle {
    create_before_destroy = true
  }
}

resource "google_certificate_manager_certificate_map" "default" {
  project    = var.project_id
  name       = "${var.name_prefix}-website-cert-map"
  depends_on = [time_sleep.wait_30_seconds_cert]
}

resource "google_certificate_manager_certificate_map_entry" "default" {
  project      = var.project_id
  name         = "${var.name_prefix}-cert-map-entry"
  matcher      = "PRIMARY"
  map          = google_certificate_manager_certificate_map.default.name
  certificates = [google_certificate_manager_certificate.default.id]
}

#####################
##  Network Setup  ##
#####################

resource "google_compute_global_address" "default" {
  project = var.project_id
  name    = "${var.name_prefix}-website-ip"
}

resource "google_compute_backend_bucket" "backends" {
  for_each    = var.branches
  project     = var.project_id
  name        = "${var.name_prefix}-${each.key}-backend"
  bucket_name = google_storage_bucket.website_bucket[each.key].name
  enable_cdn  = var.enable_cdn
}

resource "google_compute_url_map" "default" {
  project = var.project_id
  name    = "${var.name_prefix}-https-lb"

  default_service = google_compute_backend_bucket.backends[var.default_branch_name].id

  dynamic "host_rule" {
    for_each = var.branches
    content {
      hosts        = [local.domains[host_rule.value]]
      path_matcher = "${host_rule.value}-matcher"
    }
  }

  dynamic "host_rule" {
    for_each = var.enable_www_redirect ? [1] : []
    content {
      hosts        = [local.domains.www]
      path_matcher = "www-redirect"
    }
  }

  dynamic "path_matcher" {
    for_each = var.branches
    content {
      name            = "${path_matcher.value}-matcher"
      default_service = google_compute_backend_bucket.backends[path_matcher.value].id

      dynamic "path_rule" {
        for_each = try({ extra_backend = var.lb.extra_backends[path_matcher.value] }, {})
        content {
          paths   = ["/${path_rule.value.url_prefix}", "/${path_rule.value.url_prefix}/*"]
          service = path_rule.value.backend_id

          dynamic "route_action" {
            for_each = path_rule.value.strip_prefix ? [1] : []
            content {
              url_rewrite {
                path_prefix_rewrite = "/"
              }
            }
          }
        }
      }

      path_rule {
        paths   = ["/*"]
        service = google_compute_backend_bucket.backends[path_matcher.value].id
      }
    }
  }

  dynamic "path_matcher" {
    for_each = var.enable_www_redirect ? [1] : []
    content {
      name = "www-redirect"

      # Keeps the request's https scheme: https_redirect isn't allowed on a URL
      # map used by an HTTPS proxy.
      default_url_redirect {
        host_redirect          = local.domain_name
        strip_query            = false
        redirect_response_code = "MOVED_PERMANENTLY_DEFAULT"
      }
    }
  }
}

resource "google_compute_ssl_policy" "default" {
  project                   = var.project_id
  name                      = "${var.name_prefix}-ssl-policy"
  profile                   = "MODERN"
  min_tls_version           = "TLS_1_2"
  post_quantum_key_exchange = "ENABLED"
}

resource "google_compute_target_https_proxy" "default" {
  project         = var.project_id
  name            = "${var.name_prefix}-https-lb-proxy"
  url_map         = google_compute_url_map.default.id
  certificate_map = "//certificatemanager.googleapis.com/${google_certificate_manager_certificate_map.default.id}"
  ssl_policy      = google_compute_ssl_policy.default.id
}

resource "google_compute_global_forwarding_rule" "default" {
  project               = var.project_id
  name                  = "${var.name_prefix}-https-lb-forwarding-rule"
  ip_protocol           = "TCP"
  load_balancing_scheme = "EXTERNAL_MANAGED"
  port_range            = "443"
  target                = google_compute_target_https_proxy.default.id
  ip_address            = google_compute_global_address.default.id
}

##############################
##    Redirect Resources    ##
##############################

resource "google_compute_url_map" "http_redirect_url_map" {
  count   = var.enable_http_redirect ? 1 : 0
  project = var.project_id
  name    = "${var.name_prefix}-http-redirect-lb"

  default_url_redirect {
    https_redirect         = true
    strip_query            = false
    redirect_response_code = "MOVED_PERMANENTLY_DEFAULT"
  }
}

resource "google_compute_target_http_proxy" "http_redirect_proxy" {
  count   = var.enable_http_redirect ? 1 : 0
  project = var.project_id
  name    = "${var.name_prefix}-https-redirect-proxy"
  url_map = google_compute_url_map.http_redirect_url_map[0].id
}

resource "google_compute_global_forwarding_rule" "http_forwarding_rule" {
  count                 = var.enable_http_redirect ? 1 : 0
  project               = var.project_id
  name                  = "${var.name_prefix}-http-redirect-forwarding-rule"
  load_balancing_scheme = "EXTERNAL_MANAGED"
  target                = google_compute_target_http_proxy.http_redirect_proxy[0].id
  port_range            = "80"
  ip_protocol           = "TCP"
  ip_address            = google_compute_global_address.default.address
}
