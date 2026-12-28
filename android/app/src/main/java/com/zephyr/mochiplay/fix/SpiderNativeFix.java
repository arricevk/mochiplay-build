package com.zephyr.mochiplay.fix;

import android.content.Context;
import android.content.SharedPreferences;
import android.os.Build;
import android.util.Log;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileOutputStream;
import java.io.FileInputStream;
import java.io.FilterInputStream;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.Socket;
import java.net.URL;
import java.net.URLDecoder;
import java.lang.reflect.Constructor;
import java.lang.reflect.InvocationTargetException;
import java.lang.reflect.Method;
import java.lang.reflect.Modifier;
import java.util.ArrayList;
import java.util.Enumeration;
import java.util.HashMap;
import java.util.Map;
import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Set;
import java.util.Collections;
import java.util.WeakHashMap;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.locks.ReentrantLock;
import java.util.concurrent.locks.ReentrantReadWriteLock;
import java.util.zip.ZipEntry;
import java.util.zip.ZipFile;

/**
 * v0.28.13 native spider-jar fixes (mirror of SpiderJarEngine.kt v0.28.13), compiled into
 * classes2.dex and called from smali patches in classes.dex.
 *
 * Why this exists: the v0.28.1 incremental package only patched
 * DexClassLoader's librarySearchPath to the jar path itself.
 * Guard-encrypted jars bundle their decryptor .so compressed
 * inside the jar; Android's native-library lookup inside a zip
 * only works for STORED (uncompressed), page-aligned entries,
 * so System.loadLibrary inside Init still failed, the real
 * spider classes never materialised, and every Guard site
 * reported "jar 中找不到 spider 类". FongMi/TVBox extract the
 * .so files to a real directory first. This helper does that,
 * plus the Guard factory fallback and thread-context-classloader
 * handling from the v0.28.1 source fix that never made it into
 * the incremental package.
 */
public final class SpiderNativeFix {

    private static final String TAG = "SpiderJarFix";
    private static final Object EXTRACT_LOCK = new Object();

    // v0.28.17 global spider serialisation: home/category/
    // detail/search/action invokes never overlap across sites
    // or jars (Guard shells share statics/native state; the
    // v0.28.16 log crashed on cross-site overlap with no pan
    // login involved). playerContent/proxy are exempt: they
    // run during playback and a spider may re-enter through
    // the local proxy while playerContent is in flight, so
    // locking them risks a self-deadlock. Dart already
    // serialises everything it initiates (cap 1); this covers
    // native entry points Dart cannot see.
    private static final ReentrantLock GLOBAL_SPIDER_LOCK =
            new ReentrantLock(true);

    private static volatile boolean crashHandlerInstalled = false;

    /**
     * v0.28.17 uncaught-exception breadcrumb: MainActivity's
     * handler writes cacheDir/mochiplay_errors.log, but Dart
     * reads code_cache/mochiplay_errors.log (Directory
     * .systemTemp) — native crash traces never reached the
     * exportable log. This handler writes BOTH locations
     * synchronously, then delegates. Installed from
     * syncPanConfig (first spider activity) since the
     * incremental package cannot patch Application.onCreate;
     * Dart also merges the cacheDir file at startup, covering
     * crashes before any spider call.
     */
    static void installCrashHandler(final Context ctx) {
        if (crashHandlerInstalled || ctx == null) return;
        synchronized (SpiderNativeFix.class) {
            if (crashHandlerInstalled) return;
            crashHandlerInstalled = true;
            final Thread.UncaughtExceptionHandler previous =
                    Thread.getDefaultUncaughtExceptionHandler();
            final Context app = ctx.getApplicationContext();
            Thread.setDefaultUncaughtExceptionHandler(
                    new Thread.UncaughtExceptionHandler() {
                        @Override
                        public void uncaughtException(
                                Thread thread, Throwable error) {
                            try {
                                java.io.StringWriter sw =
                                        new java.io.StringWriter();
                                error.printStackTrace(
                                        new java.io.PrintWriter(sw));
                                String entry = "[" + new java.util.Date()
                                        + "] breadcrumb: native-crash"
                                        + " thread=" + thread.getName()
                                        + " " + error + "\n" + sw
                                        + "\n---\n";
                                if (entry.length() > 8192) {
                                    entry = entry.substring(0, 8192)
                                            + "\n---\n";
                                }
                                appendLog(new File(app.getCodeCacheDir(),
                                        "mochiplay_errors.log"), entry);
                                appendLog(new File(app.getCacheDir(),
                                        "mochiplay_errors.log"), entry);
                            } catch (Throwable ignored) {
                            }
                            if (previous != null) {
                                previous.uncaughtException(thread, error);
                            }
                        }
                    });
        }
    }

    private static void appendLog(File file, String entry) {
        FileOutputStream out = null;
        try {
            out = new FileOutputStream(file, true);
            out.write(entry.getBytes("UTF-8"));
            out.flush();
            out.getFD().sync();
        } catch (Throwable ignored) {
        } finally {
            if (out != null) {
                try { out.close(); } catch (Throwable ignored) {}
            }
        }
    }
    private static final ConcurrentHashMap<String, String> INIT_ERRORS =
            new ConcurrentHashMap<String, String>();

    // ---- v0.28.13 mirror of SpiderJarEngine.kt ----
    private static final int MAX_PROXY_BODY_BYTES = 16 * 1024 * 1024;
    /** First-segment Range clamp: pan CDNs throttle un-ranged /
     * huge-Range requests, so start-0 open/oversized ranges clamp
     * to 8 MiB and a missing Range is synthesised as first segment. */
    private static final long FIRST_SEGMENT_BYTES = 8L * 1024 * 1024;
    private static final long MAX_JAR_ASSETS_BYTES = 64L * 1024 * 1024;
    private static final String SYNC_NONCE_KEY = "_mochi_sync_nonce";

    /** Most recently used jar loader (FongMi "recent jar"). */
    private static volatile ClassLoader lastUsedLoader = null;
    private static final Map<ClassLoader, ShellInfo> LOADER_SHELLS =
            Collections.synchronizedMap(
                    new WeakHashMap<ClassLoader, ShellInfo>());
    private static final Map<ClassLoader, String> LOADER_JARS =
            Collections.synchronizedMap(
                    new WeakHashMap<ClassLoader, String>());

    /** Optional JS/Python proxy handlers (do=js/do=py). None is
     * registered today, so those routes answer explicit 501. */
    public interface ProxyHandler {
        Object handle(HashMap<String, String> params) throws Exception;
    }
    public static volatile ProxyHandler jsProxyHandler = null;
    public static volatile ProxyHandler pyProxyHandler = null;

    /** Jar failure classification; Chinese tag prefixed as
     * 【tag】so Dart log classification reads the same category. */
    enum JarErrorKind {
        DOWNLOAD("下载失败"), MD5_MISMATCH("md5不符"),
        NOT_A_JAR("非jar文件"), SHELL_REJECTED("壳拒绝"),
        INIT_FAILED("Init失败"), CLASS_MISSING("类缺失"),
        DEPENDENCY_MISSING("依赖缺失"), OTHER("spider错误");
        final String tag;
        JarErrorKind(String tag) { this.tag = tag; }
    }

    enum ShellFamily { WEX, AOWU, HYMS, GUARD, PLAIN, UNKNOWN }

    private static final class ShellInfo {
        final ShellFamily family;
        final String evidence;
        ShellInfo(ShellFamily family, String evidence) {
            this.family = family;
            this.evidence = evidence;
        }
    }

    private static String tagged(JarErrorKind kind, String message) {
        return kind == JarErrorKind.OTHER
                ? message : "【" + kind.tag + "】" + message;
    }

    private static ShellInfo shellOf(ClassLoader loader) {
        ShellInfo info = loader == null ? null : LOADER_SHELLS.get(loader);
        return info != null ? info
                : new ShellInfo(ShellFamily.UNKNOWN, "未识别");
    }

    private static void noteLoader(ClassLoader loader, String jarPath) {
        if (loader == null) return;
        if (jarPath != null && !jarPath.isEmpty()) {
            LOADER_JARS.put(loader, jarPath);
        }
        lastUsedLoader = loader;
    }

    /** Jar path for a loader: recorded at Init/guard time, else
     * reverse-lookup in the engine loader cache (key jarPath|..). */
    private static String jarPathForLoader(ClassLoader loader) {
        if (loader == null) return null;
        String known = LOADER_JARS.get(loader);
        if (known != null) return known;
        Object loaders = engineField("g");
        if (loaders instanceof Map) {
            Object lock = engineField("j");
            List<Map.Entry<?, ?>> entries =
                    new ArrayList<Map.Entry<?, ?>>();
            if (lock != null) {
                synchronized (lock) {
                    entries.addAll(((Map<?, ?>) loaders).entrySet());
                }
            } else {
                entries.addAll(((Map<?, ?>) loaders).entrySet());
            }
            for (Map.Entry<?, ?> entry : entries) {
                if (entry.getValue() == loader) {
                    String key = String.valueOf(entry.getKey());
                    int bar = key.indexOf('|');
                    String path = bar > 0 ? key.substring(0, bar) : key;
                    LOADER_JARS.put(loader, path);
                    return path;
                }
            }
        }
        return null;
    }

    /** Identify Guard shell family from api name + jar entry
     * fingerprints (per-called-class, not a jar guess). */
    private static ShellInfo identifyShell(File jarFile, String api) {
        String name = api == null ? "" : api.trim();
        if (name.startsWith("csp_")) name = name.substring(4);
        name = name.toLowerCase();
        if (name.startsWith("wex")) {
            return new ShellInfo(ShellFamily.WEX, "api=" + api);
        }
        if (name.contains("aowu")) {
            return new ShellInfo(ShellFamily.AOWU, "api=" + api);
        }
        if (name.contains("hyms") || name.contains("hmys")) {
            return new ShellInfo(ShellFamily.HYMS, "api=" + api);
        }
        if (jarFile == null || !jarFile.isFile()) {
            return new ShellInfo(ShellFamily.UNKNOWN, "jar 条目不可读");
        }
        boolean hasSo = false, hasGuardEntry = false;
        boolean hasAssetsBin = false, hasDexNative = false;
        boolean hasWexClass = false, hasGuardClass = false;
        try {
            ZipFile zip = new ZipFile(jarFile);
            try {
                Enumeration<? extends ZipEntry> entries = zip.entries();
                while (entries.hasMoreElements()) {
                    String lower = entries.nextElement().getName()
                            .toLowerCase();
                    if (lower.endsWith(".so")) hasSo = true;
                    else if (lower.endsWith(".guard")) hasGuardEntry = true;
                    else if (lower.startsWith("assets/")
                            && lower.endsWith(".bin")) hasAssetsBin = true;
                    else if (lower.contains("dexnative")) hasDexNative = true;
                    else if (lower.contains("wex")
                            && lower.endsWith("guard.class")) {
                        hasWexClass = true;
                    } else if (lower.endsWith("guard.class")) {
                        hasGuardClass = true;
                    }
                }
            } finally {
                zip.close();
            }
        } catch (Throwable t) {
            return new ShellInfo(ShellFamily.UNKNOWN, "jar 条目不可读");
        }
        if (hasWexClass) {
            return new ShellInfo(ShellFamily.WEX, "Wex*Guard 类");
        }
        if (hasAssetsBin && !hasSo && !hasGuardEntry) {
            return new ShellInfo(ShellFamily.AOWU,
                    "assets/*.bin 且无 .so/.guard"
                            + (hasDexNative ? "，含 DexNative" : ""));
        }
        if (hasGuardClass || hasGuardEntry || hasDexNative) {
            return new ShellInfo(ShellFamily.GUARD,
                    "Guard 类/DexNative（家族未明）");
        }
        return new ShellInfo(ShellFamily.PLAIN, "无壳指纹");
    }

    private static ShellInfo identifyShellForLoader(
            ClassLoader loader, String api) {
        String jarPath = jarPathForLoader(loader);
        ShellInfo shell = identifyShell(
                jarPath == null ? null : new File(jarPath), api);
        if (loader != null && shell.family != ShellFamily.UNKNOWN) {
            LOADER_SHELLS.put(loader, shell);
        }
        return shell;
    }

    private static ShellFamily shellHintFromDo(String doValue) {
        if (doValue == null) return null;
        String value = doValue.toLowerCase();
        if (value.equals("hmys") || value.equals("hyms")) {
            return ShellFamily.HYMS;
        }
        if (value.equals("wex")) return ShellFamily.WEX;
        if (value.equals("aowu")) return ShellFamily.AOWU;
        return null;
    }

    /** Shell-rejection vs plain Init failure classification. */
    private static JarErrorKind classifyShellFailure(Throwable cause) {
        StringBuilder joined = new StringBuilder();
        Throwable current = cause;
        while (current != null) {
            joined.append(current.getClass().getName()).append(' ');
            if (current.getMessage() != null) {
                joined.append(current.getMessage()).append(' ');
            }
            Throwable next = current.getCause();
            current = next == current ? null : next;
        }
        String text = joined.toString().toLowerCase();
        String[] markers = {"killprocess", "md5缓存失效", "jar err",
                "whitelist", "白名单", "包名校验",
                "unsatisfiedlinkerror", "dlopen failed", "guard",
                "decrypt", "解密失败"};
        for (String marker : markers) {
            if (text.contains(marker)) return JarErrorKind.SHELL_REJECTED;
        }
        return JarErrorKind.INIT_FAILED;
    }

    private static Context ensureContext() {
        Context ctx = cachedContext;
        if (ctx != null) return ctx;
        try {
            Object value = engineField("f");
            if (value instanceof Context) {
                cachedContext = ((Context) value).getApplicationContext();
                return cachedContext;
            }
        } catch (Throwable ignored) {
        }
        return null;
    }

    /** Materialise jar assets/ into the private dir (Guard shells
     * read payloads by path too). Zip-slip guarded, size-capped,
     * refreshed only when sizes differ. */
    private static File extractJarAssets(Context ctx, File jarFile) {
        try {
            if (ctx == null || jarFile == null || !jarFile.isFile()) {
                return null;
            }
            String baseName = jarFile.getName();
            int dot = baseName.lastIndexOf('.');
            if (dot > 0) baseName = baseName.substring(0, dot);
            File destDir = new File(new File(ctx.getCodeCacheDir(),
                    "spider_assets"), baseName);
            long total = 0;
            int extracted = 0;
            String destCanonical = destDir.getCanonicalPath();
            ZipFile zip = new ZipFile(jarFile);
            try {
                Enumeration<? extends ZipEntry> entries = zip.entries();
                while (entries.hasMoreElements()) {
                    ZipEntry entry = entries.nextElement();
                    if (entry.isDirectory()
                            || !entry.getName().startsWith("assets/")) {
                        continue;
                    }
                    String relative = entry.getName().substring(7);
                    if (relative.isEmpty()) continue;
                    File out = new File(destDir, relative);
                    if (!out.getCanonicalPath().startsWith(
                            destCanonical + File.separator)) {
                        Log.w(TAG, "jar asset escapes dir: "
                                + entry.getName());
                        continue;
                    }
                    total += Math.max(0, entry.getSize());
                    if (total > MAX_JAR_ASSETS_BYTES) {
                        Log.w(TAG, "jar assets exceed cap, skipped rest");
                        break;
                    }
                    if (!out.isFile() || out.length() != entry.getSize()) {
                        File parent = out.getParentFile();
                        if (parent != null) parent.mkdirs();
                        InputStream in = zip.getInputStream(entry);
                        try {
                            FileOutputStream os = new FileOutputStream(out);
                            try {
                                byte[] buffer = new byte[64 * 1024];
                                int read;
                                while ((read = in.read(buffer)) >= 0) {
                                    os.write(buffer, 0, read);
                                }
                            } finally {
                                os.close();
                            }
                        } finally {
                            in.close();
                        }
                        out.setReadable(true, false);
                    }
                    extracted++;
                }
            } finally {
                zip.close();
            }
            if (extracted > 0) {
                Log.i(TAG, "jar assets ready: " + extracted
                        + " -> " + destDir);
                return destDir;
            }
            return null;
        } catch (Throwable t) {
            Log.w(TAG, "jar assets extraction failed: " + readable(t));
            return null;
        }
    }

    // ---- jar resource direct-read helpers (my.smali forwards) ----
    // Guard payloads are non-dex zip entries; BaseDexClassLoader
    // resource lookup for them varies by Android version, so read
    // the jar zip directly. Jar entries win over host resources.

    private static String resourceEntryName(String name) {
        if (name == null) return "";
        int i = 0;
        while (i < name.length() && name.charAt(i) == '/') i++;
        return name.substring(i);
    }

    /** Open jar entry [name] as stream, or null when absent.
     * Returned stream owns its ZipFile and closes it on close(). */
    public static InputStream openJarResource(String jarPath, String name) {
        String entryName = resourceEntryName(name);
        if (entryName.isEmpty() || jarPath == null) return null;
        final ZipFile zip;
        try {
            zip = new ZipFile(new File(jarPath));
        } catch (Throwable t) {
            return null;
        }
        ZipEntry entry = zip.getEntry(entryName);
        if (entry == null || entry.isDirectory()) {
            try { zip.close(); } catch (Throwable ignored) { }
            return null;
        }
        final InputStream raw;
        try {
            raw = zip.getInputStream(entry);
        } catch (Throwable t) {
            try { zip.close(); } catch (Throwable ignored) { }
            return null;
        }
        return new FilterInputStream(raw) {
            @Override
            public void close() throws java.io.IOException {
                try {
                    super.close();
                } finally {
                    try { zip.close(); } catch (Throwable ignored) { }
                }
            }
        };
    }

    public static URL jarResourceUrl(String jarPath, String name) {
        String entryName = resourceEntryName(name);
        if (entryName.isEmpty() || jarPath == null) return null;
        boolean exists = false;
        try {
            ZipFile zip = new ZipFile(new File(jarPath));
            try {
                ZipEntry entry = zip.getEntry(entryName);
                exists = entry != null && !entry.isDirectory();
            } finally {
                zip.close();
            }
        } catch (Throwable t) {
            exists = false;
        }
        if (!exists) return null;
        try {
            return new URL("jar:" + new File(jarPath).toURI()
                    + "!/" + entryName);
        } catch (Throwable t) {
            return null;
        }
    }

    /** findResources merge: jar entry first, then super's,
     * de-duplicated by URL text. */
    public static Enumeration<URL> mergeJarResources(
            String jarPath, String name, Enumeration<URL> parent) {
        List<URL> urls = new ArrayList<URL>();
        URL jarUrl = jarResourceUrl(jarPath, name);
        if (jarUrl != null) urls.add(jarUrl);
        try {
            if (parent != null) {
                while (parent.hasMoreElements()) {
                    URL url = parent.nextElement();
                    boolean dup = false;
                    for (URL existing : urls) {
                        if (existing.toString().equals(url.toString())) {
                            dup = true;
                            break;
                        }
                    }
                    if (!dup) urls.add(url);
                }
            }
        } catch (Throwable ignored) {
            // Jar entry alone is a valid answer.
        }
        return Collections.enumeration(urls);
    }

    /** 配置中心 action on a spider that never implemented it. */
    public static void throwActionUnimplemented(String api)
            throws Exception {
        throw new Exception(
                "该站点 spider 未实现 action（配置中心）（api=" + api + "）");
    }

