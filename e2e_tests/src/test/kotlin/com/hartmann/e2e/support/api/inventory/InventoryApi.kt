package com.hartmann.e2e.support.api.inventory

import com.hartmann.e2e.support.api.response.util.MAX_PAGE_SIZE
import com.hartmann.e2e.support.api.response.util.itemsFromAllPages
import com.hartmann.e2e.support.auth.TestUser
import com.hartmann.e2e.support.auth.givenAs
import io.restassured.RestAssured.given
import io.restassured.http.ContentType
import io.restassured.response.ValidatableResponse
import java.net.HttpURLConnection
import java.util.UUID

object InventoryApi {
    fun createProduct(baseUrl: String, request: CreateProductRequest): ProductResponse =
        givenAs(TestUser.ADMIN)
            .contentType(ContentType.JSON)
            .header("Idempotency-Key", UUID.randomUUID().toString())
            .body(request)
            .post("$baseUrl/api/v1/products")
            .then()
            .statusCode(HttpURLConnection.HTTP_CREATED)
            .extract().`as`(ProductResponse::class.java)

    // the catalog is public - no token
    fun getProduct(baseUrl: String, productId: Long): ProductResponse =
        given()
            .get("$baseUrl/api/v1/products/$productId")
            .then()
            .statusCode(HttpURLConnection.HTTP_OK)
            .extract().`as`(ProductResponse::class.java)

    // the catalog is public - no token
    fun doGetProducts(baseUrl: String, page: Int, size: Int): ValidatableResponse =
        given()
            .queryParam("page", page)
            .queryParam("size", size)
            .get("$baseUrl/api/v1/products")
            .then()

    fun getProducts(baseUrl: String, page: Int, size: Int): ListProductsResponse =
        doGetProducts(baseUrl, page, size)
            .statusCode(HttpURLConnection.HTTP_OK)
            .extract().`as`(ListProductsResponse::class.java)

    /** The whole catalog, in id order, every page of it. */
    fun getAllProducts(baseUrl: String): List<CatalogProductResponse> =
        itemsFromAllPages { page -> getProducts(baseUrl, page, MAX_PAGE_SIZE).let { it.items to it.totalPages } }
}
