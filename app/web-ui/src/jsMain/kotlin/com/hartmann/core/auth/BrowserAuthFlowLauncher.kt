package com.hartmann.core.auth

import kotlinx.browser.window

class BrowserAuthFlowLauncher private constructor() : AuthFlowLauncher {
    // oauth2-proxy's sign-in: redirects to Keycloak and, once signed in, back to the page the user was on (rd)
    override fun signIn() {
        val currentPage = window.location.pathname + window.location.search
        window.location.assign("$SIGN_IN_PATH?$REDIRECT_PARAMETER=${encodeURIComponent(currentPage)}")
    }

    // a page navigation: oauth2-proxy drops its session cookie, ends the Keycloak session and redirects to the shop
    override fun signOut() {
        window.location.assign("$SIGN_OUT_PATH?$REDIRECT_PARAMETER=${encodeURIComponent(HOME_PATH)}")
    }

    companion object {
        private const val SIGN_IN_PATH = "/oauth2/start"
        private const val SIGN_OUT_PATH = "/oauth2/sign_out"
        private const val REDIRECT_PARAMETER = "rd"
        private const val HOME_PATH = "/"

        fun create(): AuthFlowLauncher = BrowserAuthFlowLauncher()
    }
}

private external fun encodeURIComponent(component: String): String