    // v0.28.11 switch-source crash hardening. One Guard jar = one
    // shell + one Init + one native decryptor; concurrent entry
    // (site switch homeContent vs picker retest/screening, pan-sync
    // evict+re-Init under a running call, dual loader creation
    // running Init twice) is the prime native-crash suspect.
    // INIT_LOCK serialises every jar Init process-wide;
    // loaderLock serialises Init / instance creation / spider
    // method invocation per jar loader. Proxy requests only
    // tryLock briefly: a spider method may synchronously fetch
    // its own local-proxy URL, and blocking the proxy thread on
    // the method's lock would deadlock playback.
    private static final ReentrantLock INIT_LOCK = new ReentrantLock();
    // v0.28.18 Init-once registry (MisaTV initializedShells):
    // jar identity (path|length|mtime) whose Init already ran
    // successfully in this process. A rebuilt loader for the
    // same jar (LRU eviction before the cap raise, clearCache
    // is process exit now) must not re-run Guard Init and stack
    // a second shell static state. Failed Init is not
    // registered, so it may retry.
    private static final java.util.Set<String> INIT_DONE =
            Collections.newSetFromMap(
                    new ConcurrentHashMap<String, Boolean>());
    private static final Map<ClassLoader, ReentrantLock> LOADER_LOCKS =
            Collections.synchronizedMap(
                    new WeakHashMap<ClassLoader, ReentrantLock>());

    private static ReentrantLock loaderLock(ClassLoader loader) {
        if (loader == null) return INIT_LOCK;
        synchronized (LOADER_LOCKS) {
            ReentrantLock lock = LOADER_LOCKS.get(loader);
            if (lock == null) {
                lock = new ReentrantLock();
                LOADER_LOCKS.put(loader, lock);
            }
            return lock;
        }
    }

    /** Breadcrumb into the user-exportable error log (stage +
     * jar/api names only, never credentials or ext). */
    private static void breadcrumbNative(String stage, String detail) {
        try {
            Context ctx = cachedContext;
            if (ctx == null) return;
            File log = new File(ctx.getCacheDir(),
                    "mochiplay_errors.log");
            if (log.isFile() && log.length() > 512 * 1024) return;
            String line = "[" + new java.util.Date().toInstant()
                    + "] breadcrumb: " + stage + " " + detail + "\n---\n";
            FileOutputStream out = new FileOutputStream(log, true);
            try {
                out.write(line.getBytes("UTF-8"));
                out.flush();
            } finally {
                out.close();
            }
        } catch (Throwable ignored) {
        }
    }

    private static String jarName(String jarPath) {
        if (jarPath == null) return "?";
        int slash = jarPath.lastIndexOf('/');
        return slash >= 0 ? jarPath.substring(slash + 1) : jarPath;
    }

    private SpiderNativeFix() {
    }

    // ------------------------------------------------ native .so extraction

    /**
     * Extract lib/&lt;abi&gt;/*.so from the jar into a real directory
     * and return it as DexClassLoader librarySearchPath (with the
     * jar itself appended as a fallback for STORED entries).
     * Called from the SpiderClassLoader constructor patch.
     */
    public static String nativeLibPath(String dexPath, String optimizedDir) {
        try {
            File jar = new File(dexPath);
            if (!jar.isFile()) return dexPath;
            File base = new File(optimizedDir).getParentFile();
            if (base == null) base = new File(optimizedDir);
            String name = jar.getName();
            int dot = name.lastIndexOf('.');
            if (dot > 0) name = name.substring(0, dot);
            File destDir = new File(new File(base, "spider_native"), name);
            boolean extracted = false;
            synchronized (EXTRACT_LOCK) {
                ZipFile zip = new ZipFile(jar);
                try {
                    String chosenAbi = null;
                    for (String abi : Build.SUPPORTED_ABIS) {
                        Enumeration<? extends ZipEntry> entries = zip.entries();
                        while (entries.hasMoreElements()) {
                            ZipEntry e = entries.nextElement();
                            if (!e.isDirectory()
                                    && e.getName().startsWith("lib/" + abi + "/")
                                    && e.getName().endsWith(".so")) {
                                chosenAbi = abi;
                                break;
                            }
                        }
                        if (chosenAbi != null) break;
                    }
                    Enumeration<? extends ZipEntry> entries = zip.entries();
                    while (entries.hasMoreElements()) {
                        ZipEntry entry = entries.nextElement();
                        String entryName = entry.getName();
                        if (entry.isDirectory() || !entryName.endsWith(".so")) {
                            continue;
                        }
                        boolean wanted;
                        if (chosenAbi != null) {
                            wanted = entryName.startsWith("lib/" + chosenAbi + "/");
                        } else {
                            // No lib/<abi>/ layout: accept root-level .so.
                            wanted = !entryName.contains("/");
                        }
                        if (!wanted) continue;
                        String fileName =
                                entryName.substring(entryName.lastIndexOf('/') + 1);
                        if (fileName.isEmpty()) continue;
                        File out = new File(destDir, fileName);
                        if (!out.isFile() || out.length() != entry.getSize()) {
                            destDir.mkdirs();
                            File tmp = new File(destDir,
                                    fileName + ".tmp-" + System.nanoTime());
                            InputStream in = zip.getInputStream(entry);
                            try {
                                FileOutputStream os = new FileOutputStream(tmp);
                                try {
                                    byte[] buffer = new byte[64 * 1024];
                                    int read;
                                    while ((read = in.read(buffer)) >= 0) {
                                        os.write(buffer, 0, read);
                                    }
                                } finally {
                                    os.close();
                                }
                            } finally {
                                in.close();
                            }
                            tmp.setReadable(true, false);
                            tmp.setExecutable(true, false);
                            if (out.exists()) out.delete();
                            if (!tmp.renameTo(out)) {
                                tmp.delete();
                                continue;
                            }
                        }
                        out.setReadable(true, false);
                        out.setExecutable(true, false);
                        extracted = true;
                        Log.i(TAG, "extracted native lib " + entryName
                                + " -> " + out.getAbsolutePath());
                    }
                } finally {
                    zip.close();
                }
            }
            if (extracted) {
                return destDir.getAbsolutePath()
                        + File.pathSeparator + dexPath;
            }
        } catch (Throwable t) {
            Log.w(TAG, "native lib extraction failed: " + readable(t));
        }
        return dexPath;
    }

    // ------------------------------------------------ Init hook with TCCL

    /**
     * Run the jar's Init hook (com.github.catvod.spider.Init) with
     * the jar loader as thread context class loader, as FongMi
     * hosts do. Records failures for later error messages instead
     * of swallowing them into Logcat only.
     */
    public static void initHook(ClassLoader loader, Context ctx, String jarPath) {
        initHookInternal(loader, ctx, jarPath, false);
    }

    /**
     * Serialised Init (v0.28.11): all jar Inits run one at a time
     * process-wide and never concurrently with a spider method /
     * instance creation on the same loader. [reinit] (pan-sync
     * credential change) only waits briefly and skips a busy
     * loader — instances were already evicted, so the next
     * creation re-reads prefs; re-running Init under a running
     * homeContent is exactly the crash shape being removed.
     * First-load Init waits longer; on timeout it records an
     * error instead of running concurrently.
     */
    private static void initHookInternal(ClassLoader loader, Context ctx,
                                         String jarPath, boolean reinit) {
        noteLoader(loader, jarPath);
        // Shell family + assets on disk before Init: Guard shells
        // may read payload files by path during Init (v0.28.13).
        if (jarPath != null && !jarPath.isEmpty()) {
            File jarFile = new File(jarPath);
            ShellInfo shell = shellOf(loader);
            if (shell.family == ShellFamily.UNKNOWN) {
                shell = identifyShell(jarFile, null);
                if (loader != null
                        && shell.family != ShellFamily.UNKNOWN) {
                    LOADER_SHELLS.put(loader, shell);
                }
                Log.i(TAG, "jar shell=" + shell.family + " ("
                        + shell.evidence + ") " + jarFile.getName());
            }
            extractJarAssets(ctx != null ? ctx : ensureContext(), jarFile);
        }
        syncHostState(ctx);
        long waitMs = reinit ? 2_000L : 30_000L;
        boolean initLocked = false;
        boolean loaderLocked = false;
        ReentrantLock lock = loaderLock(loader);
        try {
            initLocked = INIT_LOCK.tryLock(waitMs, TimeUnit.MILLISECONDS);
            if (initLocked) {
                loaderLocked = lock.tryLock(waitMs, TimeUnit.MILLISECONDS);
            }
            if (!initLocked || !loaderLocked) {
                String key =
                        String.valueOf(System.identityHashCode(loader));
                INIT_ERRORS.put(key, "spider Init 等待超时（同 jar 正忙），已跳过"
                        + (reinit ? "重初始化" : "初始化"));
                breadcrumbNative("spider-init",
                        "跳过（正忙）jar=" + jarName(jarPath)
                                + " reinit=" + reinit);
                return;
            }
            String jarIdentity = jarIdentity(jarPath);
            if (!reinit && jarIdentity != null
                    && INIT_DONE.contains(jarIdentity)) {
                breadcrumbNative("spider-init",
                        "跳过（本进程已Init）jar=" + jarName(jarPath));
                return;
            }
            breadcrumbNative("spider-init",
                    "开始 jar=" + jarName(jarPath) + " reinit=" + reinit);
            boolean initOk = initHookLocked(loader, ctx, jarPath);
            if (initOk && jarIdentity != null) {
                INIT_DONE.add(jarIdentity);
            }
            breadcrumbNative("spider-init",
                    "结束 jar=" + jarName(jarPath) + " reinit=" + reinit);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            breadcrumbNative("spider-init",
                    "中断 jar=" + jarName(jarPath));
        } finally {
            if (loaderLocked) lock.unlock();
            if (initLocked) INIT_LOCK.unlock();
        }
    }

    private static String jarIdentity(String jarPath) {
        if (jarPath == null || jarPath.isEmpty()) return null;
        File jar = new File(jarPath);
        return jarPath + "|" + jar.length() + "|" + jar.lastModified();
    }

    /** True when Init ran or no Init hook exists; false on failure. */
    private static boolean initHookLocked(ClassLoader loader, Context ctx,
                                       String jarPath) {
        String key = String.valueOf(System.identityHashCode(loader));
        ClassLoader previous = Thread.currentThread().getContextClassLoader();
        Thread.currentThread().setContextClassLoader(loader);
        try {
            Class<?> initClass;
            try {
                initClass = loader.loadClass("com.github.catvod.spider.Init");
            } catch (ClassNotFoundException e) {
                return true; // Most jars have no Init hook.
            }
            Method method = null;
            Object[] callArgs = null;
            // Preferred signatures, most specific first. Wex Guard
            // shells declare Init.init(Application) (MisaTV
            // SpiderHostPlugin.initShell, verified against
            // yagami-hue/MisaTV): without the Application overload
            // the hook never ran and the shell kept an empty
            // 配置中心 snapshot.
            Class<?>[][] signatures = new Class<?>[][]{
                    {android.app.Application.class},
                    {Context.class, String.class},
                    {Context.class},
                    {String.class},
                    {}
            };
            for (Class<?>[] signature : signatures) {
                for (Method candidate : initClass.getDeclaredMethods()) {
                    if (!candidate.getName().equals("init")
                            && !candidate.getName().equals("load")) {
                        continue;
                    }
                    if (!Modifier.isStatic(candidate.getModifiers())) continue;
                    Class<?>[] types = candidate.getParameterTypes();
                    if (types.length != signature.length) continue;
                    boolean match = true;
                    for (int i = 0; i < types.length; i++) {
                        if (types[i] != signature[i]) {
                            match = false;
                            break;
                        }
                    }
                    if (!match) continue;
                    method = candidate;
                    if (signature.length == 1
                            && signature[0] == android.app.Application.class) {
                        android.app.Application app = applicationObject(ctx);
                        if (app == null) { method = null; continue; }
                        callArgs = new Object[]{app};
                    } else if (signature.length == 2) {
                        callArgs = new Object[]{ctx, jarPath};
                    } else if (signature.length == 1
                            && signature[0] == Context.class) {
                        callArgs = new Object[]{ctx};
                    } else if (signature.length == 1) {
                        callArgs = new Object[]{jarPath};
                    } else {
                        callArgs = new Object[0];
                    }
                    break;
                }
                if (method != null) break;
            }
            if (method == null) return true;
            method.setAccessible(true);
            method.invoke(null, callArgs);
            INIT_ERRORS.remove(key);
            Log.i(TAG, "spider Init hook ok: " + initClass.getName()
                    + "." + method.getName());
            return true;
        } catch (Throwable t) {
            Throwable cause = unwrap(t);
            JarErrorKind kind = classifyShellFailure(cause);
            INIT_ERRORS.put(key, tagged(kind, readable(cause)));
            breadcrumbNative("spider-init",
                    "失败 jar=" + jarName(jarPath) + "："
                            + tagged(kind, readable(cause)));
            Log.w(TAG, "spider Init hook failed kind=" + kind.tag
                    + " shell=" + shellOf(loader).family + ": "
                    + readable(cause));
            return false;
        } finally {
            Thread.currentThread().setContextClassLoader(previous);
        }
    }


    /** Real Application for Guard Init.init(Application): the
     * Flutter applicationContext may be a ContextImpl wrapper, so
     * unwrap and fall back to ActivityThread.currentApplication
     * (same approach as MisaTV's applicationObject). */
    private static android.app.Application applicationObject(Context ctx) {
        try {
            if (ctx instanceof android.app.Application) {
                return (android.app.Application) ctx;
            }
            Context app = ctx == null ? null : ctx.getApplicationContext();
            if (app instanceof android.app.Application) {
                return (android.app.Application) app;
            }
            Context cur = ctx;
            for (int i = 0; i < 8 && cur != null; i++) {
                if (cur instanceof android.app.Application) {
                    return (android.app.Application) cur;
                }
                cur = cur instanceof android.content.ContextWrapper
                        ? ((android.content.ContextWrapper) cur).getBaseContext()
                        : null;
            }
            Class<?> at = Class.forName("android.app.ActivityThread");
            Method m = at.getDeclaredMethod("currentApplication");
            m.setAccessible(true);
            Object v = m.invoke(null);
            if (v instanceof android.app.Application) {
                return (android.app.Application) v;
            }
        } catch (Throwable ignored) {
        }
        return null;
    }

    // ------------------------------------------------ Guard factory fallback

    /**
     * Called from the createInstance patch when loadClass found no
     * spider class. Guard jars keep real classes in an encrypted
     * payload; after Init decrypts it, instances come from a
     * factory (DexNative.getSpider in the mainstream Guard
     * runtime) or the classes become loadable. Returns an
     * initialised spider instance, or throws with a detailed
     * message (including any Init failure) for the UI.
     */
    public static Object guardInstance(ClassLoader loader, String api,
                                       String ext, Context ctx)
            throws Exception {
        syncHostState(ctx);
        // Instance creation + spider init() serialised per loader
        // (v0.28.11): two sites of one jar creating instances at
        // once raced the Guard factory/shell statics.
        ReentrantLock lock = loaderLock(loader);
        boolean locked;
        try {
            locked = lock.tryLock(25, TimeUnit.SECONDS);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            throw new Exception("spider 实例创建被中断（api=" + api + "）");
        }
        if (!locked) {
            throw new Exception(
                    "spider jar 正忙（同 jar 其它站点执行中），请稍后再试");
        }
        try {
            breadcrumbNative("spider-create", "api=" + api);
            return guardInstanceLocked(loader, api, ext, ctx);
        } finally {
            lock.unlock();
        }
    }

    private static Object guardInstanceLocked(ClassLoader loader, String api,
                                              String ext, Context ctx)
            throws Exception {
        // Per-called-class family refinement: api name outranks
        // jar fingerprints for this call's probes/error tags.
        ShellInfo shell = identifyShellForLoader(loader, api);
        noteLoader(loader, jarPathForLoader(loader));
        String guardJarPath = jarPathForLoader(loader);
        if (guardJarPath != null) {
            extractJarAssets(ensureContext(), new File(guardJarPath));
        }
        Log.i(TAG, "create spider api=" + api + " shell="
                + shell.family + " (" + shell.evidence + ")");
        ClassLoader previous = Thread.currentThread().getContextClassLoader();
        Thread.currentThread().setContextClassLoader(loader);
        StringBuilder attempts = new StringBuilder();
        try {
            // Retry plain loadClass first: Init may have registered
            // the classes after the caller's first attempt.
            for (String candidate : classCandidates(api)) {
                try {
                    Class<?> cls = loader.loadClass(candidate);
                    Object instance = newInstance(cls);
                    initInstance(instance, ext, ctx);
                    return instance;
                } catch (ClassNotFoundException e) {
                    attempts.append(candidate).append(" 未找到；");
                } catch (Throwable t) {
                    attempts.append(candidate).append(" 失败：")
                            .append(readable(unwrap(t))).append("；");
                }
            }
            // Factory shapes.
            String name = api == null ? "" : api.trim();
            if (name.startsWith("csp_")) name = name.substring(4);
            String bare = name.endsWith("Guard")
                    ? name.substring(0, name.length() - 5) : name;
            Object[][] argSets = new Object[][]{
                    {api},
                    {name},
                    {bare},
                    {api, ctx},
                    {ctx, api},
                    {name, ext},
                    {api, ext},
                    {}
            };
            // Probe order by called-class family: aowu entry is
            // DexNative over assets/*.bin, wex/hyms Init first
            // after DexNative. Probing stays in this jar's loader.
            String[] factoryClasses = shell.family == ShellFamily.AOWU
                    ? new String[]{
                            "com.github.catvod.spider.DexNative",
                            "com.github.catvod.crawler.DexNative",
                            "com.github.catvod.spider.Init"}
                    : new String[]{
                            "com.github.catvod.spider.DexNative",
                            "com.github.catvod.spider.Init",
                            "com.github.catvod.crawler.DexNative"};
            String[] methodNames = {
                    "getSpider", "createSpider", "spider", "newSpider"
            };
            for (String factoryName : factoryClasses) {
                Class<?> factory;
                try {
                    factory = loader.loadClass(factoryName);
                } catch (Throwable t) {
                    continue;
                }
                List<Object> targets = new ArrayList<Object>();
                targets.add(null);
                for (String accessor : new String[]{"get", "getInstance", "instance"}) {
                    try {
                        Method m = findMethod(factory, accessor, 0, true);
                        if (m == null) continue;
                        m.setAccessible(true);
                        Object singleton = m.invoke(null);
                        if (singleton != null) targets.add(singleton);
                    } catch (Throwable ignored) {
                        // Not a singleton accessor.
                    }
                }
                for (Object target : targets) {
                    for (String methodName : methodNames) {
                        for (Method method : factory.getDeclaredMethods()) {
                            if (!method.getName().equals(methodName)) continue;
                            boolean isStatic =
                                    Modifier.isStatic(method.getModifiers());
                            if (target == null && !isStatic) continue;
                            for (Object[] args : argSets) {
                                if (method.getParameterTypes().length
                                        != args.length) {
                                    continue;
                                }
                                if (!typesMatch(method.getParameterTypes(), args)) {
                                    continue;
                                }
                                try {
                                    method.setAccessible(true);
                                    Object instance = method.invoke(
                                            isStatic ? null : target, args);
                                    if (instance != null) {
                                        Log.i(TAG, "guard factory created "
                                                + instance.getClass().getName()
                                                + " via " + factoryName
                                                + "." + methodName);
                                        initInstance(instance, ext, ctx);
                                        return instance;
                                    }
                                } catch (Throwable t) {
                                    attempts.append(factoryName).append('.')
                                            .append(methodName).append(" 失败：")
                                            .append(readable(unwrap(t)))
                                            .append("；");
                                }
                            }
                        }
                    }
                }
            }
        } finally {
            Thread.currentThread().setContextClassLoader(previous);
        }
        String initError = INIT_ERRORS.get(
                String.valueOf(System.identityHashCode(loader)));
        // Shell that refused Init never materialises payload
        // classes: report 壳拒绝, not 类缺失.
        JarErrorKind kind;
        if (initError != null && initError.contains(
                "【" + JarErrorKind.SHELL_REJECTED.tag + "】")) {
            kind = JarErrorKind.SHELL_REJECTED;
        } else if (initError != null) {
            kind = JarErrorKind.INIT_FAILED;
        } else {
            kind = JarErrorKind.CLASS_MISSING;
        }
        Log.w(TAG, "spider class missing api=" + api + " shell="
                + shell.family + " kind=" + kind.tag
                + " initError=" + initError);
        throw new Exception(tagged(kind,
                "jar 中找不到 spider 类（api=" + api + "，壳家族 "
                        + shell.family + "）"
                        + (initError != null
                                ? "；jar 的 Init 初始化曾失败：" + initError
                                : "")
                        + "；已尝试：" + attempts));
    }

