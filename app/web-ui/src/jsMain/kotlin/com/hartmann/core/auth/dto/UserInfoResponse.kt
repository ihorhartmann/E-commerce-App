package com.hartmann.core.auth.dto

import com.hartmann.core.auth.model.CurrentUser
import com.hartmann.core.auth.model.Role
import kotlinx.serialization.Serializable

/**
 * oauth2-proxy's `/oauth2/userinfo`: the session's user - `user` is the token's `sub` - and the realm roles, which it
 * calls `groups`. Its `email` is no address: oauth2-proxy fills it from the same claim as `user`.
 */
@Serializable
data class UserInfoResponse(
    val user: String,
    val email: String? = null,
    val preferredUsername: String? = null,
    val groups: List<String> = emptyList(),
)

fun fromUserInfoResponse(response: UserInfoResponse): CurrentUser = CurrentUser(
    id = response.user,
    displayName = response.preferredUsername ?: response.email ?: response.user,
    roles = response.groups.mapNotNull { Role.fromName(it) }.toSet(),
)
