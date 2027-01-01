# Host ABI for user-supplied TVBox/catvod spider jars.
# Jar code links against these classes BY NAME at runtime
# (com.github.catvod.crawler.Spider is the superclass of every
# spider, Guard classes included). R8 must not rename or shrink
# them: a renamed stub is invisible to the jar, which then fails
# with "spider class not found" for every jar site. This was the
# root cause of jar sources never playing in release builds.
-keep class com.github.catvod.** { *; }
-keep interface com.github.catvod.** { *; }

# Libraries provided to jars that do not bundle their own copies.
# Same reasoning: jar bytecode references okhttp3.*, com.google.gson.*,
# org.jsoup.* by name.
-keep class okhttp3.** { *; }
-keep interface okhttp3.** { *; }
-keep class okio.** { *; }
-keep interface okio.** { *; }
-keep class com.google.gson.** { *; }
-keep class org.jsoup.** { *; }

# Spider engine entry points are reached reflectively from the
# MethodChannel handler and by jar code (local proxy starter).
-keep class com.zephyr.mochiplay.SpiderJarEngine { *; }
-keep class com.zephyr.mochiplay.fix.** { *; }

# Media3 second engine: the library ships consumer R8 rules, so
# no blanket keep is needed; pin only our entry activity and the
# view/player classes it wires up by name from the manifest/code.
-keep class com.zephyr.mochiplay.Media3PlayerActivity { *; }
-keep class androidx.media3.ui.PlayerView { *; }
-keep class androidx.media3.exoplayer.ExoPlayer { *; }