    // ------------------------------------------------ TCCL-wrapped invocation

    /** Method.invoke with the instance's class loader as TCCL. */
    public static Object invokeWithTccl(Method method, Object target,
                                        Object[] args) throws Exception {
        // Pan credentials may have been synced (login) since the
        // instance was created; refresh before every spider call.
        // v0.28.10: fall back to the engine context field when
        // cachedContext was never filled, instead of silently
        // skipping sync on every call.
        if (cachedContext == null) {
            try {
                Object value = engineField("f");
                if (value instanceof Context) {
                    cachedContext =
                            ((Context) value).getApplicationContext();
                }
            } catch (Throwable ignored) {
            }
        }
        syncPanConfig(cachedContext);
        ClassLoader loader = target != null
                ? target.getClass().getClassLoader()
                : method.getDeclaringClass().getClassLoader();
        if (loader != null) lastUsedLoader = loader;
        // Per-loader serialisation (v0.28.11): spider methods of
        // one jar never overlap each other, Init, or instance
        // creation. Dart already serialises same-jar calls; this
        // also covers proxy/screening/native entry points Dart
        // cannot see. Bounded wait: a wedged call surfaces as a
        // readable busy error instead of piling up threads.
        ReentrantLock lock = loaderLock(loader);
        boolean locked;
        try {
            locked = lock.tryLock(25, TimeUnit.SECONDS);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            throw new Exception("spider 调用被中断（" + method.getName() + "）");
        }
        if (!locked) {
            throw new Exception(
                    "spider jar 正忙（同 jar 其它站点执行中），请稍后再试");
        }
        // v0.28.17 global serialisation (see GLOBAL_SPIDER_LOCK):
        // browsing methods never overlap across sites/jars.
        String methodName = method.getName();
        boolean globalLocked = false;
        if (!"playerContent".equals(methodName)
                && !"proxy".equals(methodName)) {
            try {
                globalLocked = GLOBAL_SPIDER_LOCK.tryLock(
                        45, TimeUnit.SECONDS);
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
                lock.unlock();
                throw new Exception(
                        "spider 调用被中断（" + methodName + "）");
            }
            if (!globalLocked) {
                lock.unlock();
                throw new Exception(
                        "spider jar 正忙（其它站点执行中），请稍后再试");
            }
        }
        ClassLoader previous = Thread.currentThread().getContextClassLoader();
        if (loader != null) {
            Thread.currentThread().setContextClassLoader(loader);
        }
        SPIDER_GATE.readLock().lock();
        try {
            if ("playerContent".equals(method.getName()) && target != null) {
                String flag = args != null && args.length > 0
                        && args[0] != null ? String.valueOf(args[0]) : "";
                skipDriveLoginGuard(target, loader, flag);
            }
            return method.invoke(target, args);
        } catch (OutOfMemoryError e) {
            throw new Exception(
                    "spider 内存不足（下载 Go 服务/大文件时），已中止本次调用，"
                            + "请重试或换线路");
        } catch (StackOverflowError e) {
            throw new Exception("spider 调用栈溢出，已中止本次调用");
        } catch (InvocationTargetException e) {
            // Preserve spider exceptions (auth msg etc.) as-is.
            Throwable cause = unwrap(e);
            if (cause instanceof Exception) throw (Exception) cause;
            throw new Exception("spider 调用失败：" + readable(cause));
        } catch (Throwable t) {
            // v0.28.6: any other Error from jar code (linkage,
            // native-lib load, class-init) must surface as a
            // readable playback failure, never crash the app.
            throw new Exception("spider 调用失败：" + readable(t));
        } finally {
            SPIDER_GATE.readLock().unlock();
            Thread.currentThread().setContextClassLoader(previous);
            if (globalLocked) GLOBAL_SPIDER_LOCK.unlock();
            lock.unlock();
        }
    }


    // ------------------------------------------------ drive login guard

    /**
     * Guard pan shells gate playerContent on their own QR-scan
     * state even when the host already injected a valid cookie
     * (MisaTV DriveLoginGuard, yagami-hue/MisaTV): flip the
     * Cloud_* static switch and pin the line flag field so the
     * shell proceeds to parse with the synced credential.
     * Best-effort reflection across the spider loader, TCCL and
     * the payload loader DexNative created; failures are silent.
     */
    private static void skipDriveLoginGuard(Object spider,
                                            ClassLoader primary,
                                            String flag) {
        String[] switches = {
                "com.github.catvod.spider.Cloud_quark",
                "com.github.catvod.spider.Cloud_uc",
                "com.github.catvod.spider.Cloud_ucpan",
                "com.github.catvod.spider.Cloud_baidu",
                "com.github.catvod.spider.Cloud_115",
                "com.github.catvod.spider.Cloud_ali",
                "com.github.catvod.spider.Cloud_thunder",
                "com.github.catvod.spider.Cloud_guangya",
        };
        String[][] lineFields = {
                {"com.github.catvod.spider.Cloud_quark", "N"},
                {"com.github.catvod.spider.merge.QB", "G4"},
                {"com.github.catvod.spider.Cloud_uc", "N"},
                {"com.github.catvod.spider.Cloud_ucpan", "N"},
                {"com.github.catvod.spider.Cloud_baidu", "N"},
        };
        java.util.LinkedHashSet<ClassLoader> loaders =
                new java.util.LinkedHashSet<ClassLoader>();
        addLoaderChain(loaders, spider.getClass().getClassLoader());
        addLoaderChain(loaders,
                Thread.currentThread().getContextClassLoader());
        addLoaderChain(loaders, primary);
        for (ClassLoader loader : new ArrayList<ClassLoader>(loaders)) {
            try {
                Class<?> dn = Class.forName(
                        "com.github.catvod.spider.DexNative", false, loader);
                java.lang.reflect.Field f = dn.getDeclaredField("loader");
                f.setAccessible(true);
                Object payload = f.get(null);
                if (payload instanceof ClassLoader) {
                    addLoaderChain(loaders, (ClassLoader) payload);
                }
            } catch (Throwable ignored) {
            }
        }
        for (String name : switches) {
            for (ClassLoader loader : loaders) {
                try {
                    Class<?> cls = Class.forName(name, true, loader);
                    java.lang.reflect.Field f = cls.getDeclaredField("tF");
                    if (f.getType() != boolean.class) continue;
                    f.setAccessible(true);
                    f.setBoolean(null, true);
                } catch (Throwable ignored) {
                }
            }
        }
        if (flag != null && !flag.isEmpty()) {
            for (String[] lf : lineFields) {
                for (ClassLoader loader : loaders) {
                    try {
                        Class<?> cls = Class.forName(lf[0], true, loader);
                        java.lang.reflect.Field f =
                                cls.getDeclaredField(lf[1]);
                        if (f.getType() != String.class) continue;
                        f.setAccessible(true);
                        f.set(null, flag);
                    } catch (Throwable ignored) {
                    }
                }
            }
        }
    }

    private static void addLoaderChain(
            java.util.Set<ClassLoader> out, ClassLoader loader) {
        ClassLoader cur = loader;
        for (int i = 0; i < 16 && cur != null && out.add(cur); i++) {
            try {
                cur = cur.getParent();
            } catch (Throwable t) {
                break;
            }
        }
    }

    // ------------------------------------------------ pan config sync

    private static volatile Context cachedContext = null;
    private static volatile String panSyncHash = null;
    // v0.28.16 switch-crash gate: spider/proxy invokes hold the
    // READ lock; a credential WRITE sync (prefs commit, cookie
    // file rewrite/delete, jar Prefers.put, instance evict)
    // holds the WRITE lock, so it can never run under an
    // in-flight Guard call. Before, sync ran before loaderLock
    // on every call and verify-failed made it rewrite+invoke
    // jar code concurrently with home/category calls -> native
    // shell crash on site switch once sync first succeeded.
    private static final ReentrantReadWriteLock SPIDER_GATE =
            new ReentrantReadWriteLock(true);
    private static volatile String panVerifyFailedHash = null;
    private static volatile String panSyncDiagSignature = null;
    private static volatile boolean panSyncReentering = false;

    private static final String PAN_SEED_KEY = "pan.thread_proxy_mode";

    /**
     * Every credential key sync may write; removed on logout.
     * Mirrors PanConfigSync.knownKeys (current + legacy + bare
     * drive ids). The seed key is not in this list.
     */
    private static final String[] PAN_KNOWN_KEYS = {
            "Wex_quark_cookie", "Wex_Quark_Cookie", "quark_cookie",
            "Wex_ucpan_cookie", "Wex_uc_cookie", "uc_cookie",
            "Wex_baidu_cookie", "baidu_cookie",
            "Wex_pan115_cookie", "Wex_115_cookie", "115_cookie",
            "Wex_ali_token", "Wex_alipan_token", "aliyun_token",
            "Wex_123_Login", "Wex_pan123_cookie", "123_cookie",
            "thunderCfg", "Wex_thunder_token",
            "Wex_pan189_cookie", "Wex_tianyi_cookie", "tianyi_cookie",
            "Wex_139_cookie", "Wex_ydyun_cookie", "139_cookie",
            "Wex_GuangYa_Cache", "Wex_guangya_token",
            // Extra Wex 配置中心 slots (PanConfigSync.prefKeys).
            "Wex_bili_cookie", "Wex_pan1me_cookie",
            "Wex_panlian_account", "Wex_guanying_cookie",
            "Wex_WoNiu4K_Cookie",
            // Legacy keys older versions wrote.
            "Wex_aliyun_token", "alitoken", "Wex_123_cookie",
            "Wex_xunlei_cookie", "xunlei_cookie",
            "Wex_guangya_cookie", "guangya_cookie",
            // Bare drive ids.
            "quark", "uc", "baidu", "pan115", "aliyun", "pan123",
            "xunlei", "tianyi", "mobile139", "guangya",
            "bilibili", "yihaopan", "panlian", "guazai", "woniu4k"
    };

    /** Known keys absent from values: that drive logged out (or
     * legacy), so every channel removes them — per-drive logout
     * cleanup, not only when all drives are gone. */
    private static List<String> panStaleKeys(Map<String, String> values) {
        List<String> stale = new ArrayList<String>();
        for (String key : PAN_KNOWN_KEYS) {
            if (!values.containsKey(key)) stale.add(key);
        }
        return stale;
    }

    /** Bare access_token from a JSON credential (迅雷/光鸭):
     * JSON without access_token yields "" rather than leaking
     * the whole JSON into a token file; non-JSON is already bare. */
    private static String bareAccessToken(String credential) {
        if (credential == null) return "";
        String trimmed = credential.trim();
        if (!trimmed.startsWith("{")) return credential;
        try {
            return new org.json.JSONObject(trimmed)
                    .optString("access_token", "").trim();
        } catch (Throwable t) {
            return "";
        }
    }

    /**
     * Preference files spiders may read pan credentials from.
     * Wex Guard spiders hardcode NewWexFnw_preferences; catvod
     * generic Prefers reads &lt;package&gt;_preferences. v0.28.5
     * wrote only the made-up spider_jar_prefers, which no spider
     * opens — the root cause of “[quark](auth) 还没有配置夸克
     * Cookie” despite 网盘页 login.
     */
    private static String[] panPrefFiles(Context ctx) {
        // Both spellings of every Wex name: getSharedPreferences
        // appends ".xml" only, so a spider opening
        // "NewWexFnw" reads NewWexFnw.xml while one opening
        // "NewWexFnw_preferences" reads
        // NewWexFnw_preferences.xml — writing only the suffixed
        // form (v0.28.7) misses the bare-name readers entirely.
        // The jar's own Prefers.put (see syncJarPrefers) covers
        // whatever name a bundled Prefers actually uses; this
        // list covers spiders that open a file directly.
        return new String[]{
                "NewWexFnw_preferences",
                "NewWexFnw",
                "AiWex_preferences",
                "AiWex",
                "WexFnw_preferences",
                "WexFnw",
                ctx.getPackageName() + "_preferences",
                "spider_jar_prefers"
        };
    }

    /** Cookie segment value, segment-exact (__pus != __puus). */
    private static String cookieSegment(String cookie, String name) {
        if (cookie == null) return null;
        for (String part : cookie.split(";")) {
            int eq = part.indexOf('=');
            if (eq <= 0) continue;
            if (part.substring(0, eq).trim().equals(name)) {
                return part.substring(eq + 1).trim();
            }
        }
        return null;
    }

    /**
     * Keep the spider-rotated __puus segment already in prefs:
     * quark/UC spiders rotate __puus and write it back, and
     * overwriting it with the stale login-time value breaks the
     * session. A differing existing __puus wins over synced.
     */
    static String mergeRotatedPuus(String synced, String existing) {
        if (existing == null || existing.isEmpty()) return synced;
        String rotated = cookieSegment(existing, "__puus");
        if (rotated == null || rotated.isEmpty()) return synced;
        if (rotated.equals(cookieSegment(synced, "__puus"))) return synced;
        List<String> parts = new ArrayList<String>();
        for (String part : synced.split(";")) {
            String trimmed = part.trim();
            if (!trimmed.isEmpty()) parts.add(trimmed);
        }
        boolean replaced = false;
        for (int i = 0; i < parts.size(); i++) {
            int eq = parts.get(i).indexOf('=');
            if (eq > 0 && parts.get(i).substring(0, eq).trim()
                    .equals("__puus")) {
                parts.set(i, "__puus=" + rotated);
                replaced = true;
            }
        }
        if (!replaced) parts.add("__puus=" + rotated);
        StringBuilder sb = new StringBuilder();
        for (String part : parts) {
            if (sb.length() > 0) sb.append("; ");
            sb.append(part);
        }
        return sb.toString();
    }

    /**
     * Entry point patched into the obfuscated engine's dispatch
     * (py.e) so credentials sync — and stale instances are
     * evicted — before the engine looks up a cached instance,
     * not only once a call is already running on it.
     */
    public static void syncPanConfigFromEngine() {
        try {
            Context ctx = cachedContext;
            if (ctx == null) {
                Object value = engineField("f");
                if (value instanceof Context) {
                    ctx = ((Context) value).getApplicationContext();
                }
            }
            if (ctx == null) return;
            syncHostState(ctx);
            syncPanConfig(ctx);
        } catch (Throwable t) {
            Log.w(TAG, "pan sync from engine failed: " + readable(t));
        }
    }

