package com.github.catvod.utils

import android.content.Context
import android.content.SharedPreferences
import android.util.Base64
import java.io.File
import java.security.MessageDigest
import java.util.concurrent.ConcurrentHashMap
import javax.crypto.Cipher
import javax.crypto.spec.IvParameterSpec
import javax.crypto.spec.SecretKeySpec

/**
 * Host state shared with the catvod stubs. The engine fills this in
 * at register() time; stubs read it lazily so they also work when a
 * spider touches them before any channel call. Because the spider
 * class loader is child-first outside the crawler contract package,
 * these stubs only ever run when the jar does not bundle its own
 * copy of the class.
 */
object SpiderHostState {

    @Volatile
    var context: Context? = null

    /** Starts (once) and returns the local proxy base URL. */
    @Volatile
    var proxyStarter: (() -> String)? = null

    @Volatile
    var proxyBaseUrl: String = ""
}

/** Minimal JSON writer for spider return values and bean stubs. */
object SpiderJson {

    fun stringify(value: Any?): String {
        val out = StringBuilder()
        write(out, value, 0)
        return out.toString()
    }

    private fun write(out: StringBuilder, value: Any?, depth: Int) {
        when {
            value == null -> out.append("null")
            value is String -> writeString(out, value)
            value is Number || value is Boolean -> out.append(value.toString())
            value is Map<*, *> -> {
                out.append('{')
                var first = true
                for ((k, v) in value) {
                    if (!first) out.append(',')
                    first = false
                    writeString(out, k?.toString() ?: "")
                    out.append(':')
                    write(out, v, depth + 1)
                }
                out.append('}')
            }
            value is Iterable<*> -> {
                out.append('[')
                var first = true
                for (item in value) {
                    if (!first) out.append(',')
                    first = false
                    write(out, item, depth + 1)
                }
                out.append(']')
            }
            value.javaClass.isArray -> {
                out.append('[')
                val length = java.lang.reflect.Array.getLength(value)
                for (i in 0 until length) {
                    if (i > 0) out.append(',')
                    write(
                        out,
                        java.lang.reflect.Array.get(value, i),
                        depth + 1
                    )
                }
                out.append(']')
            }
            value is org.json.JSONObject || value is org.json.JSONArray ->
                out.append(value.toString())
            depth > 8 -> writeString(out, value.toString())
            else -> writeBean(out, value, depth)
        }
    }

    /**
     * Reflective field dump for bean-style returns (e.g. a Result
     * object whose toString is not JSON). Field names are used as
     * JSON keys verbatim, which matches catvod bean naming.
     */
    private fun writeBean(out: StringBuilder, value: Any, depth: Int) {
        val fields = mutableListOf<java.lang.reflect.Field>()
        var cls: Class<*>? = value.javaClass
        while (cls != null && cls != Any::class.java) {
            fields += cls.declaredFields.filter {
                !java.lang.reflect.Modifier.isStatic(it.modifiers) &&
                    !it.isSynthetic
            }
            cls = cls.superclass
        }
        if (fields.isEmpty()) {
            writeString(out, value.toString())
            return
        }
        out.append('{')
        var first = true
        for (field in fields) {
            val fieldValue = try {
                field.isAccessible = true
                field.get(value)
            } catch (_: Throwable) {
                continue
            } ?: continue
            if (!first) out.append(',')
            first = false
            writeString(out, field.name)
            out.append(':')
            write(out, fieldValue, depth + 1)
        }
        out.append('}')
    }

    private fun writeString(out: StringBuilder, text: String) {
        out.append('"')
        for (ch in text) {
            when (ch) {
                '"' -> out.append("\\\"")
                '\\' -> out.append("\\\\")
                '\n' -> out.append("\\n")
                '\r' -> out.append("\\r")
                '\t' -> out.append("\\t")
                '\b' -> out.append("\\b")
                '\u000C' -> out.append("\\f")
                else -> {
                    if (ch < ' ') {
                        out.append("\\u%04x".format(ch.code))
                    } else {
                        out.append(ch)
                    }
                }
            }
        }
        out.append('"')
    }
}

/**
 * Local-proxy address helper. Spiders build proxy URLs from this
 * (or hardcode 127.0.0.1:9978, which the engine also tries to bind).
 */
object Proxy {

    @JvmStatic
    fun getUrl(): String {
        // A starter that returns "" (bind failure, or the repack
        // bridge failing) must not hand spiders an empty base URL:
        // pan spiders build their whole config/proxy chain from
        // this and silently return no play address when it is "".
        val started = try {
            SpiderHostState.proxyStarter?.invoke()
        } catch (_: Throwable) {
            null
        }
        if (!started.isNullOrEmpty()) return started
        return SpiderHostState.proxyBaseUrl.ifEmpty {
            "http://127.0.0.1:9978/proxy"
        }
    }

