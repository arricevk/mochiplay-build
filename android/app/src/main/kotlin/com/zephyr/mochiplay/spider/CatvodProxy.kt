package com.github.catvod

import com.github.catvod.utils.Proxy as UtilsProxy

/**
 * Host proxy address class (v0.28.7). Mainstream catvod hosts
 * expose `com.github.catvod.Proxy.getPort()` / `getUrl(boolean)`
 * and pan spiders link against exactly that name; MochiPlay only
 * had `com.github.catvod.utils.Proxy`, so those spiders died with
 * NoClassDefFoundError before building any proxy URL. Delegates
 * to the utils implementation (which starts the local proxy
 * server on demand).
 */
object Proxy {

    @JvmStatic
    fun getPort(): Int = UtilsProxy.getPort()

    @JvmStatic
    fun getUrl(): String = UtilsProxy.getUrl()

    @JvmStatic
    fun getUrl(local: Boolean): String = UtilsProxy.getUrl(local)
}