    /**
     * Write 网盘页 login credentials (cacheDir/pan_sync.json,
     * written by Dart as flat Wex_* preference keys) into every
     * preference file spiders read as 配置中心, and through each
     * loaded jar's own Prefers.put so the file that jar actually
     * opens is written whatever it is named. Called before spider
     * Init, instance creation, every spider invocation and every
     * proxy request, so login-then-play works without restart.
     *
     * v0.28.8 hardening after "pan-sync 已同步 quark:len=1488 but
     * [quark](auth) 还没有配置夸克 Cookie" on v0.28.7:
     * - No mtime throttle: the file is a few KB, so it is read and
     *   hashed on every call. An mtime-only check can skip a
     *   rewrite that lands in the same millisecond (or after a
     *   clock step) and then never retry.
     * - Hash-unchanged still verifies the target preferences
     *   actually hold the quark key and rewrites when they do
     *   not (self-heal after a failed first write or a prefs
     *   wipe), instead of trusting the in-memory hash.
     * - Credential changes evict cached instances including the
     *   FIRST sync in the process: v0.28.7 required a previous
     *   hash, so instances created before the first successful
     *   sync (browse first, log in after) kept their empty-cookie
     *   shell forever. Jar Init hooks are re-run too, because
     *   Guard shells may cache 配置中心 values in statics at Init
     *   time, which instance eviction alone does not refresh.
     * - commit() instead of apply(): spiders that read the
     *   shared_prefs XML file directly (bypassing the in-process
     *   SharedPreferences cache) must see the values on disk.
     * - Every call logs the outcome (executed / skipped + reason)
     *   and the quark key length read back from the target
     *   preferences; state changes also breadcrumb into
     *   mochiplay_errors.log, the log the user can export.
     *   Lengths only, never credential values.
     * A seed-only file (logout) removes every known credential key.
     */
    public static void syncPanConfig(Context ctx) {
        if (ctx == null) {
            panSyncDiag(null, "skip:no-context", -1, -1, 0);
            return;
        }
        installCrashHandler(ctx);
        try {
            // v0.28.14: Dart Directory.systemTemp is code_cache,
            // not cache — reading only cache/files missed the
            // sync file entirely and prefs were never written.
            File file = new File(ctx.getCodeCacheDir(), "pan_sync.json");
            if (!file.isFile()) {
                File filesCopy = new File(ctx.getCacheDir(), "pan_sync.json");
                if (filesCopy.isFile()) {
                    file = filesCopy;
                } else if (new File(ctx.getFilesDir(), "pan_sync.json").isFile()) {
                    file = new File(ctx.getFilesDir(), "pan_sync.json");
                } else {
                    panSyncDiag(ctx,
                            "skip:file-missing cache=" + file.getAbsolutePath()
                                    + " files=" + filesCopy.getAbsolutePath(),
                            quarkPrefLen(ctx), -1, 0);
                    return;
                }
            }
            if (file.length() > 1024 * 1024) {
                panSyncDiag(ctx, "skip:file-too-large len=" + file.length(),
                        quarkPrefLen(ctx), -1, 0);
                return;
            }
            String text = new String(readAllBytes(file), "UTF-8");
            org.json.JSONObject json = new org.json.JSONObject(text);
            Map<String, String> values =
                    new java.util.LinkedHashMap<String, String>();
            java.util.Iterator<String> keys = json.keys();
            while (keys.hasNext()) {
                String key = keys.next();
                String value = json.optString(key, "");
                if (!value.isEmpty()) values.put(key, value);
            }
            String hash = sha256Hex(text);
            boolean changed = !hash.equals(panSyncHash);
            int quarkInFile = lengthOf(values.get("Wex_quark_cookie"));
            // v0.28.16: unchanged+verified is a pure read fast
            // path — no cookie-file rewrite/delete, no jar
            // Prefers.put under in-flight calls. A verify
            // failure rewrites ONCE per hash; spiders write
            // their own keys (rotated __puus, thunderCfg, UC
            // token) back into prefs, so exact-match verify
            // can fail forever and must not loop rewrites.
            if (!changed && prefsHoldCredentials(ctx, values)) {
                panSyncDiag(ctx, "skip:unchanged-verified jarPrefers=0",
                        quarkPrefLen(ctx), quarkInFile, 0);
                return;
            }
            // Seed-only stale cleanup (v0.28.17) is exempt from
            // verify-failed-once: a spider may rewrite its own
            // thunderCfg after cleanup, and with no login the
            // removal must run again. It is removal-only and
            // gate-serialised, so it cannot storm.
            boolean seedOnly = values.size() <= 1;
            if (!changed && !seedOnly
                    && hash.equals(panVerifyFailedHash)) {
                panSyncDiag(ctx, "skip:verify-failed-once jarPrefers=0",
                        quarkPrefLen(ctx), quarkInFile, 0);
                return;
            }
            boolean gateLocked;
            try {
                gateLocked = SPIDER_GATE.writeLock()
                        .tryLock(10, TimeUnit.SECONDS);
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
                return;
            }
            if (!gateLocked) {
                panSyncDiag(ctx, "skip:sync-busy jarPrefers=0",
                        quarkPrefLen(ctx), quarkInFile, 0);
                return;
            }
            try {
            // Re-check under the write gate: another thread may
            // have completed this exact sync while we waited.
            changed = !hash.equals(panSyncHash);
            if (!changed && prefsHoldCredentials(ctx, values)) {
                panSyncDiag(ctx, "skip:unchanged-verified jarPrefers=0",
                        quarkPrefLen(ctx), quarkInFile, 0);
                return;
            }
            if (!changed) panVerifyFailedHash = hash;
            syncPanFiles(ctx, values);
            String reason = changed
                    ? (panSyncHash == null ? "write:first-sync" : "write:changed")
                    : "write:verify-failed";
            // Per-drive logout cleanup; each prefs file isolated
            // so one bad file cannot block the rest. Lengths /
            // key names only in logs, never credential values.
            List<String> staleKeys = panStaleKeys(values);
            for (String name : panPrefFiles(ctx)) {
                try {
                    SharedPreferences prefs = ctx.getSharedPreferences(
                            name, Context.MODE_PRIVATE);
                    SharedPreferences.Editor editor = prefs.edit();
                    for (String key : staleKeys) editor.remove(key);
                    // Current session credential verbatim to every
                    // channel; sync nonce is a rewrite signal, not
                    // a spider preference: skip it.
                    for (Map.Entry<String, String> entry
                            : values.entrySet()) {
                        if (SYNC_NONCE_KEY.equals(entry.getKey())) {
                            continue;
                        }
                        editor.putString(entry.getKey(),
                                entry.getValue());
                    }
                    if (!editor.commit()) {
                        Log.w(TAG, "pan config commit failed for "
                                + name);
                    }
                } catch (Throwable t) {
                    Log.w(TAG, "pan prefs sync failed file=" + name
                            + ": " + readable(t));
                }
            }
            if (!staleKeys.isEmpty()) {
                StringBuilder staleLog = new StringBuilder();
                for (String key : staleKeys) {
                    if (staleLog.length() > 0) staleLog.append(',');
                    staleLog.append(key);
                }
                Log.i(TAG, "pan stale keys removed: " + staleLog);
            }
            // Refresh the host Prefers stub in-memory map too.
            try {
                Class<?> prefers =
                        Class.forName("com.github.catvod.utils.Prefers");
                Object instance = prefers.getField("INSTANCE").get(null);
                try {
                    Method remove = prefers.getMethod("remove",
                            String.class);
                    for (String key : staleKeys) {
                        remove.invoke(instance, key);
                    }
                } catch (Throwable ignored) {
                    // No remove(): empty overwrite below via put.
                    Method putEmpty = prefers.getMethod(
                            "put", String.class, String.class);
                    for (String key : staleKeys) {
                        putEmpty.invoke(instance, key, "");
                    }
                }
                Method put = prefers.getMethod(
                        "put", String.class, String.class);
                for (Map.Entry<String, String> entry : values.entrySet()) {
                    if (SYNC_NONCE_KEY.equals(entry.getKey())) continue;
                    put.invoke(instance, entry.getKey(), entry.getValue());
                }
            } catch (Throwable ignored) {
            }
            // Write through each loaded jar's own Prefers as well:
            // that is the exact file/name the spider reads, even
            // when it is neither NewWexFnw* nor <package>_preferences.
            int jarPrefers = syncJarPrefers(values);
            // Record the hash before evict/re-init: re-running Init
            // re-enters syncPanConfig (via syncHostState), and the
            // unchanged-verified path above must absorb that call
            // instead of looping.
            panSyncHash = hash;
            int evicted = 0;
            if (changed && !panSyncReentering) {
                panSyncReentering = true;
                try {
                    evicted = evictEngineInstances();
                    // v0.28.15: no Init re-run during sync (site-switch
                    // crash: shell statics reset under in-flight calls).
                    // Evict only; next ensureJar inits after sync.
                } finally {
                    panSyncReentering = false;
                }
            }
            StringBuilder summary = new StringBuilder();
            for (Map.Entry<String, String> entry : values.entrySet()) {
                if (PAN_SEED_KEY.equals(entry.getKey())
                        || SYNC_NONCE_KEY.equals(entry.getKey())) {
                    continue;
                }
                if (summary.length() > 0) summary.append(' ');
                summary.append(entry.getKey()).append(":len=")
                        .append(entry.getValue().length());
            }
            Log.i(TAG, "pan config synced: "
                    + (summary.length() == 0 ? "(cleared)" : summary));
            panSyncDiag(ctx,
                    reason + " jarPrefers=" + jarPrefers
                            + " file=" + file.getAbsolutePath(),
                    quarkPrefLen(ctx), quarkInFile, evicted);
            prepareGoServiceDir(ctx);
            } finally {
                SPIDER_GATE.writeLock().unlock();
            }
        } catch (Throwable t) {
            Log.w(TAG, "pan config sync failed: " + readable(t));
            panSyncDiag(ctx, "fail:" + readable(t), quarkPrefLen(ctx), -1, 0);
        }
    }


    /**
     * Bare-cookie file channels (MisaTV SpiderEnv.sync +
     * SpiderHostPlugin.syncDriveInternal): wex files/TV family,
     * aowu dir, Pizazz tvbox-ext/TVBox JSON, fty
     * tvfan/Cloud-drive.txt and TVBox site-cookie files.
     * No keep-on-empty: an absent drive's files are deleted even
     * when other drives stay logged in. Writes are read back and
     * length-checked; logs carry lengths/file names only.
     */
    private static void syncPanFiles(Context ctx,
                                     Map<String, String> values) {
        try {
            Map<String, String> provider = new HashMap<String, String>();
            provider.put("quark", firstOf(values,
                    "Wex_quark_cookie", "quark_cookie", "quark"));
            provider.put("uc", firstOf(values,
                    "Wex_ucpan_cookie", "Wex_uc_cookie", "uc_cookie", "uc"));
            provider.put("baidu", firstOf(values,
                    "Wex_baidu_cookie", "baidu_cookie", "baidu"));
            provider.put("115", firstOf(values,
                    "Wex_pan115_cookie", "Wex_115_cookie", "115_cookie"));
            // Token files take the bare access_token, never the
            // thunderCfg / Wex_GuangYa_Cache JSON.
            provider.put("thunder", bareAccessToken(firstOf(values,
                    "Wex_thunder_token", "thunderCfg", "xunlei")));
            provider.put("guangya", bareAccessToken(firstOf(values,
                    "Wex_guangya_token", "Wex_GuangYa_Cache", "guangya")));
            provider.put("aliyun", firstOf(values,
                    "Wex_ali_token", "Wex_alipan_token", "aliyun"));
            provider.put("bili", firstOf(values, "Wex_bili_cookie"));
            // v0.28.27: provider names double as aowu .auth
            // stems; mirror Dart aowuAuthStems (mobile139/tianyi,
            // not pan139/pan189).
            provider.put("mobile139", firstOf(values,
                    "Wex_139_cookie", "Wex_ydyun_cookie", "139_cookie",
                    "mobile139"));
            provider.put("tianyi", firstOf(values,
                    "Wex_pan189_cookie", "Wex_tianyi_cookie",
                    "tianyi_cookie", "tianyi"));
            provider.put("pan123", firstOf(values,
                    "Wex_123_Login", "Wex_pan123_cookie", "123_cookie",
                    "pan123"));

            String[][] fileNames = {
                    {"quark", ".quarkcookie", "quark_cookie.txt"},
                    {"uc", ".ucpancookie", "uc_cookie.txt"},
                    {"baidu", ".baiducookie", "baidu_cookie.txt", "baidu.txt"},
                    {"115", ".115cookie", "115_cookie.txt", "115.txt"},
                    {"thunder", ".xunleitoken", ".xunleicookie",
                            "xunlei_token.txt", "xunlei_cookie.txt",
                            "xunlei.txt", ".thundertoken", "thunder_token.txt"},
                    {"guangya", ".guangyatoken", ".guangyacookie",
                            "guangya_token.txt", "guangya_cookie.txt",
                            "guangya.txt"},
                    {"bili", "bili_cookie.txt", ".bilicookie"},
                    {"aliyun", ".alitoken", "aliyun_token.txt",
                            "ali_token.txt"},
                    {"mobile139", ".139cookie", "139_cookie.txt"},
                    {"tianyi", ".189cookie", "189_cookie.txt",
                            "tianyi_cookie.txt"},
                    {"pan123", ".123cookie", "123_cookie.txt"},
            };
            java.util.LinkedHashSet<File> roots =
                    new java.util.LinkedHashSet<File>();
            File files = ctx.getFilesDir();
            if (files != null) {
                roots.add(new File(files, "TV"));
                roots.add(new File(files, "files/TV"));
                roots.add(new File(files, "TVBox"));
            }
            try {
                roots.add(ctx.getDir("TV", Context.MODE_PRIVATE));
            } catch (Throwable ignored) {
            }
            try {
                roots.add(new File(ctx.getDataDir(), "files/TV"));
            } catch (Throwable ignored) {
            }
            roots.add(new File(ctx.getCacheDir(), "TVBox"));
            roots.add(new File(ctx.getCacheDir(), "files/TV"));
            try {
                File ext = ctx.getExternalFilesDir(null);
                if (ext != null) {
                    roots.add(new File(ext, "TVBox"));
                    roots.add(new File(ext, "TV"));
                }
            } catch (Throwable ignored) {
            }
            for (String[] entry : fileNames) {
                String value = provider.get(entry[0]);
                for (File root : roots) {
                    for (int i = 1; i < entry.length; i++) {
                        writePanFile(new File(root, entry[i]), value);
                    }
                }
            }
            // aowu family: own dir; absent drive deletes cookie
            // files and .auth too (only our credential files).
            java.util.LinkedHashSet<File> aowu =
                    new java.util.LinkedHashSet<File>();
            if (files != null) {
                aowu.add(new File(files, "aowu"));
                aowu.add(new File(files, "files/aowu"));
            }
            aowu.add(new File(ctx.getCacheDir(), "files/aowu"));
            for (String[] entry : fileNames) {
                String value = provider.get(entry[0]);
                if (value == null) value = "";
                for (File root : aowu) {
                    for (int i = 1; i < entry.length; i++) {
                        writePanFile(new File(root, entry[i]), value);
                    }
                    if (value.isEmpty()) {
                        writePanFile(new File(root, entry[0] + ".auth"),
                                "");
                    } else {
                        String escaped = value.replace("\\", "\\\\")
                                .replace("\"", "\\\"");
                        writePanFile(new File(root, entry[0] + ".auth"),
                                "{\"cookie\":\"" + escaped
                                        + "\",\"value\":\"" + escaped
                                        + "\"}");
                    }
                }
            }
            // Pizazz JSON channel: cookie + nickname/member_type.
            File pizazz = new File(ctx.getCacheDir(), "tvbox-ext/TVBox");
            String[][] pizazzNames = {
                    {"quark", "quark_cookie.txt"},
                    {"uc", "uc_cookie.txt"},
                    {"baidu", "baidu.txt"},
                    {"aliyun", "aliyun.txt"},
                    {"pan123", "123_cookie.txt"},
                    {"tianyi", "189_cookie.txt"},
                    {"mobile139", "139_cookie.txt"},
            };
            for (String[] entry : pizazzNames) {
                String value = provider.get(entry[0]);
                File file = new File(pizazz, entry[1]);
                if (value == null || value.isEmpty()) {
                    writePanFile(file, "");
                    continue;
                }
                try {
                    org.json.JSONObject obj = new org.json.JSONObject();
                    if (file.isFile()) {
                        try {
                            obj = new org.json.JSONObject(
                                    new String(readAllBytes(file), "UTF-8"));
                        } catch (Throwable ignored) {
                            obj = new org.json.JSONObject();
                        }
                    }
                    obj.put("cookie", value);
                    if (obj.optString("nickname").isEmpty()) {
                        obj.put("nickname", "MochiPlay");
                    }
                    if (obj.optString("member_type").isEmpty()) {
                        obj.put("member_type", "1");
                    }
                    writePanFile(file, obj.toString());
                } catch (Throwable ignored) {
                }
            }
            // fty Cloud-drive.txt + TVBox site-cookie files.
            if (files != null) {
                try {
                    File cd = new File(files, "tvfan/Cloud-drive.txt");
                    org.json.JSONObject obj = new org.json.JSONObject();
                    if (cd.isFile()) {
                        try {
                            obj = new org.json.JSONObject(
                                    new String(readAllBytes(cd), "UTF-8"));
                        } catch (Throwable ignored) {
                            obj = new org.json.JSONObject();
                        }
                    }
                    String[][] cdKeys = {
                            {"quark", "quarkCookie"}, {"uc", "ucCookie"},
                            {"baidu", "baiduCookie"}, {"115", "115Cookie"},
                            {"bili", "biliCookie"},
                            {"thunder", "xunleiToken"},
                            {"guangya", "guangyaToken"},
                            {"aliyun", "aliyunToken"},
                            {"pan123", "123Cookie"},
                            {"tianyi", "189Cookie"},
                            {"mobile139", "139Cookie"},
                    };
                    for (String[] kv : cdKeys) {
                        obj.remove(kv[1]);
                        String v = provider.get(kv[0]);
                        if (v != null && !v.isEmpty()) obj.put(kv[1], v);
                    }
                    writePanFile(cd, obj.toString());
                } catch (Throwable ignored) {
                }
                // Logged-out drive: file deleted, not left as an
                // empty/stale cookie for spiders to read.
                File tvbox = new File(files, "TVBox");
                writePanFile(new File(tvbox, "bili_cookie.txt"),
                        provider.get("bili"));
                writePanFile(new File(tvbox, "115.txt"),
                        provider.get("115"));
                writePanFile(new File(tvbox, "xunlei_token.txt"),
                        provider.get("thunder"));
                writePanFile(new File(tvbox, "guangya_token.txt"),
                        provider.get("guangya"));
                writePanFile(new File(tvbox, "aliyun_token.txt"),
                        provider.get("aliyun"));
                writePanFile(new File(tvbox, "123_cookie.txt"),
                        provider.get("pan123"));
                writePanFile(new File(tvbox, "189_cookie.txt"),
                        provider.get("tianyi"));
                writePanFile(new File(tvbox, "139_cookie.txt"),
                        provider.get("mobile139"));
            }
        } catch (Throwable t) {
            Log.w(TAG, "pan file sync failed: " + readable(t));
        }
    }

    private static String firstOf(Map<String, String> values,
                                  String... keys) {
        for (String key : keys) {
            String v = values.get(key);
            if (v != null && !v.isEmpty()) return v;
        }
        return "";
    }

    /** Write credential file, or delete when empty; read back
     * and length-check. Logs: file name + lengths only. */
    private static void writePanFile(File file, String value) {
        try {
            if (value == null || value.isEmpty()) {
                if (file.exists() && !file.delete()) {
                    Log.w(TAG, "pan file delete failed: "
                            + file.getName());
                }
                return;
            }
            File parent = file.getParentFile();
            if (parent != null) parent.mkdirs();
            byte[] bytes = value.getBytes("UTF-8");
            FileOutputStream out = new FileOutputStream(file);
            try {
                out.write(bytes);
                out.flush();
            } finally {
                out.close();
            }
            int actual;
            try {
                actual = readAllBytes(file).length;
            } catch (Throwable t) {
                actual = -1;
            }
            if (actual != bytes.length) {
                Log.w(TAG, "pan file verify failed: " + file.getName()
                        + " expectedLen=" + bytes.length
                        + " actualLen=" + actual);
            }
        } catch (Throwable t) {
            Log.w(TAG, "pan file write failed: " + file.getName()
                    + " " + readable(t));
        }
    }

    private static void deleteQuiet(File file) {
        try {
            if (file.exists()) file.delete();
        } catch (Throwable ignored) {
        }
    }

    private static byte[] readAllBytes(File file) throws Exception {
        InputStream in = new FileInputStream(file);
        try {
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            byte[] buf = new byte[8192];
            int n;
            while ((n = in.read(buf)) >= 0) out.write(buf, 0, n);
            return out.toByteArray();
        } finally {
            in.close();
        }
    }

    private static int lengthOf(String value) {
        return value == null ? -1 : value.length();
    }

    /** Length of Wex_quark_cookie read back from the primary
     * target file, -1 when absent. Never the value. */
    private static int quarkPrefLen(Context ctx) {
        try {
            String value = ctx.getSharedPreferences(
                    "NewWexFnw_preferences", Context.MODE_PRIVATE)
                    .getString("Wex_quark_cookie", null);
            return lengthOf(value);
        } catch (Throwable t) {
            return -1;
        }
    }

    /**
     * True when the primary target files already hold every
     * synced credential (length match is enough: values are
     * never compared or logged). A seed-only (logout) file
     * verifies when the quark key is gone.
     */
    private static boolean prefsHoldCredentials(
            Context ctx, Map<String, String> values) {
        // v0.28.16: verify ONLY the primary Wex table and only
        // that synced credential keys are present non-empty.
        // Exact equality across two files + stale-key absence
        // failed forever once spiders wrote rotated __puus /
        // their own thunderCfg/UC-token keys back, causing a
        // full rewrite (prefs commit + cookie files + jar
        // Prefers.put) on every spider call, concurrent with
        // in-flight Guard calls -> switch crash. Logout
        // cleanup still runs on the changed-hash write path.
        try {
            SharedPreferences prefs = ctx.getSharedPreferences(
                    "NewWexFnw_preferences", Context.MODE_PRIVATE);
            boolean any = false;
            for (Map.Entry<String, String> entry : values.entrySet()) {
                if (PAN_SEED_KEY.equals(entry.getKey())
                        || SYNC_NONCE_KEY.equals(entry.getKey())) {
                    continue;
                }
                any = true;
                String held = prefs.getString(entry.getKey(), null);
                if (held == null || held.isEmpty()) return false;
            }
            if (!any) {
                // v0.28.17 seed-only (no login): ANY known
                // credential key still held is stale residue
                // (log: stale=thunderCfg survived every sync
                // because only Wex_quark_cookie was checked).
                // Returning false routes to the write path,
                // which removes every stale key.
                for (String key : PAN_KNOWN_KEYS) {
                    String held = prefs.getString(key, null);
                    if (held != null && !held.isEmpty()) return false;
                }
                return true;
            }
            return true;
        } catch (Throwable t) {
            return false;
        }
    }

