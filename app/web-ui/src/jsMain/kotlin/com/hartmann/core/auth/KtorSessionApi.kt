package com.hartmann.core.auth

import com.hartmann.core.auth.dto.UserInfoResponse
import com.hartmann.core.auth.dto.fromUserInfoResponse
import com.hartmann.core.auth.model.CurrentUser
import com.hartmann.core.network.bodyOrThrow
import io.ktor.client.HttpClient
import io.ktor.client.request.get
import io.ktor.http.HttpStatusCode

class KtorSessionApi private constructor(private val client: HttpClient) : SessionApi {
    override suspend fun getCurrentUser(): CurrentUser? {
        val response = client.get("oauth2/userinfo")
        // oauth2-proxy answers a guest (no session) with 401: no error for the app, just nobody signed in
        if (response.status == HttpStatusCode.Unauthorized) {
            return null
        }
        return fromUserInfoResponse(response.bodyOrThrow<UserInfoResponse>())
    }

    companion object {
        fun create(client: HttpClient): SessionApi = KtorSessionApi(client)
    }
}
