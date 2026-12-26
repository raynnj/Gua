package com.gua.app.config

import com.gua.app.BuildConfig

data class CloudConfig(
    val apiBaseUrl: String = BuildConfig.GUA_API_BASE_URL,
    val appToken: String = BuildConfig.GUA_APP_TOKEN
) {
    val normalizedBaseUrl: String
        get() = apiBaseUrl.trim().trimEnd('/')

    val normalizedAppToken: String
        get() = appToken.trim()

    val isConfigured: Boolean
        get() = normalizedBaseUrl.isNotEmpty() && normalizedAppToken.isNotEmpty()
}