    /**
     * Put every synced key through each loaded jar's own
     * com.github.catvod.utils.Prefers (child-first loaders bundle
     * their own copy, which may open a file name the host list
     * does not guess). Returns how many jar Prefers accepted the
     * write. Best effort per loader.
     */
    private static int syncJarPrefers(Map<String, String> values) {
        int done = 0;
        for (ClassLoader loader : engineLoadersSnapshot()) {
            try {
                Class<?> prefers = loader.loadClass(
                        "com.github.catvod.utils.Prefers");
                if (prefers.getClassLoader() != loader) {
                    continue; // Host stub copy; already written above.
                }
                Method put = null;
                for (Method candidate : prefers.getDeclaredMethods()) {
                    if (!candidate.getName().equals("put")
                            || !Modifier.isStatic(candidate.getModifiers())
                            || candidate.getParameterTypes().length != 2
                            || candidate.getParameterTypes()[0] != String.class) {
                        continue;
                    }
                    Class<?> second = candidate.getParameterTypes()[1];
                    if (second == String.class || second == Object.class) {
                        put = candidate;
                        if (second == String.class) break;
                    }
                }
                if (put == null) continue;
                put.setAccessible(true);
                // Per-drive removal through the jar's own Prefers
                // too, even when other drives remain logged in.
                Method remove = null;
                for (Method candidate : prefers.getDeclaredMethods()) {
                    if (candidate.getName().equals("remove")
                            && Modifier.isStatic(candidate.getModifiers())
                            && candidate.getParameterTypes().length == 1
                            && candidate.getParameterTypes()[0]
                                    == String.class) {
                        remove = candidate;
                        break;
                    }
                }
                for (String key : panStaleKeys(values)) {
                    if (remove != null) {
                        remove.setAccessible(true);
                        remove.invoke(null, key);
                    } else {
                        put.invoke(null, key, "");
                    }
                }
                for (Map.Entry<String, String> entry : values.entrySet()) {
                    if (SYNC_NONCE_KEY.equals(entry.getKey())) continue;
                    put.invoke(null, entry.getKey(), entry.getValue());
                }
                done++;
            } catch (Throwable t) {
                Log.w(TAG, "jar Prefers sync failed: "
                        + readable(unwrap(t)));
            }
        }
        return done;
    }

    /**
     * Re-run each loaded jar's Init hook after a credential
     * change so statics that cache 配置中心 values at Init time
     * re-read the preferences just written. Best effort: a jar
     * whose Init cannot re-run keeps its previous state and the
     * failure is logged by initHook.
     */
    private static void reinitEngineLoaders(Context ctx) {
        Object loaders = engineField("g");
        if (!(loaders instanceof Map)) return;
        List<Map.Entry<?, ?>> entries =
                new ArrayList<Map.Entry<?, ?>>();
        Object lock = engineField("j");
        if (lock != null) {
            synchronized (lock) {
                entries.addAll(((Map<?, ?>) loaders).entrySet());
            }
        } else {
            entries.addAll(((Map<?, ?>) loaders).entrySet());
        }
        for (Map.Entry<?, ?> entry : entries) {
            if (!(entry.getValue() instanceof ClassLoader)) continue;
            String key = String.valueOf(entry.getKey());
            int bar = key.indexOf('|');
            String jarPath = bar > 0 ? key.substring(0, bar) : key;
            initHookInternal((ClassLoader) entry.getValue(), ctx,
                    jarPath, true);
        }
    }

    /**
     * Diagnostic for every sync decision: logcat always, plus a
     * breadcrumb in cacheDir/mochiplay_errors.log (the file Dart
     * breadcrumbs pan-sync into and the user exports from
     * 设置 → 错误日志) whenever the state signature changes, so
     * the exported log shows whether native ran, why it skipped,
     * and the quark key length actually present in the target
     * preferences. Lengths and paths only, never values.
     */
    private static void panSyncDiag(Context ctx, String reason,
                                    int quarkInPrefs, int quarkInFile,
                                    int evicted) {
        String detail = reason
                + " quarkPrefLen=" + quarkInPrefs
                + " quarkFileLen=" + quarkInFile
                + " evicted=" + evicted;
        Log.i(TAG, "pan-sync " + detail);
        if (ctx == null) return;
        if (detail.equals(panSyncDiagSignature)) return;
        panSyncDiagSignature = detail;
        try {
            File log = new File(ctx.getCodeCacheDir(), "mochiplay_errors.log");
            if (log.isFile() && log.length() > 512 * 1024) return;
            String line = "[" + new java.util.Date().toInstant().toString()
                    + "] breadcrumb: pan-sync-native " + detail + "\n---\n";
            FileOutputStream out = new FileOutputStream(log, true);
            try {
                out.write(line.getBytes("UTF-8"));
                out.flush();
            } finally {
                out.close();
            }
        } catch (Throwable ignored) {
            // Diagnostics must never break playback.
        }
    }
    private static String sha256Hex(String text) throws Exception {
        java.security.MessageDigest digest =
                java.security.MessageDigest.getInstance("SHA-256");
        byte[] hash = digest.digest(text.getBytes("UTF-8"));
        StringBuilder sb = new StringBuilder();
        for (byte b : hash) sb.append(String.format("%02x", b));
        return sb.toString();
    }

    // ------------------------------------------------ engine reflection

    /**
     * The obfuscated engine (py in this build) owns the instance
     * and loader caches: g=loaders, h=instances, i=instanceLocks,
     * j=cacheLock, k=lastUsedInstance, f=appContext. Field names
     * are build-specific; every access is best-effort so a rename
     * degrades to the old behaviour instead of crashing.
     */
    private static Object engineField(String name) {
        try {
            Class<?> engine = Class.forName("py");
            java.lang.reflect.Field field = engine.getDeclaredField(name);
            field.setAccessible(true);
            return field.get(null);
        } catch (Throwable t) {
            return null;
        }
    }

    private static void setEngineField(String name, Object value) {
        try {
            Class<?> engine = Class.forName("py");
            java.lang.reflect.Field field = engine.getDeclaredField(name);
            field.setAccessible(true);
            field.set(null, value);
        } catch (Throwable ignored) {
        }
    }

    @SuppressWarnings("unchecked")
    private static int evictEngineInstances() {
        Object instances = engineField("h");
        Object lock = engineField("j");
        int count = 0;
        if (instances instanceof Map) {
            if (lock != null) {
                synchronized (lock) {
                    count = ((Map<?, ?>) instances).size();
                    ((Map<?, ?>) instances).clear();
                }
            } else {
                count = ((Map<?, ?>) instances).size();
                ((Map<?, ?>) instances).clear();
            }
        }
        setEngineField("k", null);
        return count;
    }

    @SuppressWarnings("unchecked")
    private static List<Map.Entry<?, ?>> engineInstancesSnapshot() {
        Object instances = engineField("h");
        List<Map.Entry<?, ?>> out = new ArrayList<Map.Entry<?, ?>>();
        if (instances instanceof Map) {
            Object lock = engineField("j");
            if (lock != null) {
                synchronized (lock) {
                    out.addAll(((Map<?, ?>) instances).entrySet());
                }
            } else {
                out.addAll(((Map<?, ?>) instances).entrySet());
            }
        }
        return out;
    }

    private static List<ClassLoader> engineLoadersSnapshot() {
        Object loaders = engineField("g");
        List<ClassLoader> out = new ArrayList<ClassLoader>();
        if (loaders instanceof Map) {
            Object lock = engineField("j");
            List<Object> values;
            if (lock != null) {
                synchronized (lock) {
                    values = new ArrayList<Object>(
                            ((Map<?, ?>) loaders).values());
                }
            } else {
                values = new ArrayList<Object>(
                        ((Map<?, ?>) loaders).values());
            }
            for (Object value : values) {
                if (value instanceof ClassLoader) {
                    out.add((ClassLoader) value);
                }
            }
        }
        return out;
    }

    /**
     * Some spiders download a Go proxy binary into the spider
     * directory and exec it. Android targetSdk 29+ forbids exec
     * from writable app data (W^X) on many devices, so that path
     * may still fail inside the spider — but the directory must
     * at least exist with sane permissions, and failures must
     * surface as spider errors, not crashes (OOM guard above).
     */
    private static void prepareGoServiceDir(Context ctx) {
        try {
            File dir = new File(new File(ctx.getFilesDir(), "spider"), "go");
            if (!dir.exists()) dir.mkdirs();
            dir.setReadable(true, false);
            dir.setWritable(true, false);
            dir.setExecutable(true, false);
        } catch (Throwable ignored) {
        }
    }

    /** Constructor.newInstance with the class's loader as TCCL. */
    public static Object newInstanceWithTccl(Constructor<?> constructor)
            throws Exception {
        // Credentials must be in prefs before the shell is built:
        // Guard shells read 配置中心 into memory at init/construct.
        syncPanConfig(cachedContext);
        ClassLoader loader =
                constructor.getDeclaringClass().getClassLoader();
        if (loader != null) lastUsedLoader = loader;
        ReentrantLock lock = loaderLock(loader);
        boolean locked;
        try {
            locked = lock.tryLock(25, TimeUnit.SECONDS);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            throw new Exception("spider 实例创建被中断");
        }
        if (!locked) {
            throw new Exception(
                    "spider jar 正忙（同 jar 其它站点执行中），请稍后再试");
        }
        ClassLoader previous = Thread.currentThread().getContextClassLoader();
        if (loader != null) {
            Thread.currentThread().setContextClassLoader(loader);
        }
        try {
            return constructor.newInstance();
        } catch (Throwable t) {
            Throwable cause = unwrap(t);
            if (cause instanceof Exception) throw (Exception) cause;
            throw new Exception("spider 实例创建失败：" + readable(cause));
        } finally {
            Thread.currentThread().setContextClassLoader(previous);
            lock.unlock();
        }
    }

    /**
     * The classes2 catvod stubs are a second copy of the host ABI
     * (the classes.dex copy was renamed by R8, which is why jar
     * code could not link against it). Their static host state
     * starts empty, so fill context + proxy starter here. The
     * proxy starter delegates reflectively to the obfuscated
     * engine's ensureProxyServer (py.g in this build).
     */
    private static volatile boolean hostStateSynced = false;

    private static void syncHostState(final Context ctx) {
        if (ctx == null) return;
        cachedContext = ctx.getApplicationContext();
        // SpiderHostState.context first (v0.28.8): syncPanConfig
        // writes through the host Prefers stub, whose prefs()
        // needs this context — syncing before it was set left
        // the stub with only its in-memory map, which getString
        // then ignored once a context existed.
        try {
            Class<?> state = Class.forName(
                    "com.github.catvod.utils.SpiderHostState");
            Object instance = state.getField("INSTANCE").get(null);
            java.lang.reflect.Field contextField =
                    state.getDeclaredField("context");
            contextField.setAccessible(true);
            if (contextField.get(instance) == null) {
                contextField.set(instance, cachedContext);
            }
        } catch (Throwable ignored) {
        }
        syncPanConfig(cachedContext);
        if (hostStateSynced) return;
        synchronized (SpiderNativeFix.class) {
            if (hostStateSynced) return;
            try {
                Class<?> state = Class.forName(
                        "com.github.catvod.utils.SpiderHostState");
                Object instance = state.getField("INSTANCE").get(null);
                try {
                    Class<?> function0 = Class.forName(
                            "kotlin.jvm.functions.Function0");
                    Object starter = java.lang.reflect.Proxy.newProxyInstance(
                            SpiderNativeFix.class.getClassLoader(),
                            new Class<?>[]{function0},
                            new java.lang.reflect.InvocationHandler() {
                                @Override
                                public Object invoke(Object proxy, Method method,
                                                     Object[] args)
                                        throws Throwable {
                                    if (method.getName().equals("invoke")) {
                                        try {
                                            Class<?> engine =
                                                    Class.forName("py");
                                            Method ensure = engine
                                                    .getDeclaredMethod("g");
                                            ensure.setAccessible(true);
                                            // py.g() is an instance method
                                            // on the engine singleton py.a;
                                            // invoking with a null receiver
                                            // always failed and spiders got
                                            // an empty proxy base (v0.28.3).
                                            java.lang.reflect.Field singletonField =
                                                    engine.getDeclaredField("a");
                                            singletonField.setAccessible(true);
                                            Object singleton =
                                                    singletonField.get(null);
                                            Object url = ensure.invoke(singleton);
                                            return url != null
                                                    && !url.toString().isEmpty()
                                                    ? url
                                                    : "http://127.0.0.1:9978/proxy";
                                        } catch (Throwable t) {
                                            Log.w(TAG, "proxy starter failed: "
                                                    + readable(unwrap(t)));
                                            return "http://127.0.0.1:9978/proxy";
                                        }
                                    }
                                    if (method.getName().equals("toString")) {
                                        return "SpiderNativeFix.proxyStarter";
                                    }
                                    if (method.getName().equals("hashCode")) {
                                        return System.identityHashCode(proxy);
                                    }
                                    if (method.getName().equals("equals")) {
                                        return proxy == args[0];
                                    }
                                    return null;
                                }
                            });
                    java.lang.reflect.Field starterField =
                            state.getDeclaredField("proxyStarter");
                    starterField.setAccessible(true);
                    starterField.set(instance, starter);
                } catch (Throwable t) {
                    Log.w(TAG, "proxy starter sync failed: "
                            + readable(unwrap(t)));
                }
                hostStateSynced = true;
                Log.i(TAG, "catvod host state synced");
            } catch (Throwable t) {
                Log.w(TAG, "host state sync failed: " + readable(unwrap(t)));
            }
        }
    }


    // ------------------------------------------------ local proxy

    /** HTTP-status-carrying proxy dispatch failure. */
    private static final class ProxyHttpException extends Exception {
        final int code;
        ProxyHttpException(int code, String message) {
            super(message);
            this.code = code;
        }
    }

    /** Range relay plan: effective is what spider sees. */
    private static final class RangePlan {
        final String original;
        final String effective;
        final boolean synthesized;
        final boolean clamped;
        RangePlan(String original, String effective,
                  boolean synthesized, boolean clamped) {
            this.original = original;
            this.effective = effective;
            this.synthesized = synthesized;
            this.clamped = clamped;
        }
    }

    /** First-segment Range clamp: no Range -> synthesise
     * bytes=0-(8MiB-1); bytes=0-/oversized first segment ->
     * clamp end. Later/suffix/multi-range, If-Range and
     * do=ck/js/py pass through untouched. */
    private static RangePlan planRange(Map<String, String> params) {
        String original = params.get("range");
        String doValue = params.get("do");
        doValue = doValue == null ? null : doValue.toLowerCase();
        String ifRange = params.get("if-range");
        if ("ck".equals(doValue) || "js".equals(doValue)
                || "py".equals(doValue)
                || (ifRange != null && !ifRange.isEmpty())) {
            return new RangePlan(original, original, false, false);
        }
        if (original == null || original.isEmpty()) {
            return new RangePlan(null,
                    "bytes=0-" + (FIRST_SEGMENT_BYTES - 1), true, true);
        }
        long[] parsed = parseSingleRange(original, null);
        if (parsed == null) {
            return new RangePlan(original, original, false, false);
        }
        if (parsed[0] == 0
                && (parsed[1] < 0 || parsed[1] >= FIRST_SEGMENT_BYTES)) {
            return new RangePlan(original,
                    "bytes=0-" + (FIRST_SEGMENT_BYTES - 1), false, true);
        }
        return new RangePlan(original, original, false, false);
    }

    /**
     * Full proxy connection handler (v0.28.13 mirror), patched
     * into the obfuscated engine's proxy runnable. Parameter
     * merge order is the FongMi contract: query <- request
     * headers (lower-cased) <- multipart/form body fields.
     * Dispatch: siteKey instance -> do=js/do=py runtime (501
     * when none) -> recent jar static Proxy then other jars ->
     * most recently used instance. do=ck passes through to the
     * jar first, host "ok" only as fallback.
     */
    public static void handleProxyConnection(Socket socket) {
        try {
            socket.setSoTimeout(30000);
            InputStream input = socket.getInputStream();
            byte[] headerBytes = readUntilHeaderEnd(input);
            if (headerBytes.length == 0) return;
            String headerText = new String(headerBytes, "UTF-8");
            String[] lines = headerText.split("\r\n");
            if (lines.length == 0) return;
            String[] requestParts = lines[0].split(" ");
            if (requestParts.length < 2) return;
            String method = requestParts[0].toUpperCase();
            String target = requestParts[1];
            int q = target.indexOf('?');
            String query = q >= 0 ? target.substring(q + 1) : "";
            // Stage 1: query parameters.
            HashMap<String, String> params = new HashMap<String, String>();
            for (String pair : query.split("&")) {
                if (pair.isEmpty()) continue;
                int eq = pair.indexOf('=');
                String rawKey = eq >= 0 ? pair.substring(0, eq) : pair;
                String rawValue = eq >= 0 ? pair.substring(eq + 1) : "";
                params.put(urlDecode(rawKey), urlDecode(rawValue));
            }
            // Stage 2: all request headers, lower-cased keys,
            // overwriting query values.
            HashMap<String, String> headers =
                    new HashMap<String, String>();
            for (int i = 1; i < lines.length; i++) {
                int colon = lines[i].indexOf(':');
                if (colon <= 0) continue;
                String name = lines[i].substring(0, colon).trim()
                        .toLowerCase();
                if (name.isEmpty()) continue;
                headers.put(name, lines[i].substring(colon + 1).trim());
            }
            params.putAll(headers);
            // Request body (stage 3 merges after headers).
            int contentLength = 0;
            try {
                String cl = headers.get("content-length");
                if (cl != null) contentLength = Integer.parseInt(cl.trim());
            } catch (NumberFormatException ignored) {
            }
            String transferEncoding = headers.get("transfer-encoding");
            boolean chunkedRequest = transferEncoding != null
                    && transferEncoding.toLowerCase().contains("chunked");
            if (contentLength > MAX_PROXY_BODY_BYTES) {
                writeProxyResponse(socket, new ProxyParts(413,
                        "text/plain; charset=utf-8",
                        "proxy request body too large".getBytes("UTF-8"),
                        null, new HashMap<String, String>()), null, false);
                return;
            }
            String expect = headers.get("expect");
            if (expect != null
                    && expect.toLowerCase().contains("100-continue")) {
                socket.getOutputStream().write(
                        "HTTP/1.1 100 Continue\r\n\r\n".getBytes("UTF-8"));
                socket.getOutputStream().flush();
            }
            byte[] bodyBytes;
            if (chunkedRequest) {
                bodyBytes = readChunkedBody(input);
            } else if (contentLength > 0) {
                bodyBytes = readExactBody(input, contentLength);
            } else {
                bodyBytes = new byte[0];
            }
            if (bodyBytes == null) {
                writeProxyResponse(socket, new ProxyParts(413,
                        "text/plain; charset=utf-8",
                        "proxy request body too large".getBytes("UTF-8"),
                        null, new HashMap<String, String>()), null, false);
                return;
            }
            // Stage 3: multipart/form fields overwrite query+headers.
            mergeProxyBody(params, headers.get("content-type"), bodyBytes);
            RangePlan rangePlan = planRange(params);
            if (rangePlan.effective != null) {
                params.put("range", rangePlan.effective);
            }
            if (rangePlan.clamped) {
                Log.i(TAG, "proxy range "
                        + (rangePlan.synthesized ? "synthesized" : "clamped")
                        + " " + rangePlan.original + " -> "
                        + rangePlan.effective);
            }
            ProxyParts parts;
            if ("ck".equals(params.get("do"))) {
                // do=ck liveness probe: pass through to the jar
                // first; only when no jar answers 2xx does the
                // host fall back to exactly "ok".
                ProxyParts jarParts = null;
                try {
                    jarParts = proxyResultParts(invokeProxy(params));
                } catch (Throwable t) {
                    Log.i(TAG, "proxy do=ck jar passthrough "
                            + "unanswered: " + readable(unwrap(t)));
                }
                if (jarParts != null
                        && jarParts.code >= 200 && jarParts.code <= 299) {
                    Log.i(TAG, "proxy do=ck answered by jar code="
                            + jarParts.code);
                    parts = jarParts;
                } else {
                    if (jarParts != null && jarParts.bodyStream != null) {
                        try {
                            jarParts.bodyStream.close();
                        } catch (Throwable ignored) {
                        }
                    }
                    parts = new ProxyParts(200,
                            "text/plain; charset=utf-8",
                            "ok".getBytes("UTF-8"), null,
                            new HashMap<String, String>());
                }
            } else {
                try {
                    syncPanConfigFromEngine();
                    parts = proxyResultParts(invokeProxy(params));
                } catch (ProxyHttpException t) {
                    parts = new ProxyParts(t.code,
                            "text/plain; charset=utf-8",
                            (t.getMessage() == null
                                    ? "proxy error" : t.getMessage())
                                    .getBytes("UTF-8"),
                            null, new HashMap<String, String>());
                } catch (Throwable t) {
                    parts = new ProxyParts(500,
                            "text/plain; charset=utf-8",
                            readable(unwrap(t)).getBytes("UTF-8"),
                            null, new HashMap<String, String>());
                }
            }
            writeProxyResponse(socket, parts, rangePlan,
                    "HEAD".equals(method));
        } catch (Throwable t) {
            Log.d(TAG, "proxy connection failed: " + t.getMessage());
        } finally {
            try {
                socket.close();
            } catch (Throwable ignored) {
            }
        }
    }

