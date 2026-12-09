package com.hartmann.e2e.support.environment

import com.hartmann.e2e.support.auth.ADMIN_PASSWORD_ENV
import java.net.HttpURLConnection
import java.net.URI
import java.time.Duration
import java.time.Instant

/**
 * Where the scenarios run: the local k3d cluster, already running - the Gradle task e2eUp brings it up before the
 * tests (infrastructure/kubernetes/scripts/start-k3d-stack.sh). The services, Postgres and Keycloak on their own
 * localhost ports (infrastructure/kubernetes/clusters/local/k3d.yaml), the shop's origin - Traefik, oauth2-proxy - on
 * SHOP_URL.
 *
 * The values come from the environment, which build.gradle.kts fills from example.env and .env unless it has them
 * already (CI sets its own). awaitReady() only waits until the cluster answers: e2eUp has waited for its rollout
 * already, but a scenario started from an IDE may come right after a restart.
 */
object E2eEnvironment {
    private val READY_TIMEOUT: Duration = Duration.ofMinutes(3)
    private const val REALM_PATH = "/realms/ecommerce"
    private const val LOCALHOST = "http://localhost"

    fun requiredEnv(name: String): String =
        System.getenv(name) ?: error("$name is not set - export it before running tests.")

    val stripeSecretKey: String = requiredEnv("STRIPE_SECRET_KEY")
    val stripePublishableKey: String = requiredEnv("STRIPE_PUBLISHABLE_KEY")
    val stripeWebhookSecret: String = requiredEnv("STRIPE_WEBHOOK_SECRET")

    // the database and its owner are fixed in the manifests (infrastructure/kubernetes/base), whatever .env says
    private const val POSTGRES_DB = "ecommerce"
    const val POSTGRES_USER = "ecommerce"
    val postgresUser: String = POSTGRES_USER
    val postgresPassword: String = requiredEnv("POSTGRES_PASSWORD")

    val orderServiceUrl: String = "$LOCALHOST:${requiredEnv("ORDER_SERVICE_PORT")}"
    val inventoryServiceUrl: String = "$LOCALHOST:${requiredEnv("INVENTORY_SERVICE_PORT")}"
    val paymentServiceUrl: String = "$LOCALHOST:${requiredEnv("PAYMENT_SERVICE_PORT")}"
    val shippingServiceUrl: String = "$LOCALHOST:${requiredEnv("SHIPPING_SERVICE_PORT")}"

    /** The shop's one origin, as the browser sees it: Traefik's routes to the services and oauth2-proxy. */
    val shopUrl: String = requiredEnv("SHOP_URL")

    // the address tokens are fetched through doesn't matter: Keycloak always writes its public URL (KC_HOSTNAME) into `iss`
    private val keycloakUrl: String = "$LOCALHOST:${requiredEnv("KEYCLOAK_PORT")}"
    val keycloakTokenUrl: String = "$keycloakUrl$REALM_PATH/protocol/openid-connect/token"

    val postgresJdbcUrl: String =
        "jdbc:postgresql://localhost:${requiredEnv("POSTGRES_PORT")}/$POSTGRES_DB"

    init {
        requiredEnv(ADMIN_PASSWORD_ENV)
    }

    private val ready: Boolean by lazy {
        val deadline = Instant.now().plus(READY_TIMEOUT)
        listOf(
            "$inventoryServiceUrl/health/readiness",
            "$orderServiceUrl/health/readiness",
            "$paymentServiceUrl/health/readiness",
            "$shippingServiceUrl/health/readiness",
            "$keycloakUrl$REALM_PATH/.well-known/openid-configuration",
        ).forEach { awaitOk(it, deadline) }
        true
    }

    fun awaitReady() {
        check(ready)
    }

    private fun awaitOk(url: String, deadline: Instant) {
        while (!answersOk(url)) {
            check(Instant.now().isBefore(deadline)) {
                "$url doesn't answer - is the cluster up? " +
                    "./gradlew e2eUp (infrastructure/kubernetes/scripts/start-k3d-stack.sh)"
            }
            Thread.sleep(POLL_INTERVAL_MILLIS)
        }
    }

    private fun answersOk(url: String): Boolean =
        try {
            val connection = URI.create(url).toURL().openConnection() as HttpURLConnection
            connection.connectTimeout = CONNECT_TIMEOUT_MILLIS
            connection.readTimeout = CONNECT_TIMEOUT_MILLIS
            connection.responseCode == HttpURLConnection.HTTP_OK
        } catch (_: java.io.IOException) {
            false
        }

    private const val POLL_INTERVAL_MILLIS = 2000L
    private const val CONNECT_TIMEOUT_MILLIS = 2000
}