    @JvmStatic
    fun getUrl(local: Boolean): String = getUrl()

    @JvmStatic
    fun url(): String = getUrl()

    @JvmStatic
    fun getPort(): Int =
        getUrl().substringAfterLast(':').substringBefore('/').toIntOrNull()
            ?: 9978

    @JvmStatic
    fun port(): Int = getPort()
}

/** SharedPreferences-backed key/value store spiders use for state. */
object Prefers {

    private val memory = ConcurrentHashMap<String, Any?>()

    // catvod generic Prefers reads `<package>_preferences`
    // (v0.28.7); pan credential sync writes that file plus
    // NewWexFnw_preferences (Wex Guard) and fallbacks, so synced
    // keys are visible whichever file a spider opens.
    private fun prefs(): SharedPreferences? =
        SpiderHostState.context?.let { ctx ->
            ctx.getSharedPreferences(
                ctx.packageName + "_preferences", Context.MODE_PRIVATE
            )
        }

    @JvmStatic
    fun getString(key: String): String = getString(key, "")

    @JvmStatic
    fun getString(key: String, defaultValue: String): String {
        // v0.28.8: a present-but-empty prefs value must not shadow
        // the in-memory map. Pan sync writes memory via put()
        // possibly before SpiderHostState.context exists (so the
        // file write is skipped); once a context exists the old
        // `prefs()?.getString(...) ?: memory` shape returned the
        // empty default and the synced cookie looked unconfigured.
        val fromPrefs = prefs()?.getString(key, null)
        if (!fromPrefs.isNullOrEmpty()) return fromPrefs
        return (memory[key] as? String)?.takeIf { it.isNotEmpty() }
            ?: fromPrefs ?: defaultValue
    }

    @JvmStatic
    fun getInt(key: String, defaultValue: Int): Int =
        prefs()?.getInt(key, defaultValue)
            ?: (memory[key] as? Int) ?: defaultValue

    @JvmStatic
    fun getLong(key: String, defaultValue: Long): Long =
        prefs()?.getLong(key, defaultValue)
            ?: (memory[key] as? Long) ?: defaultValue

    @JvmStatic
    fun getBoolean(key: String, defaultValue: Boolean): Boolean =
        prefs()?.getBoolean(key, defaultValue)
            ?: (memory[key] as? Boolean) ?: defaultValue

    @JvmStatic
    fun put(key: String, value: String) {
        memory[key] = value
        prefs()?.edit()?.putString(key, value)?.apply()
    }

    @JvmStatic
    fun put(key: String, value: Int) {
        memory[key] = value
        prefs()?.edit()?.putInt(key, value)?.apply()
    }

    @JvmStatic
    fun put(key: String, value: Long) {
        memory[key] = value
        prefs()?.edit()?.putLong(key, value)?.apply()
    }

    @JvmStatic
    fun put(key: String, value: Boolean) {
        memory[key] = value
        prefs()?.edit()?.putBoolean(key, value)?.apply()
    }

    @JvmStatic
    fun remove(key: String) {
        memory.remove(key)
        prefs()?.edit()?.remove(key)?.apply()
    }
}

/** App-private directories spiders may cache files in. */
object Path {

    private fun base(): File =
        SpiderHostState.context?.filesDir
            ?: File(System.getProperty("java.io.tmpdir") ?: "/tmp")

    @JvmStatic
    fun root(): File = File(base(), "spider").apply {
        mkdirs()
        // Go-service binaries spiders download here need the
        // directory traversable; exec itself may still be blocked
        // by W^X on targetSdk 29+, which surfaces as a spider
        // error rather than a crash.
        setReadable(true, false)
        setWritable(true, false)
        setExecutable(true, false)
    }

    @JvmStatic
    fun cache(): File =
        (SpiderHostState.context?.cacheDir ?: base())
            .let { File(it, "spider").apply { mkdirs() } }

    @JvmStatic
    fun files(): File = root()

    @JvmStatic
    fun download(): File = File(root(), "download").apply { mkdirs() }
}

/** Singular-spelling helper some jars reference. */
object Util {

    @JvmStatic
    fun md5(text: String?): String = Misc.md5(text)

    @JvmStatic
    fun sha1(text: String?): String = Misc.sha1(text)

    @JvmStatic
    fun sha256(text: String?): String = Misc.sha256(text)

    @JvmStatic
    fun base64Encode(text: String?): String = Misc.base64Encode(text)

    @JvmStatic
    fun base64Decode(text: String?): String = Misc.base64Decode(text)

    @JvmStatic
    fun isEmpty(text: String?): Boolean = text.isNullOrEmpty()

    @JvmStatic
    fun isNotEmpty(text: String?): Boolean = !text.isNullOrEmpty()
}

/** Digest/base64/AES helpers under the Crypto name. */
object Crypto {

    @JvmStatic
    fun md5(text: String?): String = Misc.md5(text)