    private static byte[] readExactBody(InputStream input,
                                        int contentLength)
            throws Exception {
        byte[] body = new byte[contentLength];
        int read = 0;
        while (read < body.length) {
            int n = input.read(body, read, body.length - read);
            if (n < 0) break;
            read += n;
        }
        if (read == body.length) return body;
        byte[] trimmed = new byte[read];
        System.arraycopy(body, 0, trimmed, 0, read);
        return trimmed;
    }

    /** Chunked request body, capped; null when over the cap. */
    private static byte[] readChunkedBody(InputStream input)
            throws Exception {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        StringBuilder line = new StringBuilder();
        while (true) {
            line.setLength(0);
            int prev = -1;
            while (true) {
                int b = input.read();
                if (b < 0) return out.toByteArray();
                if (prev == '\r' && b == '\n') break;
                if (prev >= 0) line.append((char) prev);
                prev = b;
                if (line.length() > 64) return null;
            }
            String sizeText = line.toString().trim();
            int semi = sizeText.indexOf(';');
            if (semi >= 0) sizeText = sizeText.substring(0, semi);
            int size;
            try {
                size = Integer.parseInt(sizeText.trim(), 16);
            } catch (NumberFormatException e) {
                return null;
            }
            if (size == 0) return out.toByteArray();
            if (out.size() + size > MAX_PROXY_BODY_BYTES) return null;
            out.write(readExactBody(input, size));
            input.read();
            input.read();
        }
    }

    /** Stage-3 body merge: multipart/form-data and
     * x-www-form-urlencoded overwrite query/header values;
     * other non-empty body lands in params["body"]. */
    private static void mergeProxyBody(HashMap<String, String> params,
                                       String contentType,
                                       byte[] body) throws Exception {
        if (body.length == 0) return;
        String type = contentType == null
                ? "" : contentType.toLowerCase();
        if (type.startsWith("multipart/form-data")) {
            String boundary = null;
            int idx = contentType.indexOf("boundary=");
            if (idx >= 0) {
                boundary = contentType.substring(idx + 9).trim();
                if (boundary.startsWith("\"") && boundary.endsWith("\"")
                        && boundary.length() > 1) {
                    boundary = boundary.substring(
                            1, boundary.length() - 1);
                }
                if (boundary.isEmpty()) boundary = null;
            }
            if (boundary == null) {
                params.put("body", new String(body, "UTF-8"));
                return;
            }
            mergeMultipart(params, boundary, body);
        } else if (type.startsWith(
                "application/x-www-form-urlencoded")) {
            String text = new String(body, "UTF-8");
            for (String pair : text.split("&")) {
                if (pair.isEmpty()) continue;
                int eq = pair.indexOf('=');
                String rawKey = eq >= 0 ? pair.substring(0, eq) : pair;
                String rawValue = eq >= 0 ? pair.substring(eq + 1) : "";
                params.put(urlDecode(rawKey), urlDecode(rawValue));
            }
        } else {
            params.put("body", new String(body, "UTF-8"));
        }
    }

    private static void mergeMultipart(HashMap<String, String> params,
                                       String boundary, byte[] body)
            throws Exception {
        // ISO-8859-1 keeps bytes 1:1 for splitting.
        String text = new String(body, "ISO-8859-1");
        String delimiter = "--" + boundary;
        for (String segment : text.split(
                java.util.regex.Pattern.quote(delimiter))) {
            String part = segment.startsWith("\r\n")
                    ? segment.substring(2) : segment;
            if (part.isEmpty() || part.startsWith("--")) continue;
            int headerEnd = part.indexOf("\r\n\r\n");
            if (headerEnd < 0) continue;
            String partHeaders = part.substring(0, headerEnd);
            String value = part.substring(headerEnd + 4);
            if (value.endsWith("\r\n")) {
                value = value.substring(0, value.length() - 2);
            }
            String disposition = null;
            for (String headerLine : partHeaders.split("\r\n")) {
                if (headerLine.toLowerCase()
                        .startsWith("content-disposition:")) {
                    disposition = headerLine;
                    break;
                }
            }
            if (disposition == null) continue;
            java.util.regex.Matcher nameMatcher =
                    java.util.regex.Pattern.compile("name=\"([^\"]*)\"")
                            .matcher(disposition);
            if (!nameMatcher.find() || nameMatcher.group(1).isEmpty()) {
                continue;
            }
            String name = nameMatcher.group(1);
            java.util.regex.Matcher fileMatcher =
                    java.util.regex.Pattern
                            .compile("filename=\"([^\"]*)\"")
                            .matcher(disposition);
            String filename = fileMatcher.find()
                    ? fileMatcher.group(1) : null;
            if (filename == null || filename.isEmpty()) {
                params.put(name, new String(
                        value.getBytes("ISO-8859-1"), "UTF-8"));
            } else {
                try {
                    Context ctx = ensureContext();
                    if (ctx == null) continue;
                    File dir = new File(ctx.getCacheDir(),
                            "proxy_uploads");
                    dir.mkdirs();
                    String safeName = filename;
                    int slash = Math.max(safeName.lastIndexOf('/'),
                            safeName.lastIndexOf('\\'));
                    if (slash >= 0) {
                        safeName = safeName.substring(slash + 1);
                    }
                    safeName = safeName.replaceAll("[^\\w.\\-]", "_");
                    if (safeName.isEmpty()) safeName = "upload";
                    File file = new File(dir,
                            System.nanoTime() + "-" + safeName);
                    FileOutputStream os = new FileOutputStream(file);
                    try {
                        os.write(value.getBytes("ISO-8859-1"));
                    } finally {
                        os.close();
                    }
                    params.put(name, file.getAbsolutePath());
                    params.put(name + "_filename", filename);
                } catch (Throwable t) {
                    Log.w(TAG, "proxy multipart file field failed: "
                            + readable(t));
                }
            }
        }
    }

    /** Loaded jar loaders, most recently used first. */
    private static List<ClassLoader> loadersByRecency() {
        List<ClassLoader> ordered = new ArrayList<ClassLoader>();
        ClassLoader recent = lastUsedLoader;
        if (recent != null) ordered.add(recent);
        List<ClassLoader> snapshot = engineLoadersSnapshot();
        for (int i = snapshot.size() - 1; i >= 0; i--) {
            ClassLoader loader = snapshot.get(i);
            boolean seen = false;
            for (ClassLoader existing : ordered) {
                if (existing == loader) { seen = true; break; }
            }
            if (!seen) ordered.add(loader);
        }
        return ordered;
    }

    private static Object invokeProxy(HashMap<String, String> params)
            throws Exception {
        // v0.28.16: proxy jar code holds the read gate so a
        // credential write sync cannot evict/rewrite under it.
        SPIDER_GATE.readLock().lock();
        try {
            return invokeProxyLocked(params);
        } finally {
            SPIDER_GATE.readLock().unlock();
        }
    }

    private static Object invokeProxyLocked(HashMap<String, String> params)
            throws Exception {
        String siteKey = params.get("siteKey");
        if (siteKey == null || siteKey.isEmpty()) {
            siteKey = params.get("__siteKey");
        }
        String api = params.get("__api");
        if ((siteKey != null && !siteKey.isEmpty())
                || (api != null && !api.isEmpty())) {
            Object instance = proxyTargetInstance(siteKey, api);
            if (instance != null) {
                ClassLoader loader =
                        instance.getClass().getClassLoader();
                if (loader != null) lastUsedLoader = loader;
                return invokeInstanceProxy(instance, params);
            }
            // Miss falls through: instance may be evicted while
            // its jar's static Proxy still answers.
            Log.w(TAG, "proxy siteKey=" + siteKey + " api=" + api
                    + " has no cached instance; falling through "
                    + "to static Proxy");
        }
        String doValue = params.get("do");
        doValue = doValue == null ? null : doValue.toLowerCase();
        if ("js".equals(doValue)) {
            ProxyHandler handler = jsProxyHandler;
            if (handler == null) {
                throw new ProxyHttpException(501,
                        "do=js proxy: no JS spider runtime registered");
            }
            return handler.handle(
                    new HashMap<String, String>(params));
        }
        if ("py".equals(doValue)) {
            ProxyHandler handler = pyProxyHandler;
            if (handler == null) {
                throw new ProxyHttpException(501,
                        "do=py proxy: no Python spider runtime "
                                + "registered");
            }
            return handler.handle(
                    new HashMap<String, String>(params));
        }
        ShellFamily hint = shellHintFromDo(params.get("do"));
        List<ClassLoader> loaders = loadersByRecency();
        List<List<ClassLoader>> passes =
                new ArrayList<List<ClassLoader>>();
        if (hint == null) {
            passes.add(loaders);
        } else {
            List<ClassLoader> matching = new ArrayList<ClassLoader>();
            List<ClassLoader> rest = new ArrayList<ClassLoader>();
            for (ClassLoader loader : loaders) {
                ShellFamily family = shellOf(loader).family;
                if (family == hint || family == ShellFamily.UNKNOWN
                        || family == ShellFamily.GUARD) {
                    matching.add(loader);
                } else {
                    rest.add(loader);
                }
            }
            passes.add(matching);
            passes.add(rest);
        }
        Throwable lastError = null;
        String[] classNames = {
                "com.github.catvod.spider.ProxyOrigin",
                "com.github.catvod.spider.Proxy"
        };
        for (List<ClassLoader> pass : passes) {
            for (ClassLoader loader : pass) {
                for (String className : classNames) {
                    Class<?> cls;
                    try {
                        cls = loader.loadClass(className);
                    } catch (Throwable t) {
                        continue;
                    }
                    Method method = null;
                    for (Method candidate : cls.getDeclaredMethods()) {
                        if (candidate.getName().equals("proxy")
                                && candidate.getParameterTypes().length == 1
                                && Modifier.isStatic(
                                        candidate.getModifiers())
                                && Map.class.isAssignableFrom(
                                        candidate.getParameterTypes()[0])) {
                            method = candidate;
                            break;
                        }
                    }
                    if (method == null) continue;
                    ClassLoader previous = Thread.currentThread()
                            .getContextClassLoader();
                    Thread.currentThread().setContextClassLoader(loader);
                    try {
                        method.setAccessible(true);
                        Object value = method.invoke(null,
                                new HashMap<String, String>(params));
                        if (value != null) {
                            lastUsedLoader = loader;
                            return value;
                        }
                    } catch (Throwable t) {
                        lastError = unwrap(t);
                        Log.w(TAG, "static proxy " + className
                                + " shell=" + shellOf(loader).family
                                + " failed: " + readable(lastError));
                    } finally {
                        Thread.currentThread()
                                .setContextClassLoader(previous);
                    }
                }
            }
        }
        Object instance = engineField("k");
        if (instance != null) {
            return invokeInstanceProxy(instance, params);
        }
        if (lastError != null) {
            throw new Exception(readable(lastError));
        }
        throw new ProxyHttpException(404,
                "no spider instance for proxy request");
    }

    private static Object proxyTargetInstance(String siteKey, String api) {
        for (Map.Entry<?, ?> entry : engineInstancesSnapshot()) {
            String key = String.valueOf(entry.getKey());
            String[] segments = key.split("\\|");
            boolean siteOk = siteKey == null || siteKey.isEmpty()
                    || key.endsWith("|" + siteKey);
            boolean apiOk = api == null || api.isEmpty()
                    || (segments.length > 3 && segments[3].equals(api));
            if (siteOk && apiOk) return entry.getValue();
        }
        return null;
    }

