package com.hartmann.e2e.scenarios

import com.hartmann.e2e.support.api.response.util.assertProblem
import com.hartmann.e2e.support.api.inventory.InventoryApi
import com.hartmann.e2e.support.api.order.OrderApi
import com.hartmann.e2e.support.api.shipping.ShippingApi
import com.hartmann.e2e.support.auth.TestUser
import com.hartmann.e2e.support.auth.TokenProvider
import com.hartmann.e2e.support.auth.givenAs
import com.hartmann.e2e.support.e2e.E2eSharedSteps
import com.hartmann.e2e.support.seed.ProductSeeder
import com.hartmann.e2e.support.environment.E2eEnvironment
import io.restassured.RestAssured.given
import io.restassured.http.ContentType
import org.assertj.core.api.Assertions.assertThat
import org.junit.jupiter.api.Test
import java.net.HttpURLConnection
import java.util.UUID

/**
 * Smoke test of the shop's origin - Traefik's routes (infrastructure/kubernetes/base/ecommerce/routes.yaml) - with a
 * Bearer token, one request per route. The business scenarios call the services directly; the browser path (Keycloak's
 * sign-in form, oauth2-proxy's session cookie) is not covered by the e2e tests, only that a request without one is
 * turned away.
 */
class ShopRoutesE2eTest : E2eScenarioTest() {
    private val shopUrl = E2eEnvironment.shopUrl

    @Test
    fun `products - the catalog is public on the shop's origin`() {
        val product = InventoryApi.getProduct(shopUrl, ProductSeeder.laptopId)

        assertThat(product.name).isEqualTo("Laptop")
    }

    @Test
    fun `products - the catalog list is public on the shop's origin`() {
        val size = 1
        val products = InventoryApi.getProducts(shopUrl, 0, size)

        assertThat(products.items).hasSize(size)
    }

    @Test
    fun `orders - the customer's own orders listed on the shop's origin`() {
        val placedOrder = E2eSharedSteps.placeOrder(shopUrl, ProductSeeder.mouseId, 1, customer = TestUser.CLIENT1)

        val orders = OrderApi.findCustomerOrders(shopUrl, TestUser.CLIENT1, 0, 1)

        assertThat(orders.items.map { it.id }).containsExactly(placedOrder.id)
    }

    @Test
    fun `orders - placed and read on the shop's origin`() {
        val placedOrder = E2eSharedSteps.placeOrder(shopUrl, ProductSeeder.mouseId, 1, customer = TestUser.CLIENT1)

        val order = OrderApi.getOrder(shopUrl, TestUser.CLIENT1, placedOrder.id)

        assertThat(order.id).isEqualTo(placedOrder.id)
        assertThat(order.customerId).isEqualTo(TokenProvider.subject(TestUser.CLIENT1))
    }

    @Test
    fun `shipments - routed to the shipping-service`() {
        val response = ShippingApi.findShipment(shopUrl, TestUser.COURIER1, Long.MAX_VALUE)

        // the shipping-service's own answer, not a 404 for a path no route takes
        assertProblem(response, HttpURLConnection.HTTP_NOT_FOUND, "SHIPPING.SHIPMENT_NOT_FOUND")
    }

    @Test
    fun `orders - turned away by oauth2-proxy without a token or a session`() {
        val statusCode = given().get("$shopUrl/api/v1/orders/1").statusCode()

        assertThat(statusCode).isEqualTo(HttpURLConnection.HTTP_UNAUTHORIZED)
    }

    @Test
    fun `userinfo - oauth2-proxy answers a guest with 401`() {
        val statusCode = given().get("$shopUrl/oauth2/userinfo").statusCode()

        assertThat(statusCode).isEqualTo(HttpURLConnection.HTTP_UNAUTHORIZED)
    }

    @Test
    fun `orders - a cookie request from another site is not routed`() {
        // what a form on another site would send: no token, the browser's own Sec-Fetch-Site
        val response = given()
            .header("Sec-Fetch-Site", "cross-site")
            .contentType(ContentType.JSON)
            .body("{}")
            .post("$shopUrl/api/v1/orders")
            .then()

        assertProblem(response, HttpURLConnection.HTTP_NOT_FOUND, "ROUTE_NOT_FOUND")
    }

    @Test
    fun `payments and reservations - not routed on the shop's origin`() {
        // only the order-service calls them, inside the cluster; even an admin gets no route to them from outside
        val paymentResponse = givenAs(TestUser.ADMIN).get("$shopUrl/api/v1/payments/1").then()
        val reservationResponse = givenAs(TestUser.ADMIN)
            .contentType(ContentType.JSON)
            .header("Idempotency-Key", UUID.randomUUID().toString())
            .body("{}")
            .post("$shopUrl/api/v1/reservations")
            .then()

        assertProblem(paymentResponse, HttpURLConnection.HTTP_NOT_FOUND, "ROUTE_NOT_FOUND")
        assertProblem(reservationResponse, HttpURLConnection.HTTP_NOT_FOUND, "ROUTE_NOT_FOUND")
    }
}