    @JvmStatic
    fun sha1(text: String?): String = Misc.sha1(text)

    @JvmStatic
    fun sha256(text: String?): String = Misc.sha256(text)

    @JvmStatic
    fun base64Encode(text: String?): String = Misc.base64Encode(text)

    @JvmStatic
    fun base64Encode(data: ByteArray?): String = Misc.base64Encode(data)

    @JvmStatic
    fun base64Decode(text: String?): String = Misc.base64Decode(text)

    @JvmStatic
    fun digestHex(algorithm: String, text: String?): String =
        MessageDigest.getInstance(algorithm)
            .digest((text ?: "").toByteArray(Charsets.UTF_8))
            .joinToString("") { "%02x".format(it) }

    /** AES/ECB/PKCS5Padding, base64 in/out — the common spider shape. */
    @JvmStatic
    fun aesEncrypt(text: String, key: String): String = try {
        val cipher = Cipher.getInstance("AES/ECB/PKCS5Padding")
        cipher.init(
            Cipher.ENCRYPT_MODE,
            SecretKeySpec(key.toByteArray(Charsets.UTF_8), "AES")
        )
        Base64.encodeToString(
            cipher.doFinal(text.toByteArray(Charsets.UTF_8)),
            Base64.NO_WRAP
        )
    } catch (_: Throwable) {
        ""
    }

    @JvmStatic
    fun aesDecrypt(text: String, key: String): String = try {
        val cipher = Cipher.getInstance("AES/ECB/PKCS5Padding")
        cipher.init(
            Cipher.DECRYPT_MODE,
            SecretKeySpec(key.toByteArray(Charsets.UTF_8), "AES")
        )
        String(
            cipher.doFinal(Base64.decode(text, Base64.DEFAULT)),
            Charsets.UTF_8
        )
    } catch (_: Throwable) {
        ""
    }

    /** AES/CBC/PKCS5Padding with explicit IV, base64 in/out. */
    @JvmStatic
    fun aesEncrypt(text: String, key: String, iv: String): String = try {
        val cipher = Cipher.getInstance("AES/CBC/PKCS5Padding")
        cipher.init(
            Cipher.ENCRYPT_MODE,
            SecretKeySpec(key.toByteArray(Charsets.UTF_8), "AES"),
            IvParameterSpec(iv.toByteArray(Charsets.UTF_8))
        )
        Base64.encodeToString(
            cipher.doFinal(text.toByteArray(Charsets.UTF_8)),
            Base64.NO_WRAP
        )
    } catch (_: Throwable) {
        ""
    }

    @JvmStatic
    fun aesDecrypt(text: String, key: String, iv: String): String = try {
        val cipher = Cipher.getInstance("AES/CBC/PKCS5Padding")
        cipher.init(
            Cipher.DECRYPT_MODE,
            SecretKeySpec(key.toByteArray(Charsets.UTF_8), "AES"),
            IvParameterSpec(iv.toByteArray(Charsets.UTF_8))
        )
        String(
            cipher.doFinal(Base64.decode(text, Base64.DEFAULT)),
            Charsets.UTF_8
        )
    } catch (_: Throwable) {
        ""
    }
}

/**
 * JSON helper. The catvod original is Gson-backed and returns Gson
 * types; without Gson in the host those exact signatures cannot be
 * stubbed, so this provides string/Map-shaped helpers only. When
 * the jar bundles its own Json (the common case) child-first
 * loading uses that copy instead.
 */
object Json {

    @JvmStatic
    fun toJson(value: Any?): String = SpiderJson.stringify(value)

    @JvmStatic
    fun stringify(value: Any?): String = SpiderJson.stringify(value)

    /** Parses to Map/List/String/Number/Boolean via org.json. */
    @JvmStatic
    fun parse(text: String?): Any? {
        val trimmed = text?.trim() ?: return null
        return try {
            when {
                trimmed.startsWith("{") ->
                    toPlain(org.json.JSONObject(trimmed))
                trimmed.startsWith("[") ->
                    toPlain(org.json.JSONArray(trimmed))
                else -> trimmed
            }
        } catch (_: Throwable) {
            null
        }
    }

    @JvmStatic
    fun isJson(text: String?): Boolean = parse(text) != null &&
        (text?.trim()?.startsWith("{") == true ||
            text?.trim()?.startsWith("[") == true)

    private fun toPlain(value: Any?): Any? = when (value) {
        is org.json.JSONObject -> {
            val map = LinkedHashMap<String, Any?>()
            val keys = value.keys()
            while (keys.hasNext()) {
                val key = keys.next()
                map[key] = toPlain(value.opt(key))
            }
            map
        }
        is org.json.JSONArray -> List(value.length()) { toPlain(value.opt(it)) }
        org.json.JSONObject.NULL -> null
        else -> value
    }
}