    private static Object invokeInstanceProxy(
            Object instance, HashMap<String, String> params)
            throws Exception {
        Method method = null;
        Class<?> current = instance.getClass();
        while (current != null && current != Object.class
                && method == null) {
            for (Method candidate : current.getDeclaredMethods()) {
                if ((candidate.getName().equals("proxy")
                        || candidate.getName().equals("localProxy"))
                        && candidate.getParameterTypes().length == 1) {
                    method = candidate;
                    break;
                }
            }
            current = current.getSuperclass();
        }
        if (method == null) {
            throw new Exception("spider 类 " + instance.getClass().getName()
                    + " 没有 proxy/localProxy 方法");
        }
        method.setAccessible(true);
        ClassLoader loader = instance.getClass().getClassLoader();
        ClassLoader previous =
                Thread.currentThread().getContextClassLoader();
        if (loader != null) {
            Thread.currentThread().setContextClassLoader(loader);
        }
        // Brief tryLock only (v0.28.11): serialise with spider
        // methods when free, but never deadlock a method that
        // synchronously fetches its own proxy URL.
        ReentrantLock lock = loaderLock(loader);
        boolean locked = false;
        try {
            locked = lock.tryLock(3, TimeUnit.SECONDS);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
        try {
            synchronized (instance) {
                return method.invoke(
                        instance, new HashMap<String, String>(params));
            }
        } catch (InvocationTargetException e) {
            throw new Exception(readable(unwrap(e)));
        } finally {
            Thread.currentThread().setContextClassLoader(previous);
            if (locked) lock.unlock();
        }
    }

    private static final class ProxyParts {
        final int code;
        final String contentType;
        final byte[] bodyBytes;
        final InputStream bodyStream;
        final Map<String, String> headers;

        ProxyParts(int code, String contentType, byte[] bodyBytes,
                   InputStream bodyStream, Map<String, String> headers) {
            this.code = code;
            this.contentType = contentType;
            this.bodyBytes = bodyBytes;
            this.bodyStream = bodyStream;
            this.headers = headers;
        }
    }

    /** Normalises the mainstream proxy return shapes. */
    private static ProxyParts proxyResultParts(Object value) throws Exception {
        if (value instanceof Object[]) {
            Object[] array = (Object[]) value;
            int code = array.length > 0 && array[0] instanceof Number
                    ? ((Number) array[0]).intValue() : 200;
            String type = array.length > 1 && array[1] != null
                    ? array[1].toString() : "application/octet-stream";
            Object body = array.length > 2 ? array[2] : null;
            Map<String, String> headers = new HashMap<String, String>();
            if (array.length > 3 && array[3] instanceof Map) {
                for (Map.Entry<?, ?> entry
                        : ((Map<?, ?>) array[3]).entrySet()) {
                    headers.put(String.valueOf(entry.getKey()),
                            entry.getValue() == null
                                    ? "" : entry.getValue().toString());
                }
            }
            return bodyParts(code, type, body, headers);
        }
        if (value == null) {
            return new ProxyParts(404, "text/plain; charset=utf-8",
                    new byte[0], null, new HashMap<String, String>());
        }
        return bodyParts(200, "application/octet-stream", value,
                new HashMap<String, String>());
    }

    private static ProxyParts bodyParts(int code, String type, Object body,
                                        Map<String, String> headers)
            throws Exception {
        if (body == null) {
            return new ProxyParts(code, type, new byte[0], null, headers);
        }
        if (body instanceof byte[]) {
            return new ProxyParts(code, type, (byte[]) body, null, headers);
        }
        if (body instanceof InputStream) {
            // Streamed, never materialised whole (OOM guard).
            return new ProxyParts(code, type, null, (InputStream) body,
                    headers);
        }
        return new ProxyParts(code, type,
                body.toString().getBytes("UTF-8"), null, headers);
    }

    private static byte[] readUntilHeaderEnd(InputStream input)
            throws Exception {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        byte[] terminator = {13, 10, 13, 10};
        int matched = 0;
        while (out.size() < 64 * 1024) {
            int b = input.read();
            if (b < 0) break;
            out.write(b);
            matched = (byte) b == terminator[matched] ? matched + 1
                    : ((byte) b == terminator[0] ? 1 : 0);
            if (matched == terminator.length) break;
        }
        return out.toByteArray();
    }

    /**
     * Write a proxy reply, streaming stream bodies in 64 KiB
     * chunks. Range relay: spider 206/Content-Range passes
     * through; plain 200 is sliced host-side to the effective
     * Range (416 when start>=total) — except a host-synthesised
     * first segment with unknown total, which passes whole so
     * download clients are not silently truncated. Errors
     * (>=400) carry X-TV-Proxy-Error: 1.
     */
    private static void writeProxyResponse(
            Socket socket, ProxyParts parts, RangePlan rangePlan,
            boolean isHead) throws Exception {
        int code = parts.code;
        String contentRange = null;
        long skipBytes = 0;
        long limitBytes = -1;
        String spiderContentRange = null;
        Long spiderContentLength = null;
        for (Map.Entry<String, String> entry : parts.headers.entrySet()) {
            if (entry.getKey().equalsIgnoreCase("Content-Range")) {
                spiderContentRange = entry.getValue();
            } else if (entry.getKey().equalsIgnoreCase("Content-Length")) {
                try {
                    spiderContentLength = Long.parseLong(
                            entry.getValue().trim());
                } catch (Throwable ignored) {
                }
            }
        }
        Long spiderRangeTotal = null;
        if (spiderContentRange != null) {
            int slash = spiderContentRange.lastIndexOf('/');
            if (slash >= 0) {
                try {
                    spiderRangeTotal = Long.parseLong(
                            spiderContentRange.substring(slash + 1).trim());
                } catch (Throwable ignored) {
                }
            }
        }
        Long totalKnown = parts.bodyBytes != null
                ? (long) parts.bodyBytes.length
                : spiderRangeTotal != null ? spiderRangeTotal
                : code == 200 ? spiderContentLength : null;
        String effectiveRange = rangePlan == null
                ? null : rangePlan.effective;
        if (spiderContentRange != null) {
            contentRange = spiderContentRange;
            if (code == 200) code = 206;
        } else if (code == 200 && effectiveRange != null) {
            long[] range = parseSingleRange(effectiveRange, null);
            if (range == null) {
                range = parseSingleRange(effectiveRange, totalKnown);
            }
            boolean maySlice = range != null
                    && (!rangePlan.synthesized || totalKnown != null);
            if (range != null && maySlice) {
                long start = range[0];
                long rawEnd = range[1];
                if (totalKnown != null && totalKnown > 0
                        && start >= totalKnown) {
                    code = 416;
                    contentRange = "bytes */" + totalKnown;
                    limitBytes = 0;
                } else {
                    code = 206;
                    skipBytes = start;
                    long end;
                    if (rawEnd >= 0 && totalKnown != null) {
                        end = Math.min(rawEnd, totalKnown - 1);
                    } else if (rawEnd >= 0) {
                        end = rawEnd;
                    } else if (totalKnown != null) {
                        end = totalKnown - 1;
                    } else {
                        end = -1;
                    }
                    limitBytes = end >= 0 ? end - start + 1 : -1;
                    contentRange = "bytes " + start + "-"
                            + (end >= 0 ? String.valueOf(end) : "*")
                            + "/" + (totalKnown != null
                                    ? String.valueOf(totalKnown) : "*");
                }
            } else if (rangePlan.synthesized) {
                Log.i(TAG, "proxy synthesized range not sliced "
                        + "host-side (total unknown); spider "
                        + "returned plain 200");
            }
        } else if (code == 206 && effectiveRange != null) {
            long[] range = parseSingleRange(effectiveRange, totalKnown);
            if (range != null) {
                long start = range[0];
                long end;
                if (spiderContentLength != null
                        && spiderContentLength > 0) {
                    end = start + spiderContentLength - 1;
                } else if (range[1] >= 0) {
                    end = range[1];
                } else if (totalKnown != null) {
                    end = totalKnown - 1;
                } else {
                    end = -1;
                }
                if (end >= start) {
                    contentRange = "bytes " + start + "-" + end + "/"
                            + (totalKnown != null
                                    ? String.valueOf(totalKnown) : "*");
                }
            }
        }
        String reason;
        switch (code) {
            case 200: reason = "OK"; break;
            case 201: reason = "Created"; break;
            case 204: reason = "No Content"; break;
            case 206: reason = "Partial Content"; break;
            case 301: reason = "Moved Permanently"; break;
            case 302: reason = "Found"; break;
            case 303: reason = "See Other"; break;
            case 307: reason = "Temporary Redirect"; break;
            case 308: reason = "Permanent Redirect"; break;
            case 400: reason = "Bad Request"; break;
            case 401: reason = "Unauthorized"; break;
            case 403: reason = "Forbidden"; break;
            case 404: reason = "Not Found"; break;
            case 405: reason = "Method Not Allowed"; break;
            case 408: reason = "Request Timeout"; break;
            case 413: reason = "Payload Too Large"; break;
            case 416: reason = "Range Not Satisfiable"; break;
            case 500: reason = "Internal Server Error"; break;
            case 501: reason = "Not Implemented"; break;
            case 502: reason = "Bad Gateway"; break;
            case 503: reason = "Service Unavailable"; break;
            case 504: reason = "Gateway Timeout"; break;
            default: reason = "Status"; break;
        }
        Long knownLength = null;
        if (limitBytes == 0) {
            knownLength = 0L;
        } else if (parts.bodyBytes != null) {
            long available = parts.bodyBytes.length - skipBytes;
            knownLength = limitBytes >= 0
                    ? Math.min(limitBytes, available) : available;
        } else if (isHead) {
            knownLength = spiderContentLength;
        }
        StringBuilder head = new StringBuilder();
        head.append("HTTP/1.1 ").append(code).append(' ').append(reason)
                .append("\r\n");
        head.append("Content-Type: ").append(parts.contentType)
                .append("\r\n");
        head.append("Accept-Ranges: bytes\r\n");
        if (contentRange != null) {
            head.append("Content-Range: ").append(contentRange)
                    .append("\r\n");
        }
        if (code >= 400) {
            head.append("X-TV-Proxy-Error: 1\r\n");
        }
        if (knownLength != null) {
            head.append("Content-Length: ").append(knownLength)
                    .append("\r\n");
        } else {
            head.append("Transfer-Encoding: chunked\r\n");
        }
        head.append("Connection: close\r\n");
        for (Map.Entry<String, String> entry : parts.headers.entrySet()) {
            String name = entry.getKey();
            String value = entry.getValue();
            if (name.equalsIgnoreCase("Content-Length")
                    || name.equalsIgnoreCase("Content-Type")
                    || name.equalsIgnoreCase("Connection")
                    || name.equalsIgnoreCase("Transfer-Encoding")
                    || name.equalsIgnoreCase("Content-Range")
                    || name.equalsIgnoreCase("X-TV-Proxy-Error")) {
                continue;
            }
            if (name.indexOf('\r') >= 0 || name.indexOf('\n') >= 0
                    || name.indexOf(':') >= 0
                    || value.indexOf('\r') >= 0
                    || value.indexOf('\n') >= 0) {
                continue;
            }
            head.append(name).append(": ").append(value).append("\r\n");
        }
        head.append("\r\n");
        OutputStream output = socket.getOutputStream();
        output.write(head.toString().getBytes("UTF-8"));
        boolean chunked = knownLength == null;
        try {
            if (isHead) {
                if (parts.bodyStream != null) {
                    try {
                        parts.bodyStream.close();
                    } catch (Throwable ignored) {
                    }
                }
            } else if (parts.bodyBytes != null) {
                int start = (int) Math.max(0,
                        Math.min(skipBytes, parts.bodyBytes.length));
                int len = (int) Math.max(0, Math.min(
                        knownLength != null ? knownLength : 0,
                        parts.bodyBytes.length - start));
                writeChunk(output, parts.bodyBytes, start, len, chunked);
            } else if (parts.bodyStream != null) {
                InputStream stream = parts.bodyStream;
                try {
                    long toSkip = skipBytes;
                    byte[] skipBuf = new byte[64 * 1024];
                    while (toSkip > 0) {
                        long skipped = stream.skip(toSkip);
                        if (skipped > 0) {
                            toSkip -= skipped;
                        } else {
                            int n = stream.read(skipBuf, 0,
                                    (int) Math.min(skipBuf.length, toSkip));
                            if (n < 0) break;
                            toSkip -= n;
                        }
                    }
                    long remaining = limitBytes;
                    byte[] buf = new byte[64 * 1024];
                    while (remaining != 0) {
                        int want = remaining > 0
                                ? (int) Math.min(buf.length, remaining)
                                : buf.length;
                        int n = stream.read(buf, 0, want);
                        if (n < 0) break;
                        writeChunk(output, buf, 0, n, chunked);
                        if (remaining > 0) remaining -= n;
                    }
                } finally {
                    try {
                        stream.close();
                    } catch (Throwable ignored) {
                    }
                }
            }
            if (chunked && !isHead) {
                output.write("0\r\n\r\n".getBytes("UTF-8"));
            }
            output.flush();
        } catch (Throwable t) {
            Log.d(TAG, "proxy response write failed: " + t.getMessage());
            if (parts.bodyStream != null) {
                try {
                    parts.bodyStream.close();
                } catch (Throwable ignored) {
                }
            }
        }
    }

    private static void writeChunk(OutputStream output, byte[] buf,
                                   int off, int len, boolean chunked)
            throws Exception {
        if (len <= 0) return;
        if (chunked) {
            output.write((Integer.toHexString(len) + "\r\n")
                    .getBytes("UTF-8"));
            output.write(buf, off, len);
            output.write("\r\n".getBytes("UTF-8"));
        } else {
            output.write(buf, off, len);
        }
    }

    /** Parse bytes=start-end / bytes=start- / bytes=-suffix. */
    private static long[] parseSingleRange(String header, Long total) {
        if (header == null) return null;
        String value = header.trim().toLowerCase();
        if (!value.startsWith("bytes=") || value.contains(",")) return null;
        String spec = value.substring(6).trim();
        int dash = spec.indexOf('-');
        if (dash < 0) return null;
        String startText = spec.substring(0, dash).trim();
        String endText = spec.substring(dash + 1).trim();
        try {
            if (startText.isEmpty()) {
                long suffix = Long.parseLong(endText);
                if (suffix <= 0 || total == null || total <= 0) return null;
                return new long[]{Math.max(0, total - suffix), total - 1};
            }
            long start = Long.parseLong(startText);
            if (start < 0) return null;
            if (total != null && start >= total) return null;
            long end = endText.isEmpty() ? -1 : Long.parseLong(endText);
            if (end >= 0 && end < start) return null;
            if (total != null && end >= total) end = total - 1;
            return new long[]{start, end};
        } catch (NumberFormatException e) {
            return null;
        }
    }

    private static String urlDecode(String text) {
        try {
            return URLDecoder.decode(text, "UTF-8");
        } catch (Throwable t) {
            return text;
        }
    }

    // ------------------------------------------------ helpers

    private static List<String> classCandidates(String api) {
        Set<String> out = new LinkedHashSet<String>();
        String trimmed = api == null ? "" : api.trim();
        if (trimmed.contains(".")) out.add(trimmed);
        String name = trimmed.startsWith("csp_")
                ? trimmed.substring(4) : trimmed;
        out.add("com.github.catvod.spider." + name);
        out.add("com.github.catvod.crawler." + name);
        if (name.endsWith("Guard")) {
            out.add("com.github.catvod.spider."
                    + name.substring(0, name.length() - 5));
        } else {
            out.add("com.github.catvod.spider." + name + "Guard");
        }
        if (!name.equals(trimmed)) {
            out.add("com.github.catvod.spider." + trimmed);
            out.add(trimmed);
        }
        out.add(name);
        return new ArrayList<String>(out);
    }

    private static Object newInstance(Class<?> cls) throws Exception {
        Constructor<?> constructor = cls.getDeclaredConstructor();
        constructor.setAccessible(true);
        return constructor.newInstance();
    }

    /** Reflective spider init: (Context,String) > (Context) > (String) > (). */
    private static void initInstance(Object instance, String ext, Context ctx)
            throws Exception {
        // Fill ext field first when present (init may read it).
        setFieldIfPresent(instance, "ext", ext);
        List<Method> declared = new ArrayList<Method>();
        Class<?> current = instance.getClass();
        while (current != null
                && !current.getName().equals("com.github.catvod.crawler.Spider")
                && current != Object.class) {
            for (Method m : current.getDeclaredMethods()) {
                if (m.getName().equals("init") || m.getName().equals("Init")) {
                    declared.add(m);
                }
            }
            current = current.getSuperclass();
        }
        Class<?>[][] signatures = new Class<?>[][]{
                {Context.class, String.class},
                {Context.class},
                {String.class},
                {}
        };
        for (Class<?>[] signature : signatures) {
            for (Method method : declared) {
                Class<?>[] types = method.getParameterTypes();
                if (types.length != signature.length) continue;
                boolean match = true;
                for (int i = 0; i < types.length; i++) {
                    if (types[i] != signature[i]) {
                        match = false;
                        break;
                    }
                }
                if (!match) continue;
                Object[] args = new Object[signature.length];
                for (int i = 0; i < signature.length; i++) {
                    args[i] = signature[i] == Context.class ? ctx : ext;
                }
                method.setAccessible(true);
                method.invoke(instance, args);
                setFieldIfPresent(instance, "context", ctx);
                return;
            }
        }
        setFieldIfPresent(instance, "context", ctx);
    }

    private static void setFieldIfPresent(Object instance, String fieldName,
                                          Object value) {
        Class<?> current = instance.getClass();
        while (current != null && current != Object.class) {
            try {
                java.lang.reflect.Field field =
                        current.getDeclaredField(fieldName);
                field.setAccessible(true);
                Object currentValue = field.get(instance);
                if (currentValue == null
                        || (currentValue instanceof String
                        && ((String) currentValue).isEmpty())) {
                    field.set(instance, value);
                }
                return;
            } catch (NoSuchFieldException e) {
                current = current.getSuperclass();
            } catch (Throwable ignored) {
                return;
            }
        }
    }

    private static Method findMethod(Class<?> cls, String name, int arity,
                                     boolean requireStatic) {
        for (Method m : cls.getDeclaredMethods()) {
            if (m.getName().equals(name)
                    && m.getParameterTypes().length == arity
                    && (!requireStatic
                            || Modifier.isStatic(m.getModifiers()))) {
                return m;
            }
        }
        return null;
    }

    private static boolean typesMatch(Class<?>[] types, Object[] args) {
        for (int i = 0; i < types.length; i++) {
            Object arg = args[i];
            if (arg == null) continue;
            if (types[i].isInstance(arg)) continue;
            if (types[i] == String.class && arg instanceof String) continue;
            return false;
        }
        return true;
    }

    private static Throwable unwrap(Throwable t) {
        if (t instanceof InvocationTargetException) {
            Throwable target = ((InvocationTargetException) t).getTargetException();
            if (target != null) return target;
        }
        return t;
    }

    private static String readable(Throwable t) {
        String message = t.getMessage();
        return t.getClass().getSimpleName()
                + (message != null && !message.isEmpty() ? ": " + message : "");
    }

    // ------------------------------------------------ spider process isolation (v0.28.18)
    //
    // py.e (engine dispatch) head patch calls remoteDispatch:
    // in the main process it forwards ensureJar/jarInfo/
    // clearCache/proxyInfo/call to SpiderProcessService running
    // in the :spider process and returns the result Map; in the
    // :spider process it returns null so the original local
    // dispatch runs there (including syncPanConfigFromEngine,
    // which the forwarding path must skip: it calls jar
    // Prefers.put and multi-process SharedPreferences writes are
    // unsafe). Credential sync therefore happens inside :spider
    // before every call/proxy, reading Dart's pan_sync.json.
    //
    // Death semantics: the service writes an ACK frame when a
    // worker starts executing. Death before ACK (LMK reclaim,
    // previous crash) is retried once after rebinding; death
    // after ACK is not retried (the same Guard call would crash
    // the new process, or an action could double-submit),
    // except idempotent ensureJar/jarInfo/clearCache/proxyInfo.
    // action is never retried. A hard deadline kills the
    // :spider process to unblock a wedged call (call 60s,
    // ensureJar 150s, others 45s) — the 20s channel timeout
    // already replied to Dart by then, this only frees the
    // executor thread and the wedged jar.

    private static volatile boolean spiderProcessLocal = false;
    private static volatile String cachedProcessName = null;

    static String currentProcessName() {
        String name = cachedProcessName;
        if (name != null) return name;
        try {
            if (Build.VERSION.SDK_INT >= 28) {
                name = android.app.Application.getProcessName();
            }
        } catch (Throwable ignored) {
        }
        if (name == null || name.isEmpty()) {
            try {
                FileInputStream in = new FileInputStream("/proc/self/cmdline");
                try {
                    ByteArrayOutputStream buf = new ByteArrayOutputStream();
                    byte[] chunk = new byte[256];
                    int read;
                    while ((read = in.read(chunk)) > 0) {
                        buf.write(chunk, 0, read);
                    }
                    name = buf.toString("UTF-8").split("\u0000")[0].trim();
                } finally {
                    in.close();
                }
            } catch (Throwable ignored) {
            }
        }
        if (name == null) name = "";
        cachedProcessName = name;
        return name;
    }

    private static boolean isSpiderProcess() {
        return spiderProcessLocal
                || currentProcessName().endsWith(":spider");
    }

    /**
     * :spider-side initialisation, called from
     * SpiderProcessService.onCreate before any jar code runs.
     * Returns false when this is not actually the :spider
     * process (manifest process ignored) so the service can
     * fail closed instead of running jar code in main.
     */
    static boolean initSpiderProcess(Context ctx) {
        boolean isolated = currentProcessName().endsWith(":spider");
        if (!isolated) {
            Log.e(TAG, "spider service in wrong process: "
                    + currentProcessName());
            return false;
        }
        spiderProcessLocal = true;
        Context app = ctx.getApplicationContext();
        cachedContext = app;
        // WebView in a secondary process must set a data
        // directory suffix before first use or it crashes the
        // process ("Using WebView from more than one process").
        try {
            if (Build.VERSION.SDK_INT >= 28) {
                android.webkit.WebView.setDataDirectorySuffix("spider");
            }
        } catch (Throwable t) {
            Log.w(TAG, "WebView suffix failed: " + readable(t));
        }
        // Engine context + catvod host state + credential sync,
        // exactly what register()/syncPanConfigFromEngine did in
        // the main process before isolation.
        setEngineField("f", app);
        installCrashHandler(app);
        syncHostState(app);
        String line = "[" + new java.util.Date()
                + "] breadcrumb: spider-process started pid="
                + android.os.Process.myPid()
                + " process=" + currentProcessName() + "\n---\n";
        appendLog(new File(app.getCodeCacheDir(),
                "mochiplay_errors.log"), line);
        appendLog(new File(app.getCacheDir(),
                "mochiplay_errors.log"), line);
        return true;
    }

    /** Execute the obfuscated engine dispatch locally (:spider). */
    static Map executeLocalDispatch(String method,
                                    Map<String, Object> args)
            throws Exception {
        persistLastInstanceDescriptor(method, args);
        try {
            Class<?> callClass = Class.forName("j1");
            Constructor<?> ctor = callClass.getDeclaredConstructor(int.class);
            ctor.setAccessible(true);
            Object call = ctor.newInstance(0);
            java.lang.reflect.Field f = callClass.getDeclaredField("f");
            f.setAccessible(true);
            f.set(call, method);
            java.lang.reflect.Field g = callClass.getDeclaredField("g");
            g.setAccessible(true);
            g.set(call, args);
            Class<?> engine = Class.forName("py");
            java.lang.reflect.Field singletonField =
                    engine.getDeclaredField("a");
            singletonField.setAccessible(true);
            Object singleton = singletonField.get(null);
            Method dispatch = engine.getDeclaredMethod("e", callClass);
            dispatch.setAccessible(true);
            Object result = dispatch.invoke(singleton, call);
            if (result instanceof Map) return (Map) result;
            Map<String, Object> wrapped = new LinkedHashMap<String, Object>();
            wrapped.put("result", result);
            return wrapped;
        } catch (Throwable t) {
            Throwable cause = unwrap(t);
            String message = cause.getMessage();
            if (message != null && !message.isEmpty()) {
                throw new Exception(message);
            }
            throw new Exception(readable(cause));
        }
    }

    /**
     * Remember the most recent spider instance identity
     * (jarPath/api/siteKey only — never ext, which may carry
     * merged pan credentials) so a restarted :spider could
     * rebuild it for proxy requests. Written in :spider.
     */
    private static void persistLastInstanceDescriptor(
            String method, Map<String, Object> args) {
        try {
            Context ctx = cachedContext;
            if (ctx == null) return;
            File file = new File(ctx.getCodeCacheDir(),
                    "spider_last_instance.json");
            if ("clearCache".equals(method)) {
                file.delete();
                return;
            }
            if (!"call".equals(method)) return;
            Object jarPath = args.get("jarPath");
            Object api = args.get("api");
            if (jarPath == null || api == null) return;
            org.json.JSONObject descriptor = new org.json.JSONObject();
            descriptor.put("jarPath", String.valueOf(jarPath));
            descriptor.put("api", String.valueOf(api));
            Object siteKey = args.get("siteKey");
            descriptor.put("siteKey",
                    siteKey == null ? "" : String.valueOf(siteKey));
            FileOutputStream out = new FileOutputStream(file);
            try {
                out.write(descriptor.toString().getBytes("UTF-8"));
            } finally {
                out.close();
            }
        } catch (Throwable ignored) {
        }
    }

    // ---- JSON conversion (MethodChannel standard types only) ----

    static Object toJsonValue(Object value) throws Exception {
        if (value == null) return org.json.JSONObject.NULL;
        if (value instanceof String || value instanceof Boolean
                || value instanceof Integer || value instanceof Long
                || value instanceof Double || value instanceof Float) {
            return value;
        }
        if (value instanceof Number) {
            return ((Number) value).longValue();
        }
        if (value instanceof Map) {
            org.json.JSONObject obj = new org.json.JSONObject();
            for (Map.Entry<?, ?> entry : ((Map<?, ?>) value).entrySet()) {
                obj.put(String.valueOf(entry.getKey()),
                        toJsonValue(entry.getValue()));
            }
            return obj;
        }
        if (value instanceof Iterable) {
            org.json.JSONArray arr = new org.json.JSONArray();
            for (Object item : (Iterable<?>) value) {
                arr.put(toJsonValue(item));
            }
            return arr;
        }
        if (value.getClass().isArray()) {
            org.json.JSONArray arr = new org.json.JSONArray();
            int length = java.lang.reflect.Array.getLength(value);
            for (int i = 0; i < length; i++) {
                arr.put(toJsonValue(
                        java.lang.reflect.Array.get(value, i)));
            }
            return arr;
        }
        return String.valueOf(value);
    }

    static Object fromJsonValue(Object value) {
        if (value == null || value == org.json.JSONObject.NULL) {
            return null;
        }
        if (value instanceof org.json.JSONObject) {
            org.json.JSONObject obj = (org.json.JSONObject) value;
            Map<String, Object> map = new LinkedHashMap<String, Object>();
            java.util.Iterator<String> keys = obj.keys();
            while (keys.hasNext()) {
                String key = keys.next();
                map.put(key, fromJsonValue(obj.opt(key)));
            }
            return map;
        }
        if (value instanceof org.json.JSONArray) {
            org.json.JSONArray arr = (org.json.JSONArray) value;
            List<Object> list = new ArrayList<Object>(arr.length());
            for (int i = 0; i < arr.length(); i++) {
                list.add(fromJsonValue(arr.opt(i)));
            }
            return list;
        }
        return value;
    }

    /** Restore the concrete collection types engine code expects. */
    @SuppressWarnings("unchecked")
    static void normalizeCallArgs(String method,
                                  Map<String, Object> args) {
        if (!"call".equals(method)) return;
        Object inner = args.get("args");
        if (!(inner instanceof Map)) return;
        Map<String, Object> methodArgs = (Map<String, Object>) inner;
        for (String key : new String[]{"extend", "params"}) {
            Object value = methodArgs.get(key);
            if (value instanceof Map) {
                HashMap<String, String> restored =
                        new HashMap<String, String>();
                for (Map.Entry<?, ?> entry
                        : ((Map<?, ?>) value).entrySet()) {
                    restored.put(String.valueOf(entry.getKey()),
                            entry.getValue() == null
                                    ? "" : String.valueOf(entry.getValue()));
                }
                methodArgs.put(key, restored);
            }
        }
        for (String key : new String[]{"ids", "vipFlags"}) {
            Object value = methodArgs.get(key);
            if (value instanceof List) {
                ArrayList<String> restored = new ArrayList<String>();
                for (Object item : (List<?>) value) {
                    restored.add(item == null
                            ? "" : String.valueOf(item));
                }
                methodArgs.put(key, restored);
            }
        }
    }

    // ---- main-process IPC client ----

    private static final class RemoteDeath extends Exception {
        final boolean acked;
        final boolean timedOut;

        RemoteDeath(boolean acked, boolean timedOut, String message) {
            super(message);
            this.acked = acked;
            this.timedOut = timedOut;
        }
    }

    private static final Object BIND_LOCK = new Object();
    private static volatile android.os.IBinder spiderBinder = null;
    private static volatile android.content.ServiceConnection spiderConn =
            null;
    private static volatile int spiderPid = -1;
    private static final java.util.concurrent.atomic.AtomicLong IPC_SEQ =
            new java.util.concurrent.atomic.AtomicLong();

    /**
     * py.e head-patch entry. Returns null in :spider (run local
     * dispatch), the result Map in main (forwarded), or throws
     * a readable Exception the channel handler turns into
     * spider_error exactly as a local failure would.
     */
    public static Map remoteDispatch(Object callObj) throws Exception {
        // v0.28.19 rollback: Guard shell hangs/refuses in the
        // :spider process (ensureJar 120s timeout, no covers on
        // device), so process isolation is disabled — return
        // null so the original local dispatch runs in the main
        // process, MisaTV-style same-process. Init-once and
        // loader caps from v0.28.18 are retained.
        if (true) return null;
        if (isSpiderProcess()) return null;
        String method;
        Map args;
        try {
            Class<?> callClass = callObj.getClass();
            java.lang.reflect.Field f = callClass.getDeclaredField("f");
            f.setAccessible(true);
            method = String.valueOf(f.get(callObj));
            java.lang.reflect.Field g = callClass.getDeclaredField("g");
            g.setAccessible(true);
            Object rawArgs = g.get(callObj);
            args = rawArgs instanceof Map
                    ? (Map) rawArgs : new LinkedHashMap();
        } catch (Throwable t) {
            throw new Exception("spider 调用参数读取失败：" + readable(t));
        }
        boolean isAction = "call".equals(method)
                && "action".equals(String.valueOf(args.get("method")));
        boolean idempotent = "ensureJar".equals(method)
                || "jarInfo".equals(method)
                || "clearCache".equals(method)
                || "proxyInfo".equals(method);
        RemoteDeath lastDeath = null;
        for (int attempt = 0; attempt < 2; attempt++) {
            try {
                Map result = doRemote(method, args);
                if ("clearCache".equals(method)) {
                    // :spider exits itself after clearCache; make
                    // sure the binding/pid do not go stale.
                    killSpiderProcess();
                    resetBinding();
                }
                return result;
            } catch (RemoteDeath death) {
                lastDeath = death;
                breadcrumbSpiderDeath(method, args, death);
                resetBinding();
                boolean mayRetry = attempt == 0 && !isAction
                        && (!death.acked || idempotent);
                if (!mayRetry) throw new Exception(death.getMessage());
                Log.w(TAG, "spider-ipc retry after death method="
                        + method + " acked=" + death.acked);
            }
        }
        throw new Exception(lastDeath == null
                ? "spider 进程不可用，请重试" : lastDeath.getMessage());
    }

    private static void breadcrumbSpiderDeath(String method, Map args,
                                              RemoteDeath death) {
        try {
            Context ctx = ensureContext();
            if (ctx == null) return;
            String line = "[" + new java.util.Date()
                    + "] breadcrumb: spider-process "
                    + (death.timedOut ? "hard-deadline-kill"
                            : death.acked ? "died-during-call"
                                    : "died-before-call")
                    + " method=" + method
                    + " api=" + String.valueOf(args.get("api"))
                    + " spiderMethod=" + String.valueOf(args.get("method"))
                    + " (native crash isolated, main process alive)"
                    + "\n---\n";
            appendLog(new File(ctx.getCodeCacheDir(),
                    "mochiplay_errors.log"), line);
            appendLog(new File(ctx.getCacheDir(),
                    "mochiplay_errors.log"), line);
        } catch (Throwable ignored) {
        }
    }

    private static Map doRemote(String method, Map args) throws Exception {
        Context ctx = ensureContext();
        if (ctx == null) {
            throw new Exception("spider 引擎上下文未就绪，请重试");
        }
        long id = IPC_SEQ.incrementAndGet();
        org.json.JSONObject request = new org.json.JSONObject();
        request.put("v", 1);
        request.put("id", id);
        request.put("method", method);
        request.put("args", toJsonValue(args));
        String requestJson = request.toString();
        // Never log request/result contents: ext may carry pan
        // credentials. Method/api/length only.
        Log.i(TAG, "spider-ipc forward method=" + method
                + " api=" + String.valueOf(args.get("api"))
                + " spiderMethod=" + String.valueOf(args.get("method"))
                + " reqLen=" + requestJson.length());

        android.os.IBinder binder = ensureBinder(ctx);
        String overflowPath = "";
        String inlineJson = requestJson;
        if (requestJson.length() > 512 * 1024) {
            File overflow = new File(ctx.getCacheDir(),
                    "spider_ipc_req_" + id + ".json");
            FileOutputStream out = new FileOutputStream(overflow);
            try {
                out.write(requestJson.getBytes("UTF-8"));
            } finally {
                out.close();
            }
            overflowPath = overflow.getAbsolutePath();
            inlineJson = "";
        }

        android.os.ParcelFileDescriptor[] pipe =
                android.os.ParcelFileDescriptor.createPipe();
        android.os.Parcel data = android.os.Parcel.obtain();
        android.os.Parcel reply = android.os.Parcel.obtain();
        final java.util.concurrent.atomic.AtomicBoolean done =
                new java.util.concurrent.atomic.AtomicBoolean(false);
        final java.util.concurrent.atomic.AtomicBoolean timedOut =
                new java.util.concurrent.atomic.AtomicBoolean(false);
        Thread killer = null;
        boolean acked = false;
        try {
            data.writeString(inlineJson);
            data.writeString(overflowPath);
            data.writeParcelable(pipe[1], 0);
            boolean accepted;
            try {
                accepted = binder.transact(
                        SpiderProcessService.TX_DISPATCH, data, reply, 0);
            } catch (android.os.DeadObjectException e) {
                throw new RemoteDeath(false, false,
                        "spider 进程已退出（原生崩溃已隔离），请重试");
            }
            if (!accepted) {
                throw new RemoteDeath(false, false,
                        "spider 进程未接受调用（已隔离），请重试");
            }
            // Close our write end: EOF then means :spider closed
            // its end (finished or died).
            try {
                pipe[1].close();
            } catch (Throwable ignored) {
            }

            final long deadlineMs = "ensureJar".equals(method)
                    ? 150_000L
                    : "call".equals(method) ? 60_000L : 45_000L;
            killer = new Thread(new Runnable() {
                @Override
                public void run() {
                    try {
                        Thread.sleep(deadlineMs);
                    } catch (InterruptedException e) {
                        return;
                    }
                    if (!done.get()) {
                        timedOut.set(true);
                        Log.w(TAG, "spider-ipc hard deadline "
                                + deadlineMs + "ms, killing :spider pid="
                                + spiderPid);
                        killSpiderProcess();
                    }
                }
            }, "spider-ipc-deadline");
            killer.setDaemon(true);
            killer.start();

            InputStream in =
                    new android.os.ParcelFileDescriptor
                            .AutoCloseInputStream(pipe[0]);
            pipe[0] = null;
            try {
                String ack = readLine(in);
                if (ack == null || !ack.startsWith("ACK")) {
                    throw new RemoteDeath(false, timedOut.get(),
                            timedOut.get()
                                    ? "spider 调用长时间无响应，"
                                            + "已重启 spider 进程，请重试"
                                    : "spider 进程在执行前退出"
                                            + "（原生崩溃已隔离），请重试");
                }
                acked = true;
                try {
                    spiderPid = Integer.parseInt(
                            ack.substring(3).trim());
                } catch (Throwable ignored) {
                }
                ByteArrayOutputStream buf = new ByteArrayOutputStream();
                byte[] chunk = new byte[64 * 1024];
                int read;
                while ((read = in.read(chunk)) >= 0) {
                    buf.write(chunk, 0, read);
                    if (buf.size() > 32 * 1024 * 1024) {
                        throw new Exception("spider 返回数据过大，已拒绝");
                    }
                }
                String responseJson = buf.toString("UTF-8");
                if (responseJson.isEmpty()) {
                    throw new RemoteDeath(true, timedOut.get(),
                            timedOut.get()
                                    ? "spider 调用长时间无响应，"
                                            + "已重启 spider 进程，请重试"
                                    : "spider 进程在执行中崩溃"
                                            + "（原生崩溃已隔离，"
                                            + "主程序未受影响），请重试");
                }
                org.json.JSONObject envelope =
                        new org.json.JSONObject(responseJson);
                if (!envelope.optBoolean("ok", false)) {
                    String error = envelope.optString("error", "");
                    throw new Exception(error.isEmpty()
                            ? "spider 错误" : error);
                }
                Object result = fromJsonValue(envelope.opt("result"));
                if (result instanceof Map) return (Map) result;
                Map<String, Object> wrapped =
                        new LinkedHashMap<String, Object>();
                wrapped.put("result", result);
                return wrapped;
            } finally {
                try {
                    in.close();
                } catch (Throwable ignored) {
                }
            }
        } catch (RemoteDeath death) {
            throw death;
        } catch (Exception e) {
            throw e;
        } catch (Throwable t) {
            if (!acked) {
                throw new RemoteDeath(false, timedOut.get(),
                        "spider 进程通信失败（已隔离）："
                                + readable(t) + "，请重试");
            }
            throw new Exception("spider 进程通信失败：" + readable(t));
        } finally {
            done.set(true);
            if (killer != null) killer.interrupt();
            data.recycle();
            reply.recycle();
            for (android.os.ParcelFileDescriptor fd : pipe) {
                if (fd != null) {
                    try {
                        fd.close();
                    } catch (Throwable ignored) {
                    }
                }
            }
            if (!overflowPath.isEmpty()) {
                try {
                    new File(overflowPath).delete();
                } catch (Throwable ignored) {
                }
            }
        }
    }

    private static String readLine(InputStream in) throws Exception {
        ByteArrayOutputStream buf = new ByteArrayOutputStream();
        int b;
        while ((b = in.read()) >= 0) {
            if (b == '\n') return buf.toString("UTF-8");
            buf.write(b);
            if (buf.size() > 256) return buf.toString("UTF-8");
        }
        return buf.size() == 0 ? null : buf.toString("UTF-8");
    }

    private static android.os.IBinder ensureBinder(Context ctx)
            throws Exception {
        synchronized (BIND_LOCK) {
            android.os.IBinder binder = spiderBinder;
            if (binder != null && binder.isBinderAlive()) {
                return binder;
            }
            resetBindingLocked(ctx);
            final java.util.concurrent.CountDownLatch latch =
                    new java.util.concurrent.CountDownLatch(1);
            final android.content.ServiceConnection[] holder =
                    new android.content.ServiceConnection[1];
            android.content.ServiceConnection conn =
                    new android.content.ServiceConnection() {
                        @Override
                        public void onServiceConnected(
                                android.content.ComponentName name,
                                android.os.IBinder service) {
                            spiderBinder = service;
                            spiderConn = holder[0];
                            try {
                                service.linkToDeath(
                                        new android.os.IBinder
                                                .DeathRecipient() {
                                            @Override
                                            public void binderDied() {
                                                if (spiderBinder == service) {
                                                    spiderBinder = null;
                                                    spiderPid = -1;
                                                }
                                                Log.w(TAG,
                                                        "spider-process died");
                                            }
                                        }, 0);
                            } catch (Throwable ignored) {
                            }
                            latch.countDown();
                        }

                        @Override
                        public void onServiceDisconnected(
                                android.content.ComponentName name) {
                            if (spiderConn == holder[0]) {
                                spiderBinder = null;
                                spiderPid = -1;
                            }
                            latch.countDown();
                        }

                        @Override
                        public void onBindingDied(
                                android.content.ComponentName name) {
                            if (spiderConn == holder[0]) {
                                spiderBinder = null;
                                spiderPid = -1;
                            }
                            latch.countDown();
                        }

                        @Override
                        public void onNullBinding(
                                android.content.ComponentName name) {
                            latch.countDown();
                        }
                    };
            holder[0] = conn;
            android.content.Intent intent = new android.content.Intent();
            intent.setClassName(ctx.getPackageName(),
                    "com.zephyr.mochiplay.fix.SpiderProcessService");
            boolean bound;
            try {
                bound = ctx.bindService(intent, conn,
                        Context.BIND_AUTO_CREATE
                                | Context.BIND_IMPORTANT);
            } catch (Throwable t) {
                throw new Exception("spider 进程启动失败："
                        + readable(t));
            }
            if (!bound) {
                throw new Exception(
                        "spider 进程启动失败（服务未找到），请重试");
            }
            boolean connected;
            try {
                connected = latch.await(25, TimeUnit.SECONDS);
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
                throw new Exception("spider 进程启动被中断，请重试");
            }
            binder = spiderBinder;
            if (!connected || binder == null) {
                resetBindingLocked(ctx);
                throw new RemoteDeath(false, false,
                        "spider 进程启动超时（已隔离），请重试");
            }
            // Verify isolation + learn pid for the hard deadline.
            android.os.Parcel data = android.os.Parcel.obtain();
            android.os.Parcel reply = android.os.Parcel.obtain();
            try {
                if (!binder.transact(SpiderProcessService.TX_PING,
                        data, reply, 0)) {
                    resetBindingLocked(ctx);
                    throw new RemoteDeath(false, false,
                            "spider 进程未响应（已隔离），请重试");
                }
                spiderPid = reply.readInt();
                String process = reply.readString();
                Log.i(TAG, "spider-process bound pid=" + spiderPid
                        + " process=" + process);
                if (process == null || !process.endsWith(":spider")) {
                    resetBindingLocked(ctx);
                    throw new Exception(
                            "spider 服务未运行在独立进程（process="
                                    + process + "），已拒绝在主进程执行 jar");
                }
            } catch (android.os.DeadObjectException e) {
                resetBindingLocked(ctx);
                throw new RemoteDeath(false, false,
                        "spider 进程已退出（原生崩溃已隔离），请重试");
            } finally {
                data.recycle();
                reply.recycle();
            }
            return binder;
        }
    }

    private static void killSpiderProcess() {
        int pid = spiderPid;
        if (pid > 0 && pid != android.os.Process.myPid()) {
            try {
                android.os.Process.killProcess(pid);
            } catch (Throwable ignored) {
            }
        }
        spiderPid = -1;
    }

    private static void resetBinding() {
        synchronized (BIND_LOCK) {
            Context ctx = ensureContext();
            if (ctx != null) resetBindingLocked(ctx);
            spiderBinder = null;
            spiderConn = null;
            spiderPid = -1;
        }
    }

    private static void resetBindingLocked(Context ctx) {
        android.content.ServiceConnection conn = spiderConn;
        spiderBinder = null;
        spiderConn = null;
        spiderPid = -1;
        if (conn != null) {
            try {
                ctx.unbindService(conn);
            } catch (Throwable ignored) {
            }
        }
    }
}
